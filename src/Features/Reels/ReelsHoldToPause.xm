#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#import "../../InstagramHeaders.h"
#import "../../Utils.h"
#import "ReelsPlaybackControls.h"

// Always-on hold-to-pause with clean UI hiding on Reels.
// Holding on the video cell suppresses Instagram's long-press menu / 2x / scrub
// handlers (`gestureController:didObserveLongPressBegin:` et al.), pauses playback
// only if currently playing via `ReelsPlaybackControls` helpers, and fades out
// the overlay controls and outer viewer chrome while preserving prior state.

static const void *kSPKReelsHoldStateAssocKey = &kSPKReelsHoldStateAssocKey;
static const NSTimeInterval kSPKReelsHoldMinimumPressDuration = 0.14;
static const NSTimeInterval kSPKReelsHoldFadeDuration = 0.12;

static __weak UICollectionViewCell *sSPKReelsActiveHoldCell = nil;

@interface SPKReelsHoldState : NSObject
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL pausedByHold;
@property (nonatomic, assign) CGFloat previousOverlayAlpha;
@property (nonatomic, assign) BOOL hasSavedScrubberAlpha;
@property (nonatomic, assign) CGFloat previousScrubberAlpha;
@property (nonatomic, strong, nullable) NSMapTable<UIView *, NSNumber *> *savedChromeAlphas;
@end

@implementation SPKReelsHoldState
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

static void SPKReelsApplyFastLongPressToGestureController(id gestureController) {
    if (!gestureController)
        return;

    UIGestureRecognizer *recognizer = [SPKUtils getIvarForObj:gestureController name:"longPressRecognizer"];
    if ([recognizer isKindOfClass:[UILongPressGestureRecognizer class]]) {
        UILongPressGestureRecognizer *longPress = (UILongPressGestureRecognizer *)recognizer;
        if (longPress.minimumPressDuration > kSPKReelsHoldMinimumPressDuration + 0.001)
            longPress.minimumPressDuration = kSPKReelsHoldMinimumPressDuration;
    }
}

static void SPKReelsApplyFastLongPressToCell(UICollectionViewCell *cell) {
    if (!cell)
        return;
    id gestureController = [SPKUtils getIvarForObj:cell name:"_gestureController"]
                               ?: [SPKUtils getIvarForObj:cell name:"$__lazy_storage_$_gestureController"];
    SPKReelsApplyFastLongPressToGestureController(gestureController);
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

static void SPKReelsBeginHoldOnCell(UICollectionViewCell *cell) {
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
    if (!state || !state.active)
        return;

    state.active = NO;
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

- (void)gestureController:(id)controller didObserveLongPressBegin:(id)recognizer {
    SPKReelsBeginHoldOnCell((UICollectionViewCell *)self);
}

- (void)gestureController:(id)controller didObserveLongPressChange:(id)recognizer {
    SPKReelsHoldState *state = SPKReelsHoldStateForCell((UICollectionViewCell *)self, NO);
    if (state.active)
        return;
    %orig(controller, recognizer);
}

- (void)gestureController:(id)controller didObserveLongPressEnd:(id)recognizer {
    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    SPKReelsHoldState *state = SPKReelsHoldStateForCell(cell, NO);
    if (!state.active) {
        %orig(controller, recognizer);
        return;
    }
    SPKReelsEndHoldOnCell(cell, YES, YES);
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

- (void)prepareForReuse {
    %orig;
    SPKReelsApplyFastLongPressToGestureController(self);
}

%end

%end

extern "C" void SPKInstallReelsHoldToPauseHooks(void) {
    if (!NSClassFromString(@"IGSundialViewerVideoCell") || !NSClassFromString(@"IGSundialFeedViewController"))
        return;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        %init(SPKReelsHoldToPauseHooks);
        Class gestureControllerClass = SPKResolveIGClass(@"IGSundialMediaGestureController.IGSundialMediaGestureController",
                                                         @"IGSundialMediaGestureController");
        if (gestureControllerClass) {
            %init(SPKReelsHoldGestureDurationHooks, IGSundialMediaGestureController = gestureControllerClass);
        }
    });
}
