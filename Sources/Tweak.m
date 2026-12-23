// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
//
// YouDaoNoAds — 有道翻译官 (youdao.trans) 去开屏广告。
// 通过 MSHookMessageEx 拦截 Swift/ObjC 类的方法，不依赖 Logos。
#import <UIKit/UIKit.h>
#import <os/log.h>
#import <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>

static os_log_t TweakLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create(APELIN_PACKAGE_ID, "tweak");
    });
    return log;
}

#define YDNALog(fmt, ...) os_log(TweakLog(), "YouDaoNoAds[%{public}s] " fmt, APELIN_BUILD_ID, ##__VA_ARGS__)

// ---------------------------------------------------------------------------
// Block 探测：只安全调用无参数的 block（onClosed / completion 预期是 () -> Void）。
// ---------------------------------------------------------------------------
typedef struct {
    void *isa;
    int32_t flags;
    int32_t reserved;
    void (*invoke)(void *, ...);
    void *descriptor;
} YDNABlockLayout;

#define YDNA_BLOCK_HAS_COPY_DISPOSE (1 << 25)
#define YDNA_BLOCK_HAS_SIGNATURE    (1 << 30)

static const char *YDNABlockSignature(void *block) {
    YDNABlockLayout *layout = (YDNABlockLayout *)block;
    if (layout == NULL || layout->descriptor == NULL) {
        return NULL;
    }
    if ((layout->flags & YDNA_BLOCK_HAS_SIGNATURE) == 0) {
        return NULL;
    }
    // descriptor: reserved, size, [copy, dispose], [signature, layout]
    uintptr_t *desc = (uintptr_t *)layout->descriptor;
    NSUInteger index = 2;
    if ((layout->flags & YDNA_BLOCK_HAS_COPY_DISPOSE) != 0) {
        index += 2;
    }
    return (const char *)desc[index];
}

// 判断编码是否是“只有返回值 + block 自身，没有其它参数”的形态，如 "v8@?0" / "v16@?0"。
static BOOL YDNASignatureHasNoArguments(const char *sig) {
    if (sig == NULL || sig[0] != 'v') {
        return NO;
    }
    const char *p = sig + 1;
    while (*p >= '0' && *p <= '9') {
        p++;
    }
    if (p[0] != '@' || p[1] != '?') {
        return NO;
    }
    p += 2;
    while (*p >= '0' && *p <= '9') {
        p++;
    }
    if (*p == '?') {
        p++;
    }
    return *p == '\0';
}

static void YDNAInvokeNoArgBlock(void *block, const char *tag) {
    if (block == NULL) {
        YDNALog("%{public}s: block is NULL, skip", tag);
        return;
    }
    const char *sig = YDNABlockSignature(block);
    YDNALog("%{public}s: block=%p sig=%{public}s", tag, block, sig ? sig : "(none)");
    // 无法确认 block 的签名时不调用，避免把带参数的 block 当成无参调用而崩溃或阻塞。
    if (sig == NULL || !YDNASignatureHasNoArguments(sig)) {
        YDNALog("%{public}s: block signature unknown or has arguments, not invoking", tag);
        return;
    }
    YDNABlockLayout *layout = (YDNABlockLayout *)block;
    if (layout->invoke == NULL) {
        YDNALog("%{public}s: block invoke is NULL, skip", tag);
        return;
    }
    if ([NSThread isMainThread]) {
        ((void (*)(void *))layout->invoke)(block);
        YDNALog("%{public}s: invoked block on main thread", tag);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            ((void (*)(void *))layout->invoke)(block);
            YDNALog("%{public}s: invoked block on main queue", tag);
        });
    }
}

static void YDNAInvokeNoArgBlockOnMain(void *block, const char *tag) {
    if (block == NULL) {
        return;
    }
    const char *sig = YDNABlockSignature(block);
    if (sig == NULL || !YDNASignatureHasNoArguments(sig)) {
        YDNALog("%{public}s: block signature unknown or has arguments, skip", tag);
        return;
    }
    YDNABlockLayout *layout = (YDNABlockLayout *)block;
    if (layout->invoke == NULL) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        ((void (*)(void *))layout->invoke)(block);
        YDNALog("%{public}s: completion invoked", tag);
    });
}

// ---------------------------------------------------------------------------
// 开屏广告类名 / 视图判定
// ---------------------------------------------------------------------------
static BOOL YDNANameContainsSplashAd(const char *name) {
    if (name == NULL) {
        return NO;
    }
    return strstr(name, "SplashAd") != NULL;
}

static BOOL YDNAObjectIsSplashAdVC(id obj, int depth) {
    if (obj == nil || depth > 4) {
        return NO;
    }
    if (YDNANameContainsSplashAd(object_getClassName(obj))) {
        return YES;
    }
    if (![obj isKindOfClass:[UIViewController class]]) {
        return NO;
    }
    UIViewController *vc = (UIViewController *)obj;
    // UINavigationController / UITabBarController 等容器：检查其包含的控制器。
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UINavigationController *nav = (UINavigationController *)vc;
        for (UIViewController *child in nav.viewControllers) {
            if (YDNAObjectIsSplashAdVC(child, depth + 1)) {
                return YES;
            }
        }
        return NO;
    }
    if ([vc isKindOfClass:[UITabBarController class]]) {
        UITabBarController *tab = (UITabBarController *)vc;
        for (UIViewController *child in tab.viewControllers) {
            if (YDNAObjectIsSplashAdVC(child, depth + 1)) {
                return YES;
            }
        }
        return NO;
    }
    for (UIViewController *child in vc.childViewControllers) {
        if (YDNAObjectIsSplashAdVC(child, depth + 1)) {
            return YES;
        }
    }
    return NO;
}

static BOOL YDNAViewTreeContainsSplashAd(id viewObj, int depth) {
    if (viewObj == nil || depth > 25 || ![viewObj isKindOfClass:[UIView class]]) {
        return NO;
    }
    UIView *view = (UIView *)viewObj;
    if (YDNANameContainsSplashAd(object_getClassName(view))) {
        return YES;
    }
    NSArray<UIView *> *subviews = view.subviews;
    for (UIView *sub in subviews) {
        if (YDNAViewTreeContainsSplashAd(sub, depth + 1)) {
            return YES;
        }
    }
    return NO;
}

static void YDNACleanupSplashViewController(UIViewController *vc, const char *reason);

// 每个广告控制器只做一次清理日志，避免定时清扫刷屏。
static char YDNACleanupFlagKey;

// 移除广告控制器及其视图。
static void YDNACleanupSplashViewController(UIViewController *vc, const char *reason) {
    if (vc == nil) {
        return;
    }
    NSNumber *already = objc_getAssociatedObject(vc, &YDNACleanupFlagKey);
    if (already != nil) {
        // 已经清过一次：如果还在视图树里，静默再移除一次，不再刷日志。
        if (vc.view.superview != nil) {
            [vc.view removeFromSuperview];
        }
        if (vc.parentViewController != nil) {
            [vc willMoveToParentViewController:nil];
            [vc removeFromParentViewController];
        }
        if (vc.presentingViewController != nil) {
            [vc.presentingViewController dismissViewControllerAnimated:NO completion:nil];
        }
        return;
    }
    objc_setAssociatedObject(vc, &YDNACleanupFlagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    const char *cls = object_getClassName(vc);
    YDNALog("HIT blocked cleanup %{public}s (%{public}s)", cls, reason);
    UIViewController *presenting = vc.presentingViewController;
    if (presenting != nil) {
        [presenting dismissViewControllerAnimated:NO completion:^{
            YDNALog("HIT blocked dismissed %{public}s (%{public}s)", cls, reason);
        }];
    }
    if (vc.parentViewController != nil) {
        [vc willMoveToParentViewController:nil];
        [vc.view removeFromSuperview];
        [vc removeFromParentViewController];
    }
    if (vc.view.superview != nil) {
        [vc.view removeFromSuperview];
    }
    vc.view.hidden = YES;
    // 下一轮主队列再清一次，防止转场或直接 addChild 之后残留。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *v = vc.view;
        if (v.superview != nil) {
            [v removeFromSuperview];
            YDNALog("HIT blocked removed view of %{public}s (%{public}s)", cls, reason);
        }
        if (vc.parentViewController != nil) {
            [vc willMoveToParentViewController:nil];
            [vc removeFromParentViewController];
            YDNALog("HIT blocked removed child %{public}s (%{public}s)", cls, reason);
        }
        if (vc.presentingViewController != nil) {
            [vc.presentingViewController dismissViewControllerAnimated:NO completion:nil];
            YDNALog("HIT blocked re-dismissed %{public}s (%{public}s)", cls, reason);
        }
    });
}

static void YDNASweepViewController(UIViewController *vc, int depth) {
    if (vc == nil || depth > 8) {
        return;
    }
    if (YDNANameContainsSplashAd(object_getClassName(vc))) {
        YDNACleanupSplashViewController(vc, "sweep");
        return;
    }
    if (vc.presentedViewController != nil) {
        YDNASweepViewController(vc.presentedViewController, depth + 1);
    }
    for (UIViewController *child in vc.childViewControllers) {
        YDNASweepViewController(child, depth + 1);
    }
}

static void YDNASweepViews(UIView *view, int depth) {
    if (view == nil || depth > 30) {
        return;
    }
    if (YDNANameContainsSplashAd(object_getClassName(view))) {
        YDNALog("HIT blocked sweep removing view %{public}s", object_getClassName(view));
        UIResponder *responder = view.nextResponder;
        for (int i = 0; i < 5 && responder != nil; i++) {
            if ([responder isKindOfClass:[UIViewController class]]) {
                if (YDNANameContainsSplashAd(object_getClassName(responder))) {
                    YDNACleanupSplashViewController((UIViewController *)responder, "sweep-view");
                }
                break;
            }
            responder = responder.nextResponder;
        }
        [view removeFromSuperview];
        return;
    }
    UIResponder *responder = view.nextResponder;
    for (int i = 0; i < 4 && responder != nil; i++) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            if (YDNANameContainsSplashAd(object_getClassName(responder))) {
                YDNALog("HIT blocked sweep removing ad VC view %{public}s (%{public}s)",
                        object_getClassName(view), object_getClassName(responder));
                YDNACleanupSplashViewController((UIViewController *)responder, "sweep-owner");
                [view removeFromSuperview];
                return;
            }
            break;
        }
        responder = responder.nextResponder;
    }
    NSArray<UIView *> *subviews = view.subviews;
    for (UIView *sub in subviews) {
        YDNASweepViews(sub, depth + 1);
    }
}

static void YDNASweepAllWindows(void) {
    if (![NSThread isMainThread]) {
        return;
    }
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIScene *scene in app.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            [windows addObjectsFromArray:windowScene.windows];
        }
    }
    for (UIWindow *window in windows) {
        YDNASweepViewController(window.rootViewController, 0);
        YDNASweepViews(window, 0);
    }
}

static dispatch_source_t gYDNASweepTimer;
static int gYDNASweepTicks;

static void YDNAStartSweepTimer(void) {
    gYDNASweepTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (gYDNASweepTimer == NULL) {
        return;
    }
    dispatch_source_set_timer(gYDNASweepTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
                              (uint64_t)(200 * NSEC_PER_MSEC),
                              (uint64_t)(50 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(gYDNASweepTimer, ^{
        gYDNASweepTicks++;
        YDNASweepAllWindows();
        if (gYDNASweepTicks > 100) { // 启动后约 20 秒内高频巡检，之后靠 hook 拦截
            dispatch_source_cancel(gYDNASweepTimer);
            gYDNASweepTimer = NULL;
        }
    });
    dispatch_resume(gYDNASweepTimer);
}

// ---------------------------------------------------------------------------
// 1. YDBootADService -[checkAndShowADFromBoot:onClosed:]  (YDPlugin, Swift @objc)
//    入口：直接返回 NO，不展示广告；若 onClosed 是无参 block，则调用它。
// ---------------------------------------------------------------------------
static BOOL (*OriginalCheckAndShowADFromBoot)(id, SEL, BOOL, void *);

static BOOL HookedCheckAndShowADFromBoot(id self, SEL _cmd, BOOL fromBoot, void *onClosed) {
    (void)self;
    (void)_cmd;
    YDNALog("HIT -[YDBootADService checkAndShowADFromBoot:%d onClosed:%p] -> return NO", fromBoot, onClosed);
    YDNAInvokeNoArgBlock(onClosed, "onClosed");
    return NO;
}

// ---------------------------------------------------------------------------
// 2. YDTBootADPlugin -[application:didFinishLaunchingWithOptions:] (仅记录)
// ---------------------------------------------------------------------------
static BOOL (*OriginalBootADPluginDidFinishLaunching)(id, SEL, id, id);

static BOOL HookedBootADPluginDidFinishLaunching(id self, SEL _cmd, id application, id options) {
    BOOL result = OriginalBootADPluginDidFinishLaunching != NULL
                      ? OriginalBootADPluginDidFinishLaunching(self, _cmd, application, options)
                      : YES;
    YDNALog("HIT -[YDTBootADPlugin application:didFinishLaunchingWithOptions:] orig=%d", result);
    return result;
}

// ---------------------------------------------------------------------------
// 3. SplashAdViewController (YDTransMain, Swift @objc)
// ---------------------------------------------------------------------------
static void (*OriginalSplashViewDidLoad)(id, SEL);

static void HookedSplashViewDidLoad(id self, SEL _cmd) {
    YDNALog("HIT -[SplashAdViewController viewDidLoad]");
    if (OriginalSplashViewDidLoad != NULL) {
        OriginalSplashViewDidLoad(self, _cmd);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = (UIViewController *)self;
        UIView *view = vc.view;
        if (view != nil && view.superview != nil) {
            YDNALog("HIT blocked viewDidLoad cleanup %{public}s superview=%{public}s",
                    object_getClassName(self), object_getClassName(view.superview));
            YDNACleanupSplashViewController(vc, "viewDidLoad-cleanup");
        } else if (vc.presentingViewController != nil) {
            YDNALog("HIT blocked viewDidLoad cleanup presented %{public}s", object_getClassName(self));
            YDNACleanupSplashViewController(vc, "viewDidLoad-cleanup-presented");
        }
    });
}

static id (*OriginalSplashGetADView)(id, SEL);

static id HookedSplashGetADView(id self, SEL _cmd) {
    id view = OriginalSplashGetADView != NULL ? OriginalSplashGetADView(self, _cmd) : nil;
    YDNALog("HIT -[SplashAdViewController getADView] -> %{public}s", view ? object_getClassName(view) : "nil");
    return view;
}

static void (*OriginalSplashSkipAdClick)(id, SEL);

static void HookedSplashSkipAdClick(id self, SEL _cmd) {
    YDNALog("HIT -[SplashAdViewController skipAdClick]");
    if (OriginalSplashSkipAdClick != NULL) {
        OriginalSplashSkipAdClick(self, _cmd);
    }
}

static void (*OriginalSplashDidDismiss)(id, SEL, id);

static void HookedSplashDidDismiss(id self, SEL _cmd, id ad) {
    YDNALog("HIT -[SplashAdViewController splashAdDidDismiss:%p]", ad);
    if (OriginalSplashDidDismiss != NULL) {
        OriginalSplashDidDismiss(self, _cmd, ad);
    }
}

// ---------------------------------------------------------------------------
// 4. UIViewController 通用拦截：presented / appear 的 SplashAd 一律拦下
// ---------------------------------------------------------------------------
static void (*OriginalPresentViewController)(id, SEL, id, BOOL, void *);

static void HookedPresentViewController(id self, SEL _cmd, id vcToPresent, BOOL animated, void *completion) {
    if (vcToPresent != nil && YDNAObjectIsSplashAdVC(vcToPresent, 0)) {
        YDNALog("HIT blocked present %{public}s from %{public}s",
                object_getClassName(vcToPresent), object_getClassName(self));
        if (completion != NULL) {
            YDNAInvokeNoArgBlockOnMain(completion, "present completion");
        }
        return;
    }
    if (OriginalPresentViewController != NULL) {
        OriginalPresentViewController(self, _cmd, vcToPresent, animated, completion);
    }
}

static void (*OriginalViewWillAppear)(id, SEL, BOOL);

static void HookedViewWillAppear(id self, SEL _cmd, BOOL animated) {
    const char *cls = object_getClassName(self);
    if (YDNANameContainsSplashAd(cls)) {
        YDNALog("HIT blocked viewWillAppear %{public}s", cls);
        dispatch_async(dispatch_get_main_queue(), ^{
            YDNACleanupSplashViewController((UIViewController *)self, "viewWillAppear");
        });
        return;
    }
    if (OriginalViewWillAppear != NULL) {
        OriginalViewWillAppear(self, _cmd, animated);
    }
}

static void (*OriginalViewDidAppear)(id, SEL, BOOL);

static void HookedViewDidAppear(id self, SEL _cmd, BOOL animated) {
    const char *cls = object_getClassName(self);
    if (YDNANameContainsSplashAd(cls)) {
        YDNALog("HIT blocked viewDidAppear %{public}s", cls);
        dispatch_async(dispatch_get_main_queue(), ^{
            YDNACleanupSplashViewController((UIViewController *)self, "viewDidAppear");
        });
        return;
    }
    if (OriginalViewDidAppear != NULL) {
        OriginalViewDidAppear(self, _cmd, animated);
    }
}

static void (*OriginalAddChildViewController)(id, SEL, id);

static void HookedAddChildViewController(id self, SEL _cmd, id child) {
    if (child != nil && YDNAObjectIsSplashAdVC(child, 0)) {
        YDNALog("HIT blocked addChildViewController %{public}s to %{public}s",
                object_getClassName(child), object_getClassName(self));
        return;
    }
    if (OriginalAddChildViewController != NULL) {
        OriginalAddChildViewController(self, _cmd, child);
    }
}

// ---------------------------------------------------------------------------
// 5. UIView -[addSubview:] 拦截：不把 SplashAd 视图树加进任何超级视图
// ---------------------------------------------------------------------------
static void (*OriginalAddSubview)(id, SEL, id);

static void HookedAddSubview(id self, SEL _cmd, id view) {
    if (view != nil && YDNAViewTreeContainsSplashAd(view, 0)) {
        YDNALog("HIT blocked addSubview %{public}s to %{public}s",
                object_getClassName(view), object_getClassName(self));
        return;
    }
    if (OriginalAddSubview != NULL) {
        OriginalAddSubview(self, _cmd, view);
    }
}

// ---------------------------------------------------------------------------
// 6. YDSplashManager (YDAD SDK) — 拦截首屏/开屏广告可用性
// ---------------------------------------------------------------------------
static BOOL (*OriginalCanFirstShotAdShow)(id, SEL, id);

static BOOL HookedCanFirstShotAdShow(id self, SEL _cmd, id arg) {
    (void)self;
    (void)_cmd;
    YDNALog("HIT -[YDSplashManager canFirstShotAdShow:%p] -> return NO", arg);
    return NO;
}

static void (*OriginalGetSplashAdForLoader)(id, SEL, id, void *);

static void HookedGetSplashAdForLoader(id self, SEL _cmd, id loader, void *completion) {
    YDNALog("HIT -[YDSplashManager getSplashAdForSplashAdLoader:%{public}s withCompletionHandler:%p]",
            loader ? object_getClassName(loader) : "nil", completion);
    if (OriginalGetSplashAdForLoader != NULL) {
        OriginalGetSplashAdForLoader(self, _cmd, loader, completion);
    }
}

static void (*OriginalCoolStartGetSplashAd)(id, SEL, id, void *);

static void HookedCoolStartGetSplashAd(id self, SEL _cmd, id loader, void *completion) {
    YDNALog("HIT -[YDSplashManager yd_coolStartGetSplashAdForSplashAdLoader:%{public}s completionHandler:%p]",
            loader ? object_getClassName(loader) : "nil", completion);
    if (OriginalCoolStartGetSplashAd != NULL) {
        OriginalCoolStartGetSplashAd(self, _cmd, loader, completion);
    }
}

static void (*OriginalHotStartGetSplashAd)(id, SEL, id, void *);

static void HookedHotStartGetSplashAd(id self, SEL _cmd, id loader, void *completion) {
    YDNALog("HIT -[YDSplashManager yd_hotStartGetSplashAdForSplashAdLoader:%{public}s completionHandler:%p]",
            loader ? object_getClassName(loader) : "nil", completion);
    if (OriginalHotStartGetSplashAd != NULL) {
        OriginalHotStartGetSplashAd(self, _cmd, loader, completion);
    }
}

// ---------------------------------------------------------------------------
// 7. YDSplashAdLoader / YDSplashAdPreloader — 只记录加载行为
// ---------------------------------------------------------------------------
static void (*OriginalSplashLoaderLoad)(id, SEL, void *);

static void HookedSplashLoaderLoad(id self, SEL _cmd, void *completion) {
    YDNALog("HIT -[YDSplashAdLoader loadWithCompletionHandler:%p]", completion);
    if (OriginalSplashLoaderLoad != NULL) {
        OriginalSplashLoaderLoad(self, _cmd, completion);
    }
}

static void (*OriginalSplashPreloaderPreload)(id, SEL, void *);

static void HookedSplashPreloaderPreload(id self, SEL _cmd, void *completion) {
    YDNALog("HIT -[YDSplashAdPreloader preloadWithCompletionHandler:%p]", completion);
    if (OriginalSplashPreloaderPreload != NULL) {
        OriginalSplashPreloaderPreload(self, _cmd, completion);
    }
}

// ---------------------------------------------------------------------------
// 安装辅助
// ---------------------------------------------------------------------------
static void YDNAInstall(Class cls, SEL sel, IMP replacement, IMP *original) {
    if (cls == Nil || sel == NULL) {
        return;
    }
    Method method = class_getInstanceMethod(cls, sel);
    if (method == NULL) {
        YDNALog("skip hook %{public}s -%{public}s (method missing)",
                class_getName(cls), sel_getName(sel));
        return;
    }
    MSHookMessageEx(cls, sel, replacement, original);
    YDNALog("hook installed %{public}s -%{public}s", class_getName(cls), sel_getName(sel));
}

__attribute__((constructor)) static void TweakInitialize(void) {
    // Apelin's confirm_loaded looks for this exact marker and build id under
    // the package id's subsystem. Keep the line, and keep it public.
    os_log(TweakLog(), "ApelinLoaded %{public}s in %{public}s", APELIN_BUILD_ID, getprogname());

    Class bootADService = objc_getClass("_TtC8YDPlugin15YDBootADService");
    YDNAInstall(bootADService,
                @selector(checkAndShowADFromBoot:onClosed:),
                (IMP)HookedCheckAndShowADFromBoot,
                (IMP *)&OriginalCheckAndShowADFromBoot);

    Class bootADPlugin = objc_getClass("YDTBootADPlugin");
    YDNAInstall(bootADPlugin,
                @selector(application:didFinishLaunchingWithOptions:),
                (IMP)HookedBootADPluginDidFinishLaunching,
                (IMP *)&OriginalBootADPluginDidFinishLaunching);

    Class splashVC = objc_getClass("_TtC11YDTransMain22SplashAdViewController");
    YDNAInstall(splashVC, @selector(viewDidLoad), (IMP)HookedSplashViewDidLoad, (IMP *)&OriginalSplashViewDidLoad);
    YDNAInstall(splashVC, @selector(getADView), (IMP)HookedSplashGetADView, (IMP *)&OriginalSplashGetADView);
    YDNAInstall(splashVC, @selector(skipAdClick), (IMP)HookedSplashSkipAdClick, (IMP *)&OriginalSplashSkipAdClick);
    YDNAInstall(splashVC, @selector(splashAdDidDismiss:), (IMP)HookedSplashDidDismiss, (IMP *)&OriginalSplashDidDismiss);

    // 通用 UIKit 拦截：即便广告不走 YDSplashManager 的判断，也无法被 present / addChild / addSubview。
    Class vcClass = objc_getClass("UIViewController");
    YDNAInstall(vcClass,
                @selector(presentViewController:animated:completion:),
                (IMP)HookedPresentViewController,
                (IMP *)&OriginalPresentViewController);
    YDNAInstall(vcClass, @selector(viewWillAppear:), (IMP)HookedViewWillAppear, (IMP *)&OriginalViewWillAppear);
    YDNAInstall(vcClass, @selector(viewDidAppear:), (IMP)HookedViewDidAppear, (IMP *)&OriginalViewDidAppear);
    YDNAInstall(vcClass,
                @selector(addChildViewController:),
                (IMP)HookedAddChildViewController,
                (IMP *)&OriginalAddChildViewController);

    Class viewClass = objc_getClass("UIView");
    YDNAInstall(viewClass, @selector(addSubview:), (IMP)HookedAddSubview, (IMP *)&OriginalAddSubview);

    Class splashManager = objc_getClass("YDSplashManager");
    YDNAInstall(splashManager, @selector(canFirstShotAdShow:), (IMP)HookedCanFirstShotAdShow, (IMP *)&OriginalCanFirstShotAdShow);
    YDNAInstall(splashManager,
                @selector(getSplashAdForSplashAdLoader:withCompletionHandler:),
                (IMP)HookedGetSplashAdForLoader,
                (IMP *)&OriginalGetSplashAdForLoader);
    YDNAInstall(splashManager,
                @selector(yd_coolStartGetSplashAdForSplashAdLoader:completionHandler:),
                (IMP)HookedCoolStartGetSplashAd,
                (IMP *)&OriginalCoolStartGetSplashAd);
    YDNAInstall(splashManager,
                @selector(yd_hotStartGetSplashAdForSplashAdLoader:completionHandler:),
                (IMP)HookedHotStartGetSplashAd,
                (IMP *)&OriginalHotStartGetSplashAd);

    Class splashLoader = objc_getClass("YDSplashAdLoader");
    YDNAInstall(splashLoader, @selector(loadWithCompletionHandler:), (IMP)HookedSplashLoaderLoad, (IMP *)&OriginalSplashLoaderLoad);

    Class splashPreloader = objc_getClass("YDSplashAdPreloader");
    YDNAInstall(splashPreloader, @selector(preloadWithCompletionHandler:), (IMP)HookedSplashPreloaderPreload, (IMP *)&OriginalSplashPreloaderPreload);

    // App 启动后短时间巡检窗口：兜底移除残留的开屏广告控制器/视图。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        YDNAStartSweepTimer();
    });
}
