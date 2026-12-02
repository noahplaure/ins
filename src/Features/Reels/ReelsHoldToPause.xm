#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>

#import "../../InstagramHeaders.h"
#import "../../Utils.h"
#import "ReelsPlaybackControls.h"

// Always-on hold-to-pause with clean UI hiding on Reels, plus native/fallback 2x
// speed when holding along the right edge and disabled Reels double-tap like.
// Pressing anywhere outside the right-edge 2x zone uses Instagram's fast hold
// threshold (`~0.13s`), rejects active scroll-view drags so swiping never pauses,
// suppresses the long-press menu/scrub/tap/double-tap handlers, pauses playback
// only if currently playing, and fades out the overlay controls, bottom tab bar,
// and outer viewer chrome synchronously while preserving prior state.

static const void *kSPKReelsHoldStateAssocKey = &kSPKReelsHoldStateAssocKey;
static const void *kSPKReelsMGCStateAssocKey = &kSPKReelsMGCStateAssocKey;
static const NSTimeInterval kSPKReelsHoldMinimumPressDuration = 0.13;
static const NSTimeInterval kSPKReelsHoldMaxTapTimeout = 0.14;
static const NSTimeInterval kSPKReelsHoldFadeDuration = 0.12;
static const float kSPKReelsFastForwardSpeed = 2.0f;

static __weak UICollectionViewCell *sSPKReelsActiveHoldCell = nil;

@interface SPKReelsHoldState : NSObject
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL pausedByHold;
@property (nonatomic, assign) BOOL nativeFastReels;
@property (nonatomic, assign) BOOL customFastReels;
@property (nonatomic, assign) float previousPlaybackSpeed;
@property (nonatomic, assign) CFTimeInterval lastLongPressEndWallTime;
@property (nonatomic, assign) CGFloat previousOverlayAlpha;
@property (nonatomic, assign) BOOL hasSavedScrubberAlpha;
@property (nonatomic, assign) CGFloat previousScrubberAlpha;
@property (nonatomic, strong, nullable) NSMapTable<UIView *, NSNumber *> *savedChromeAlphas;
@end

@implementation SPKReelsHoldState
@end

@interface SPKReelsMGCState : NSObject
@property (nonatomic, assign) BOOL holdTriggeredInCurrentTouch;
@property (nonatomic, assign) NSTimeInterval lastTouchBeganTimestamp;
@property (nonatomic, assign) NSTimeInterval suppressedTouchTimestamp;
@property (nonatomic, assign) CFTimeInterval lastLongPressEndWallTime;
@property (nonatomic, assign) CFTimeInterval lastNewTouchWallTime;
@end

@implementation SPKReelsMGCState
@end

static SPKReelsHoldState *SPKReelsHoldStateForCell(UICollectionViewCell *cell, BOOL createIfMissing) {
    if (!cell)
        return nil;
    SPKReelsHoldState *state = objc_getAssociatedObject(cell, kSPKReelsHoldStateAssocKey);
    if (!state && createIfMissing) {
        state = [[SPKReelsHoldState alloc] init];
        objc_setAssociatedObject(cell, kSPKReelsHoldStateAssocKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static CGFloat SPKReelsReadDoubleIvar(id object, const char *ivarName, CGFloat fallback) {
    if (!object || !ivarName)
        return fallback;
    Ivar ivar = class_getInstanceVariable([object class], ivarName);
    if (!ivar)
        return fallback;
    const char *encoding = ivar_getTypeEncoding(ivar);
    if (!encoding)
        return fallback;
    ptrdiff_t offset = ivar_getOffset(ivar);
    uint8_t *ptr = (uint8_t *)(__bridge void *)object + offset;
    if (encoding[0] == 'd')
        return (CGFloat)*(double *)ptr;
    if (encoding[0] == 'f')
        return (CGFloat)*(float *)ptr;
    return fallback;
}

static id SPKReelsOverlayControllerForCell(UICollectionViewCell *cell) {
    if (!cell)
        return nil;
    if ([cell respondsToSelector:@selector(overlayController)])
        return ((id (*)(id, SEL))objc_msgSend)(cell, @selector(overlayController));
    return [SPKUtils getIvarForObj:cell name:"$__lazy_storage_$_overlayController"];
}

static CGFloat SPKReelsCurrentOverlayAlpha(UICollectionViewCell *cell) {
    id overlayController = SPKReelsOverlayControllerForCell(cell);
    UIView *controlsOverlayView = [SPKUtils getIvarForObj:overlayController name:"_controlsOverlayView"];
    if (!controlsOverlayView)
        return 1.0;

    // `_TtC30IGSundialViewerControlsOverlay34IGSundialViewerControlsOverlayView.controlsAlpha`
    // holds the authoritative overlay alpha even before a transition settles.
    CGFloat fallback = controlsOverlayView.alpha > 0.001 ? controlsOverlayView.alpha : 1.0;
    return SPKReelsReadDoubleIvar(controlsOverlayView, "controlsAlpha", fallback);
}

static CGFloat SPKReelsCurrentScrubberAlpha(UICollectionViewCell *cell, BOOL *found) {
    if (found)
        *found = NO;
    id overlayController = SPKReelsOverlayControllerForCell(cell);
    SEL scrubberSel = NSSelectorFromString(@"scrubber");
    if (!overlayController || ![overlayController respondsToSelector:scrubberSel])
        return 1.0;
    id scrubber = ((id (*)(id, SEL))objc_msgSend)(overlayController, scrubberSel);
    if (![scrubber isKindOfClass:[UIView class]])
        return 1.0;
    if (found)
        *found = YES;
    return ((UIView *)scrubber).alpha;
}

static UIViewController *SPKReelsFeedViewControllerForCell(UIView *cell) {
    Class feedVCClass = NSClassFromString(@"IGSundialFeedViewController");
    if (!cell || !feedVCClass)
        return nil;

    UIViewController *vc = [SPKUtils nearestViewControllerForView:cell];
    while (vc) {
        if ([vc isKindOfClass:feedVCClass])
            return vc;
        vc = vc.parentViewController;
    }
    return nil;
}

static Class SPKReelsGestureControllerClass(void) {
    static Class gestureControllerClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gestureControllerClass = SPKResolveIGClass(@"IGSundialMediaGestureController.IGSundialMediaGestureController",
                                                   @"IGSundialMediaGestureController");
    });
    return gestureControllerClass;
}

static SPKReelsMGCState *SPKReelsMGCStateForController(id controller, BOOL createIfMissing) {
    if (!controller)
        return nil;
    SPKReelsMGCState *state = objc_getAssociatedObject(controller, kSPKReelsMGCStateAssocKey);
    if (!state && createIfMissing) {
        state = [[SPKReelsMGCState alloc] init];
        objc_setAssociatedObject(controller, kSPKReelsMGCStateAssocKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static BOOL SPKReelsIsGestureControllerLongPress(UILongPressGestureRecognizer *recognizer) {
    if (!recognizer)
        return NO;
    Class gestureControllerClass = SPKReelsGestureControllerClass();
    if (gestureControllerClass && [recognizer.delegate isKindOfClass:gestureControllerClass])
        return YES;
    Class videoCellClass = NSClassFromString(@"IGSundialViewerVideoCell");
    return videoCellClass && [recognizer.view isKindOfClass:videoCellClass];
}

static BOOL SPKReelsIsGestureControllerSingleTap(UITapGestureRecognizer *recognizer) {
    if (!recognizer || recognizer.numberOfTapsRequired > 1)
        return NO;
    Class gestureControllerClass = SPKReelsGestureControllerClass();
    if (gestureControllerClass && [recognizer.delegate isKindOfClass:gestureControllerClass])
        return YES;
    Class videoCellClass = NSClassFromString(@"IGSundialViewerVideoCell");
    return videoCellClass && [recognizer.view isKindOfClass:videoCellClass];
}

static BOOL SPKReelsScrollViewIsActivelyScrolling(UIView *view) {
    UIView *current = view.superview;
    for (NSInteger depth = 0; current && depth < 14 && ![current isKindOfClass:[UIWindow class]]; depth++) {
        if ([current isKindOfClass:[UIScrollView class]]) {
            UIScrollView *scrollView = (UIScrollView *)current;
            UIGestureRecognizerState panState = scrollView.panGestureRecognizer.state;
            if (scrollView.isDragging || scrollView.isDecelerating ||
                panState == UIGestureRecognizerStateBegan ||
                panState == UIGestureRecognizerStateChanged) {
                return YES;
            }
        }
        current = current.superview;
    }
    return NO;
}

static void SPKReelsApplyFastTapTimeoutToRecognizer(UIGestureRecognizer *recognizer) {
    if (!recognizer)
        return;
    SEL tapTimeoutSel = NSSelectorFromString(@"tapTimeout");
    SEL setTapTimeoutSel = NSSelectorFromString(@"setTapTimeout:");
    if (![recognizer respondsToSelector:tapTimeoutSel] || ![recognizer respondsToSelector:setTapTimeoutSel])
        return;
    double current = ((double (*)(id, SEL))objc_msgSend)(recognizer, tapTimeoutSel);
    if (current > kSPKReelsHoldMaxTapTimeout + 0.001)
        ((void (*)(id, SEL, double))objc_msgSend)(recognizer, setTapTimeoutSel, kSPKReelsHoldMaxTapTimeout);
}

static void SPKReelsApplyFastLongPressToGestureController(id gestureController) {
    if (!gestureController)
        return;

    UIGestureRecognizer *recognizer = [SPKUtils getIvarForObj:gestureController name:"longPressRecognizer"];
    if ([recognizer isKindOfClass:[UILongPressGestureRecognizer class]]) {
        UILongPressGestureRecognizer *longPress = (UILongPressGestureRecognizer *)recognizer;
        if (longPress.minimumPressDuration > kSPKReelsHoldMinimumPressDuration + 0.001)
            longPress.minimumPressDuration = kSPKReelsHoldMinimumPressDuration;
    }

    UIGestureRecognizer *doubleTap = [SPKUtils getIvarForObj:gestureController name:"doubleTapRecognizer"];
    if ([doubleTap isKindOfClass:[UIGestureRecognizer class]] && doubleTap.enabled)
        doubleTap.enabled = NO;

    UIGestureRecognizer *singleTap = [SPKUtils getIvarForObj:gestureController name:"singleTapRecognizer"];
    SPKReelsApplyFastTapTimeoutToRecognizer(singleTap);

    UIGestureRecognizer *controlTap = [SPKUtils getIvarForObj:gestureController name:"controlRegionTapRecognizer"];
    SPKReelsApplyFastTapTimeoutToRecognizer(controlTap);
}

static void SPKReelsCancelTapRecognizer(UIGestureRecognizer *recognizer) {
    if (!recognizer || !recognizer.enabled)
        return;
    UIGestureRecognizerState st = recognizer.state;
    if (st == UIGestureRecognizerStatePossible ||
        st == UIGestureRecognizerStateBegan ||
        st == UIGestureRecognizerStateChanged) {
        recognizer.enabled = NO;
        recognizer.enabled = YES;
    }
}

static void SPKReelsCancelTapRecognizersForController(id gestureController) {
    if (!gestureController)
        return;
    UIGestureRecognizer *singleTap = [SPKUtils getIvarForObj:gestureController name:"singleTapRecognizer"];
    UIGestureRecognizer *controlTap = [SPKUtils getIvarForObj:gestureController name:"controlRegionTapRecognizer"];
    SPKReelsCancelTapRecognizer(singleTap);
    SPKReelsCancelTapRecognizer(controlTap);
}

static void SPKReelsMarkLongPressBeganOnController(id gestureController) {
    SPKReelsMGCState *mgcState = SPKReelsMGCStateForController(gestureController, YES);
    if (mgcState) {
        mgcState.holdTriggeredInCurrentTouch = YES;
        mgcState.suppressedTouchTimestamp = mgcState.lastTouchBeganTimestamp;
    }
    SPKReelsCancelTapRecognizersForController(gestureController);
}

static void SPKReelsMarkLongPressEndedOnController(id gestureController) {
    SPKReelsMGCState *mgcState = SPKReelsMGCStateForController(gestureController, YES);
    if (mgcState && mgcState.holdTriggeredInCurrentTouch) {
        mgcState.lastLongPressEndWallTime = CACurrentMediaTime();
        SPKReelsCancelTapRecognizersForController(gestureController);
    }
}

static BOOL SPKReelsShouldSuppressTap(id gestureController, UICollectionViewCell *cell) {
    if (cell) {
        SPKReelsHoldState *cellState = SPKReelsHoldStateForCell(cell, NO);
        if (cellState.active || cellState.nativeFastReels || cellState.customFastReels)
            return YES;
        if (!gestureController && cellState.lastLongPressEndWallTime > 0.0 &&
            (CACurrentMediaTime() - cellState.lastLongPressEndWallTime) < 0.25) {
            return YES;
        }
    }

    SPKReelsMGCState *mgcState = SPKReelsMGCStateForController(gestureController, NO);
    if (!mgcState)
        return NO;

    if (mgcState.holdTriggeredInCurrentTouch)
        return YES;

    if (mgcState.suppressedTouchTimestamp > 0.0 &&
        fabs(mgcState.lastTouchBeganTimestamp - mgcState.suppressedTouchTimestamp) < 0.0005) {
        return YES;
    }

    if (mgcState.lastLongPressEndWallTime > 0.0 &&
        mgcState.lastNewTouchWallTime <= mgcState.lastLongPressEndWallTime &&
        (CACurrentMediaTime() - mgcState.lastLongPressEndWallTime) < 0.45) {
        return YES;
    }

    return NO;
}

static void SPKReelsApplyFastLongPressToCell(UICollectionViewCell *cell) {
    if (!cell)
        return;
    id gestureController = [SPKUtils getIvarForObj:cell name:"_gestureController"]
                               ?: [SPKUtils getIvarForObj:cell name:"$__lazy_storage_$_gestureController"];
    SPKReelsApplyFastLongPressToGestureController(gestureController);
}

static float SPKReelsReadCellPlaybackSpeed(UICollectionViewCell *cell) {
    SEL speedSel = @selector(playbackSpeed);
    if (!cell || ![cell respondsToSelector:speedSel])
        return 1.0f;
    @try {
        id reported = ((id (*)(id, SEL))objc_msgSend)(cell, speedSel);
        if ([reported respondsToSelector:@selector(floatValue)]) {
            float value = [reported floatValue];
            return value > 0.1f ? value : 1.0f;
        }
    } @catch (__unused NSException *exception) {
    }
    return 1.0f;
}

static void SPKReelsApplyCellPlaybackSpeed(UICollectionViewCell *cell, float speed) {
    SEL setSpeedSel = @selector(setPlaybackSpeed:);
    if (!cell || ![cell respondsToSelector:setSpeedSel])
        return;
    @try {
        ((void (*)(id, SEL, float))objc_msgSend)(cell, setSpeedSel, speed);
    } @catch (__unused NSException *exception) {
    }
}

static BOOL SPKReelsIsRightEdgeFastReels(UICollectionViewCell *cell, id recognizer, BOOL *outNativeEligible) {
    if (outNativeEligible)
        *outNativeEligible = NO;
    if (!cell || ![recognizer isKindOfClass:[UIGestureRecognizer class]])
        return NO;

    CGFloat width = CGRectGetWidth(cell.bounds);
    if (width <= 1.0)
        return NO;

    CGFloat touchX = [(UIGestureRecognizer *)recognizer locationInView:cell].x;
    if (touchX <= width * 0.5)
        return NO;

    SEL fastReelsSel = @selector(isLongPressGestureForFastReels:cell:);
    id delegate = [cell respondsToSelector:@selector(delegate)]
                      ? ((id (*)(id, SEL))objc_msgSend)(cell, @selector(delegate))
                      : nil;
    if (delegate && [delegate respondsToSelector:fastReelsSel]) {
        BOOL eligible = NO;
        @try {
            eligible = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(delegate, fastReelsSel, recognizer, cell);
        } @catch (__unused NSException *exception) {
            eligible = NO;
        }
        if (eligible) {
            if (outNativeEligible)
                *outNativeEligible = YES;
            return YES;
        }
    }

    CGFloat edgeWidth = MAX(width * 0.16, 56.0);
    return touchX >= (width - edgeWidth);
}

static void SPKReelsCollectVisibleChromeView(UIView *candidate, NSMapTable<UIView *, NSNumber *> *storage) {
    if (![candidate isKindOfClass:[UIView class]] || !candidate.window || candidate.hidden || candidate.alpha <= 0.001)
        return;
    if ([storage objectForKey:candidate])
        return;
    [storage setObject:@(candidate.alpha) forKey:candidate];
}

static UIViewController *SPKReelsFindDescendantOfClass(UIViewController *root, Class targetClass) {
    if (!root || !targetClass)
        return nil;
    if ([root isKindOfClass:targetClass])
        return root;
    for (UIViewController *child in root.childViewControllers) {
        UIViewController *match = SPKReelsFindDescendantOfClass(child, targetClass);
        if (match)
            return match;
    }
    return nil;
}

static UIViewController *SPKReelsFindTabBarController(UIView *cell, UIViewController *feedVC, Class igTabBarVCClass) {
    if (!igTabBarVCClass)
        return nil;

    UIViewController *vc = feedVC;
    while (vc) {
        if ([vc isKindOfClass:igTabBarVCClass])
            return vc;
        vc = vc.parentViewController;
    }

    UIWindow *window = cell.window ?: [feedVC viewIfLoaded].window;
    UIViewController *match = SPKReelsFindDescendantOfClass(window.rootViewController, igTabBarVCClass);
    if (match)
        return match;

    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]])
            continue;
        for (UIWindow *sceneWindow in ((UIWindowScene *)scene).windows) {
            match = SPKReelsFindDescendantOfClass(sceneWindow.rootViewController, igTabBarVCClass);
            if (match)
                return match;
        }
    }
    return nil;
}

static NSMapTable<UIView *, NSNumber *> *SPKReelsCaptureVisibleChromeAlphas(UIView *cell) {
    UIViewController *feedVC = SPKReelsFeedViewControllerForCell(cell);
    NSMapTable<UIView *, NSNumber *> *alphas = [NSMapTable weakToStrongObjectsMapTable];

    if (feedVC) {
        if ([feedVC respondsToSelector:@selector(navigationBar)]) {
            UIView *navBar = ((id (*)(id, SEL))objc_msgSend)(feedVC, @selector(navigationBar));
            SPKReelsCollectVisibleChromeView(navBar, alphas);
        }

        id container = [SPKUtils getIvarForObj:feedVC name:"container"];
        SEL containerHeaderSel = NSSelectorFromString(@"sundialFeedContainerHeaderView");
        if (container && [container respondsToSelector:containerHeaderSel]) {
            UIView *headerView = ((id (*)(id, SEL))objc_msgSend)(container, containerHeaderSel);
            SPKReelsCollectVisibleChromeView(headerView, alphas);
        }

        UIView *bottomBar = [SPKUtils getIvarForObj:feedVC name:"bottomBar"];
        SPKReelsCollectVisibleChromeView(bottomBar, alphas);

        SPKReelsCollectVisibleChromeView(feedVC.tabBarController.tabBar, alphas);
    }

    Class igTabBarVCClass = NSClassFromString(@"IGTabBarController");
    UIViewController *igTabBarVC = SPKReelsFindTabBarController(cell, feedVC, igTabBarVCClass);
    if (igTabBarVC) {
        if ([igTabBarVC respondsToSelector:@selector(tabBar)]) {
            UIView *tabBar = ((id (*)(id, SEL))objc_msgSend)(igTabBarVC, @selector(tabBar));
            SPKReelsCollectVisibleChromeView(tabBar, alphas);
        }
        UIView *legacyTabBar = [SPKUtils getIvarForObj:igTabBarVC name:"_tabBar"];
        SPKReelsCollectVisibleChromeView(legacyTabBar, alphas);

        id nativeCoordinator = [SPKUtils getIvarForObj:igTabBarVC name:"_nativeTabBarControllerCoordinator"];
        SEL viewControllerSel = @selector(viewController);
        id nativeVC = [nativeCoordinator respondsToSelector:viewControllerSel]
                          ? ((id (*)(id, SEL))objc_msgSend)(nativeCoordinator, viewControllerSel)
                          : nil;
        if ([nativeVC respondsToSelector:@selector(tabBar)]) {
            UIView *nativeTabBar = ((id (*)(id, SEL))objc_msgSend)(nativeVC, @selector(tabBar));
            SPKReelsCollectVisibleChromeView(nativeTabBar, alphas);
        }
        if ([nativeVC isKindOfClass:[UITabBarController class]]) {
            SPKReelsCollectVisibleChromeView(((UITabBarController *)nativeVC).tabBar, alphas);
        }
    }

    return alphas;
}

static void SPKReelsApplyHoldUI(UICollectionViewCell *cell, SPKReelsHoldState *state, BOOL hide, BOOL animated) {
    if (!cell || !state)
        return;

    void (^apply)(void) = ^{
        CGFloat targetOverlayAlpha = hide ? 0.0 : state.previousOverlayAlpha;
        if ([cell respondsToSelector:@selector(setControlOverlayAlpha:shouldUpdateVideoControls:shouldUpdateSubtitleOverlay:shouldUpdateGlow:)]) {
            [(IGSundialViewerVideoCell *)cell setControlOverlayAlpha:targetOverlayAlpha
                                            shouldUpdateVideoControls:YES
                                          shouldUpdateSubtitleOverlay:YES
                                                     shouldUpdateGlow:YES];
        }
        if ([cell respondsToSelector:@selector(setScrubberAlpha:)]) {
            CGFloat targetScrubber = hide ? 0.0 : (state.hasSavedScrubberAlpha ? state.previousScrubberAlpha : state.previousOverlayAlpha);
            [(IGSundialViewerVideoCell *)cell setScrubberAlpha:targetScrubber];
        }
        if ([cell respondsToSelector:@selector(setProgressIndicatorAlpha:)]) {
            CGFloat targetProgress = hide ? 0.0 : state.previousOverlayAlpha;
            [(IGSundialViewerVideoCell *)cell setProgressIndicatorAlpha:targetProgress];
        }
        for (UIView *chromeView in state.savedChromeAlphas) {
            NSNumber *savedAlpha = [state.savedChromeAlphas objectForKey:chromeView];
            chromeView.alpha = hide ? 0.0 : savedAlpha.doubleValue;
        }
    };

    if (animated) {
        UIViewAnimationOptions options = UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction;
        [UIView animateWithDuration:kSPKReelsHoldFadeDuration delay:0.0 options:options animations:apply completion:nil];
    } else {
        [UIView performWithoutAnimation:apply];
    }
}

@interface NSObject (SPKReelsHoldToPauseSelectors)
- (nullable id)delegate;
- (nullable id)playbackSpeed;
- (void)setPlaybackSpeed:(float)speed;
- (BOOL)isLongPressGestureForFastReels:(nullable id)recognizer cell:(nullable id)cell;
@end

static void SPKReelsBeginHoldOnCell(UICollectionViewCell *cell) {
    if (SPKReelsScrollViewIsActivelyScrolling(cell))
        return;

    SPKReelsHoldState *state = SPKReelsHoldStateForCell(cell, YES);
    if (!state || state.active)
        return;

    state.active = YES;
    if (SPKReelsCellIsPlaying(cell)) {
        SPKReelsSetCellPlaying(cell, NO);
        state.pausedByHold = YES;
    } else {
        state.pausedByHold = NO;
    }

    state.previousOverlayAlpha = SPKReelsCurrentOverlayAlpha(cell);
    BOOL foundScrubber = NO;
    state.previousScrubberAlpha = SPKReelsCurrentScrubberAlpha(cell, &foundScrubber);
    state.hasSavedScrubberAlpha = foundScrubber;
    state.savedChromeAlphas = SPKReelsCaptureVisibleChromeAlphas(cell);
    sSPKReelsActiveHoldCell = cell;

    SPKReelsApplyHoldUI(cell, state, YES, YES);
}

static void SPKReelsEndHoldOnCell(UICollectionViewCell *cell, BOOL animated, BOOL allowResume) {
    SPKReelsHoldState *state = SPKReelsHoldStateForCell(cell, NO);
    if (!state)
        return;

    state.nativeFastReels = NO;
    if (state.customFastReels) {
        state.customFastReels = NO;
        state.lastLongPressEndWallTime = CACurrentMediaTime();
        float restoreSpeed = state.previousPlaybackSpeed > 0.1f ? state.previousPlaybackSpeed : 1.0f;
        SPKReelsApplyCellPlaybackSpeed(cell, restoreSpeed);
    }

    if (!state.active)
        return;

    state.active = NO;
    state.lastLongPressEndWallTime = CACurrentMediaTime();
    BOOL shouldResume = allowResume && state.pausedByHold;
    state.pausedByHold = NO;
    if (sSPKReelsActiveHoldCell == cell)
        sSPKReelsActiveHoldCell = nil;

    SPKReelsApplyHoldUI(cell, state, NO, animated);
    state.savedChromeAlphas = nil;
    state.hasSavedScrubberAlpha = NO;

    if (shouldResume)
        SPKReelsSetCellPlaying(cell, YES);
}

%group SPKReelsHoldToPauseHooks

%hook IGSundialViewerVideoCell

- (void)gestureController:(id)controller didObserveSingleTap:(id)recognizer {
    if (SPKReelsShouldSuppressTap(controller, (UICollectionViewCell *)self))
        return;
    %orig(controller, recognizer);
}

- (void)gestureController:(id)controller didObserveDoubleTap:(id)recognizer {
    // Double-tap-to-like on Reels is disabled; liking works only via the Like button.
}

- (void)gestureController:(id)controller didObserveLongPressBegin:(id)recognizer {
    SPKReelsApplyFastLongPressToGestureController(controller);

    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    SPKReelsHoldState *existing = SPKReelsHoldStateForCell(cell, NO);
    if (existing.active || existing.nativeFastReels || existing.customFastReels)
        return;

    if (SPKReelsScrollViewIsActivelyScrolling(cell))
        return;

    SPKReelsMarkLongPressBeganOnController(controller);

    BOOL nativeEligible = NO;
    if (SPKReelsIsRightEdgeFastReels(cell, recognizer, &nativeEligible)) {
        if (nativeEligible) {
            SPKReelsHoldState *state = SPKReelsHoldStateForCell(cell, YES);
            state.nativeFastReels = YES;
            %orig(controller, recognizer);
            return;
        }
        if (SPKReelsCellIsPlaying(cell) && [cell respondsToSelector:@selector(setPlaybackSpeed:)]) {
            SPKReelsHoldState *state = SPKReelsHoldStateForCell(cell, YES);
            state.previousPlaybackSpeed = SPKReelsReadCellPlaybackSpeed(cell);
            state.customFastReels = YES;
            SPKReelsApplyCellPlaybackSpeed(cell, kSPKReelsFastForwardSpeed);
            return;
        }
    }

    SPKReelsBeginHoldOnCell(cell);
}

- (void)gestureController:(id)controller didObserveLongPressChange:(id)recognizer {
    SPKReelsHoldState *state = SPKReelsHoldStateForCell((UICollectionViewCell *)self, NO);
    if (state.nativeFastReels) {
        %orig(controller, recognizer);
        return;
    }
    if (state.active || state.customFastReels)
        return;
    %orig(controller, recognizer);
}

- (void)gestureController:(id)controller didObserveLongPressEnd:(id)recognizer {
    SPKReelsMarkLongPressEndedOnController(controller);

    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    SPKReelsHoldState *state = SPKReelsHoldStateForCell(cell, NO);
    if (state.nativeFastReels) {
        state.nativeFastReels = NO;
        state.lastLongPressEndWallTime = CACurrentMediaTime();
        %orig(controller, recognizer);
        return;
    }
    if (state.customFastReels) {
        SPKReelsEndHoldOnCell(cell, NO, NO);
        return;
    }
    if (!state.active) {
        %orig(controller, recognizer);
        return;
    }
    SPKReelsEndHoldOnCell(cell, YES, YES);
}

- (BOOL)gestureControllerShouldAllowInteraction:(id)controller {
    SPKReelsApplyFastLongPressToGestureController(controller);
    return %orig(controller);
}

- (void)didMoveToWindow {
    %orig;
    SPKReelsApplyFastLongPressToCell((UICollectionViewCell *)self);
}

- (void)prepareForReuse {
    SPKReelsEndHoldOnCell((UICollectionViewCell *)self, NO, NO);
    %orig;
    SPKReelsApplyFastLongPressToCell((UICollectionViewCell *)self);
}

%end

%hook IGSundialFeedViewController

- (void)viewWillDisappear:(BOOL)animated {
    UICollectionViewCell *activeCell = sSPKReelsActiveHoldCell;
    if (activeCell && SPKReelsFeedViewControllerForCell(activeCell) == (UIViewController *)self)
        SPKReelsEndHoldOnCell(activeCell, NO, NO);
    %orig(animated);
}

%end

%hook UILongPressGestureRecognizer

- (void)setMinimumPressDuration:(NSTimeInterval)minimumPressDuration {
    if (minimumPressDuration > kSPKReelsHoldMinimumPressDuration + 0.001 &&
        SPKReelsIsGestureControllerLongPress(self)) {
        minimumPressDuration = kSPKReelsHoldMinimumPressDuration;
    }
    %orig(minimumPressDuration);
}

%end

%end

%group SPKReelsHoldGestureDurationHooks

%hook IGSundialMediaGestureController

- (instancetype)initWithView:(id)view overlayController:(id)overlayController delegate:(id)delegate {
    id instance = %orig;
    SPKReelsApplyFastLongPressToGestureController(instance);
    return instance;
}

- (void)setLongPressDuration:(double)duration {
    %orig(MIN(duration, kSPKReelsHoldMinimumPressDuration));
    SPKReelsApplyFastLongPressToGestureController(self);
}

- (void)setSingleTapTimeout:(double)timeout {
    %orig(MIN(timeout, kSPKReelsHoldMaxTapTimeout));
    SPKReelsApplyFastLongPressToGestureController(self);
}

- (void)prepareForReuse {
    %orig;
    SPKReelsApplyFastLongPressToGestureController(self);
}

- (void)observeLongPress:(UIGestureRecognizer *)recognizer {
    UIGestureRecognizerState st = recognizer.state;
    if (st == UIGestureRecognizerStateBegan) {
        SPKReelsMarkLongPressBeganOnController(self);
    } else if (st == UIGestureRecognizerStateEnded ||
               st == UIGestureRecognizerStateCancelled ||
               st == UIGestureRecognizerStateFailed) {
        SPKReelsMarkLongPressEndedOnController(self);
    }
    %orig(recognizer);
}

- (void)observeSingleTap:(id)recognizer {
    if (SPKReelsShouldSuppressTap(self, nil))
        return;
    %orig(recognizer);
}

- (void)observeDoubleTap:(id)recognizer {
    // Double-tap-to-like on Reels is disabled; liking works only via the Like button.
}

- (void)observeControlRegionTap:(id)recognizer {
    if (SPKReelsShouldSuppressTap(self, nil))
        return;
    %orig(recognizer);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    SPKReelsApplyFastLongPressToGestureController(self);
    UIGestureRecognizer *doubleTap = [SPKUtils getIvarForObj:self name:"doubleTapRecognizer"];
    if (doubleTap && gestureRecognizer == doubleTap)
        return NO;
    if (touch && touch.phase == UITouchPhaseBegan) {
        SPKReelsMGCState *mgcState = SPKReelsMGCStateForController(self, YES);
        if (mgcState && fabs(touch.timestamp - mgcState.lastTouchBeganTimestamp) > 0.0005) {
            mgcState.lastTouchBeganTimestamp = touch.timestamp;
            mgcState.holdTriggeredInCurrentTouch = NO;
            mgcState.lastNewTouchWallTime = CACurrentMediaTime();
        }
    }
    return %orig(gestureRecognizer, touch);
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    SPKReelsApplyFastLongPressToGestureController(self);
    UIGestureRecognizer *doubleTap = [SPKUtils getIvarForObj:self name:"doubleTapRecognizer"];
    if (doubleTap && gestureRecognizer == doubleTap)
        return NO;
    UIGestureRecognizer *longPress = [SPKUtils getIvarForObj:self name:"longPressRecognizer"];
    if (longPress && gestureRecognizer == longPress &&
        SPKReelsScrollViewIsActivelyScrolling(gestureRecognizer.view)) {
        return NO;
    }
    UIGestureRecognizer *singleTap = [SPKUtils getIvarForObj:self name:"singleTapRecognizer"];
    UIGestureRecognizer *controlTap = [SPKUtils getIvarForObj:self name:"controlRegionTapRecognizer"];
    if ((gestureRecognizer == singleTap || gestureRecognizer == controlTap) &&
        SPKReelsShouldSuppressTap(self, nil)) {
        return NO;
    }
    return %orig(gestureRecognizer);
}

%end

%end

%group SPKReelsTimeoutTapHooks

%hook IGTimeoutTapGestureRecognizer

- (void)setTapTimeout:(double)tapTimeout {
    if (tapTimeout > kSPKReelsHoldMaxTapTimeout + 0.001 &&
        SPKReelsIsGestureControllerSingleTap((UITapGestureRecognizer *)self)) {
        tapTimeout = kSPKReelsHoldMaxTapTimeout;
    }
    %orig(tapTimeout);
}

%end

%end

%group SPKReelsPhotoDoubleTapHooks

%hook IGSundialViewerPhotoCell

- (void)gestureController:(id)controller didObserveDoubleTap:(id)recognizer {
}

%end

%end

%group SPKReelsCarouselDoubleTapHooks

%hook IGSundialViewerCarouselCell

- (void)gestureController:(id)controller didObserveDoubleTap:(id)recognizer {
}

%end

%end

extern "C" void SPKInstallReelsHoldToPauseHooks(void) {
    if (!NSClassFromString(@"IGSundialViewerVideoCell") || !NSClassFromString(@"IGSundialFeedViewController"))
        return;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        %init(SPKReelsHoldToPauseHooks);
        Class gestureControllerClass = SPKReelsGestureControllerClass();
        if (gestureControllerClass) {
            %init(SPKReelsHoldGestureDurationHooks, IGSundialMediaGestureController = gestureControllerClass);
        }
        Class timeoutTapClass = NSClassFromString(@"IGTimeoutTapGestureRecognizer");
        if (timeoutTapClass) {
            %init(SPKReelsTimeoutTapHooks, IGTimeoutTapGestureRecognizer = timeoutTapClass);
        }
        Class photoCellClass = SPKResolveIGClass(@"IGSundialViewerPhotoCell.IGSundialViewerPhotoCellSwift",
                                                 @"IGSundialViewerPhotoCell");
        if (photoCellClass) {
            %init(SPKReelsPhotoDoubleTapHooks, IGSundialViewerPhotoCell = photoCellClass);
        }
        Class carouselCellClass = NSClassFromString(@"IGSundialViewerCarouselCell");
        if (carouselCellClass) {
            %init(SPKReelsCarouselDoubleTapHooks, IGSundialViewerCarouselCell = carouselCellClass);
        }
    });
}
