#import "Gravitation.h"

// Keys for storing original icon state before gravity simulation
static const void *kOriginalCenterKey = &kOriginalCenterKey;
static const void *kOriginalTransformKey = &kOriginalTransformKey;
static const void *kOriginalBoundsKey = &kOriginalBoundsKey;

// Runtime state
static __weak SBIconListView *activeGravityList;
static NSTimeInterval lastShakeTimestamp = 0.0;
static NSTimeInterval lastAccelerationSpike = 0.0;
static CMMotionManager *hardwareShakeDetector = nil;

// Preferences
static BOOL isTweakEnabled = YES;
static BOOL isFingerGravityEnabled = YES;
static BOOL shouldWidgetsFall = YES;
static BOOL dynamicIslandCollision = NO;
static CGFloat bounciness = 0.35;

// #pragma mark - Preferences Loading

static void loadPreferences(void) {
    isTweakEnabled = YES;
    isFingerGravityEnabled = YES;
    shouldWidgetsFall = YES;
    dynamicIslandCollision = NO;
    bounciness = 0.35;

    CFPreferencesAppSynchronize(CFSTR("me.kritanta.gravitationprefs"));

    Boolean exists = false;
    Boolean bVal = CFPreferencesGetAppBooleanValue(CFSTR("tweakEnabled"), CFSTR("me.kritanta.gravitationprefs"), &exists);
    if (exists) isTweakEnabled = bVal;

    bVal = CFPreferencesGetAppBooleanValue(CFSTR("fingerGravity"), CFSTR("me.kritanta.gravitationprefs"), &exists);
    if (exists) isFingerGravityEnabled = bVal;

    bVal = CFPreferencesGetAppBooleanValue(CFSTR("widgetsFall"), CFSTR("me.kritanta.gravitationprefs"), &exists);
    if (exists) shouldWidgetsFall = bVal;

    bVal = CFPreferencesGetAppBooleanValue(CFSTR("dynamicIslandCollision"), CFSTR("me.kritanta.gravitationprefs"), &exists);
    if (exists) dynamicIslandCollision = bVal;

    CFPropertyListRef bRef = CFPreferencesCopyAppValue(CFSTR("bounciness"), CFSTR("me.kritanta.gravitationprefs"));
    if (bRef) {
        if (CFGetTypeID(bRef) == CFNumberGetTypeID()) {
            bounciness = [(__bridge NSNumber *)bRef doubleValue];
            if (bounciness < 0.0) bounciness = 0.0;
            if (bounciness > 1.0) bounciness = 1.0;
        }
        CFRelease(bRef);
    }
}

// #pragma mark - Check if Home Screen is Currently Active

static SBIconController *iconController(void) {
    return [%c(SBIconController) sharedInstance];
}

static SBHIconManager *homeIconManager(void) {
    SBIconController *controller = iconController();
    return [controller respondsToSelector:@selector(iconManager)] ? controller.iconManager : nil;
}

static SBIconListView *currentIconList(void) {
    SBHIconManager *manager = homeIconManager();
    if ([manager respondsToSelector:@selector(isShowingSpotlightOrLeadingCustomView)] &&
        manager.isShowingSpotlightOrLeadingCustomView) return nil;
    if ([manager respondsToSelector:@selector(isEditing)] && manager.isEditing) return nil;
    if ([manager respondsToSelector:@selector(isOverlayTodayOrLibraryViewVisible)] &&
        manager.isOverlayTodayOrLibraryViewVisible) return nil;
    if ([manager respondsToSelector:@selector(isMainDisplayLibraryViewVisible)] &&
        manager.isMainDisplayLibraryViewVisible) return nil;
    if ([manager respondsToSelector:@selector(isLibraryViewControllerVisible)] &&
        manager.isLibraryViewControllerVisible) return nil;

    SBFolderController *folder = [manager respondsToSelector:@selector(openedFolderController)] ?
        manager.openedFolderController : nil;
    if (folder) {
        return [folder respondsToSelector:@selector(currentIconListView)] ? folder.currentIconListView : nil;
    }
    if ([manager respondsToSelector:@selector(currentRootIconList)]) return manager.currentRootIconList;

    SBIconController *controller = iconController();
    return [controller respondsToSelector:@selector(currentRootIconList)] ? controller.currentRootIconList : nil;
}

static BOOL isHomeScreenVisible(void) {
    // 1. If an application is currently frontmost, we are inside an app!
    SpringBoard *sb = (SpringBoard *)[UIApplication sharedApplication];
    if ([sb respondsToSelector:@selector(_accessibilityFrontMostApplication)]) {
        if ([sb _accessibilityFrontMostApplication] != nil) {
            return NO; // Inside an application, do NOT trigger!
        }
    }

    // 2. If locked or screen is off, do NOT trigger
    SBLockScreenManager *lockScreenMgr = [%c(SBLockScreenManager) sharedInstance];
    if (lockScreenMgr) {
        if ([lockScreenMgr respondsToSelector:@selector(isScreenOn)] && !lockScreenMgr.isScreenOn) {
            return NO;
        }
        if ([lockScreenMgr respondsToSelector:@selector(isLockScreenVisible)] && [lockScreenMgr isLockScreenVisible]) {
            return NO;
        }
        if ([lockScreenMgr respondsToSelector:@selector(isUILocked)] && [lockScreenMgr isUILocked]) {
            return NO;
        }
    }

    // 3. If CoverSheet / Notification Center is pulled down, do NOT trigger
    id coverSheet = [%c(SBCoverSheetPresentationManager) sharedInstance];
    if ([coverSheet respondsToSelector:@selector(isVisible)] && [coverSheet isVisible]) {
        return NO;
    }

    // 4. Verify that the Home Screen window is visible
    BOOL foundVisibleHomeWindow = NO;
    for (UIWindow *win in [[UIApplication sharedApplication] windows]) {
        if ([win isKindOfClass:%c(SBHomeScreenWindow)]) {
            if (!win.hidden && win.alpha > 0.05) {
                foundVisibleHomeWindow = YES;
                break;
            }
        }
    }

    return foundVisibleHomeWindow;
}

// #pragma mark - Shake Trigger Handler

static void handleShakeTrigger(void) {
    NSTimeInterval now = CACurrentMediaTime();
    if (now - lastShakeTimestamp < 0.7) {
        return; // Debounce rapid shakes
    }
    if (!isTweakEnabled) return;

    // CRITICAL: Only trigger when ON HOME SCREEN (no app open!)
    if (!isHomeScreenVisible()) {
        return;
    }

    // Do not trigger while editing icons (jiggle mode)
    SBIconController *iconController = [%c(SBIconController) sharedInstance];
    if (iconController && [iconController respondsToSelector:@selector(isEditing)] && [iconController isEditing]) {
        return;
    }

    SBIconListView *list = currentIconList();
    if (!list && !activeGravityList) return;
    lastShakeTimestamp = now;
    if (activeGravityList) {
        if (activeGravityList == list) {
            [activeGravityList stopGravitySimulation];
        } else {
            [activeGravityList gravitation_restoreImmediately];
        }
    } else if (list.window && !list.hidden && list.alpha >= 0.05 &&
               CGRectGetWidth(list.bounds) >= 100 && CGRectGetHeight(list.bounds) >= 100) {
        [list startGravitySimulation];
    }
}

static void restoreIfHomeScreenChanged(void) {
    SBIconListView *list = activeGravityList;
    if (list && (!list.window || !isHomeScreenVisible() || list != currentIconList())) {
        [list gravitation_restoreImmediately];
    }
}

// #pragma mark - Hardware Accelerometer Shake Detector (CoreMotion Fallback)

static void startHardwareShakeDetector(void) {
    if (hardwareShakeDetector) return;

    hardwareShakeDetector = [[CMMotionManager alloc] init];
    if (hardwareShakeDetector.isAccelerometerAvailable) {
        // 30 Hz polling uses negligible CPU/battery
        hardwareShakeDetector.accelerometerUpdateInterval = 1.0 / 30.0;
        [hardwareShakeDetector startAccelerometerUpdatesToQueue:[NSOperationQueue mainQueue]
                                                    withHandler:^(CMAccelerometerData * _Nullable data, NSError * _Nullable error) {
            if (error || !data) return;

            restoreIfHomeScreenChanged();
            if (!isTweakEnabled) return;

            CMAcceleration a = data.acceleration;
            if (a.x * a.x + a.y * a.y + a.z * a.z > 2.2 * 2.2) {
                NSTimeInterval now = CACurrentMediaTime();
                BOOL firstSpike = now - lastAccelerationSpike >= 0.7;
                lastAccelerationSpike = now;
                if (firstSpike) handleShakeTrigger();
            }
        }];
    }
}

// #pragma mark - UIKit Motion Shake Hook (Only Home Screen Window)

%hook SBHomeScreenWindow

- (void)motionEnded:(UIEventSubtype)motion withEvent:(UIEvent *)event {
    %orig;
    if (motion == UIEventSubtypeMotionShake && CACurrentMediaTime() - lastAccelerationSpike >= 0.7) {
        handleShakeTrigger();
    }
}

%end

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    startHardwareShakeDetector();
}

%end

// #pragma mark - SBIconListView Hook

%hook SBIconListView

%property (nonatomic, assign) BOOL isGravitySimulating;
%property (nonatomic, strong) UIDynamicAnimator *gravityAnimator;
%property (nonatomic, strong) UIGravityBehavior *gravityBehavior;
%property (nonatomic, strong) UICollisionBehavior *gravityCollisionBehavior;
%property (nonatomic, strong) UIDynamicItemBehavior *gravityItemBehavior;
%property (nonatomic, strong) UIFieldBehavior *gravityFingerBehavior;
%property (nonatomic, strong) CMMotionManager *gravityMotionManager;
%property (nonatomic, strong) NSMutableArray *gravityFallingViews;
%property (nonatomic, strong) UIViewPropertyAnimator *gravityReturnAnimator;
%property (nonatomic, copy) GRVScrollRestoration gravitation_restoreScrolling;

- (void)willMoveToWindow:(UIWindow *)window {
    if (window != self.window) [self gravitation_restoreImmediately];
    %orig;
}

- (void)willRemoveSubview:(UIView *)view {
    if (self.isGravitySimulating && objc_getAssociatedObject(view, kOriginalCenterKey)) {
        [self gravitation_restoreImmediately];
    }
    %orig;
}

- (void)setBounds:(CGRect)bounds {
    if (self.isGravitySimulating && !CGRectEqualToRect(self.bounds, bounds)) {
        [self gravitation_restoreImmediately];
    }
    %orig;
}

- (void)dealloc {
    [self.gravityMotionManager stopDeviceMotionUpdates];
    GRVScrollRestoration restoreScrolling = self.gravitation_restoreScrolling;
    if (restoreScrolling) restoreScrolling();
    %orig;
}

- (void)layoutIconsNow {
    if (!self.isGravitySimulating) %orig;
}

- (void)layoutSubviews {
    if (!self.isGravitySimulating) %orig;
}

// #pragma mark - Start Gravity Simulation (Smooth, Fluid Gliding Motion)

%new
- (void)startGravitySimulation {
    if (activeGravityList) return;

    UIScrollView *scrollView = nil;
    for (UIView *parent = self.superview; parent; parent = parent.superview) {
        if ([parent isKindOfClass:[UIScrollView class]]) {
            scrollView = (UIScrollView *)parent;
            break;
        }
    }
    if (scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating) return;

    NSMutableArray<UIView *> *fallingViews = [NSMutableArray array];
    NSMutableArray<UIView *> *obstacleViews = [NSMutableArray array];

    for (UIView *subview in self.subviews) {
        if (subview.hidden || subview.alpha < 0.05 || CGRectIsEmpty(subview.frame)) continue;

        BOOL isIconView = [subview isKindOfClass:%c(SBIconView)];
        BOOL isWidgetContainer = [subview isKindOfClass:%c(SBHWidgetContainerView)];
        if (!isIconView && !isWidgetContainer) continue;

        BOOL isWidget = isWidgetContainer;
        if (isIconView) {
            SBIcon *icon = [(SBIconView *)subview respondsToSelector:@selector(icon)] ? [(SBIconView *)subview icon] : nil;
            if (icon && [icon respondsToSelector:@selector(isWidgetIcon)] && [icon isWidgetIcon]) {
                isWidget = YES;
            }
        }

        if (isWidget && !shouldWidgetsFall) {
            [obstacleViews addObject:subview];
            continue;
        }

        // SAVE EXACT PRE-PHYSICS GEOMETRY (ZERO WRONG PLACEMENT BUGS ON RETURN)
        objc_setAssociatedObject(subview, kOriginalCenterKey, [NSValue valueWithCGPoint:subview.center], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(subview, kOriginalTransformKey, [NSValue valueWithCGAffineTransform:subview.transform], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(subview, kOriginalBoundsKey, [NSValue valueWithCGRect:subview.bounds], OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        [fallingViews addObject:subview];
    }

    if (fallingViews.count == 0) return;

    self.isGravitySimulating = YES;
    activeGravityList = self;
    if (scrollView) {
        BOOL wasEnabled = scrollView.scrollEnabled;
        __weak UIScrollView *weakScrollView = scrollView;
        self.gravitation_restoreScrolling = ^{
            weakScrollView.scrollEnabled = wasEnabled;
        };
        scrollView.scrollEnabled = NO;
    }
    self.gravityFallingViews = fallingViews;

    // 1. UIDynamicAnimator
    UIDynamicAnimator *animator = [[UIDynamicAnimator alloc] initWithReferenceView:self];
    self.gravityAnimator = animator;

    // 2. Gravity Behavior (smooth, natural slide like original Gravitation)
    UIGravityBehavior *gravity = [[UIGravityBehavior alloc] initWithItems:fallingViews];
    gravity.magnitude = 1.0; // Natural 1.0g fall instead of abrupt drop
    [animator addBehavior:gravity];
    self.gravityBehavior = gravity;

    // 3. Collision Behavior
    UICollisionBehavior *collision = [[UICollisionBehavior alloc] initWithItems:fallingViews];
    CGRect collisionBounds = self.bounds;
    SBHIconManager *manager = homeIconManager();
    UIView *dock = [manager respondsToSelector:@selector(dockListView)] ? manager.dockListView : nil;
    if (dock.window && dock.window == self.window && !dock.hidden && dock.alpha >= 0.05) {
        CGRect dockFrame = [dock convertRect:dock.bounds toView:self];
        CGFloat floorY = CGRectGetMinY(dockFrame);
        for (UIView *view in fallingViews) {
            floorY = MAX(floorY, CGRectGetMaxY(view.frame));
        }
        collisionBounds.size.height = MIN(CGRectGetHeight(collisionBounds),
                                          floorY - CGRectGetMinY(collisionBounds));
    }
    [collision addBoundaryWithIdentifier:@"ScreenEdges"
                                 forPath:[UIBezierPath bezierPathWithRect:collisionBounds]];
    collision.collisionMode = UICollisionBehaviorModeEverything;

    // iPhone 14 Pro Max: Dynamic Island Boundary
    CGFloat screenW = self.bounds.size.width;
    if (dynamicIslandCollision && screenW >= 375.0) {
        CGRect islandRect = CGRectMake((screenW - 126.0) / 2.0, 11.0, 126.0, 37.0);
        UIBezierPath *islandPath = [UIBezierPath bezierPathWithRoundedRect:islandRect cornerRadius:18.5];
        [collision addBoundaryWithIdentifier:@"DynamicIsland" forPath:islandPath];
    }

    // Static widget obstacle boundaries (if widgets fall option is disabled)
    for (UIView *obs in obstacleViews) {
        UIBezierPath *obsPath = [UIBezierPath bezierPathWithRoundedRect:obs.frame cornerRadius:22.0];
        [collision addBoundaryWithIdentifier:[NSString stringWithFormat:@"Widget_%p", obs] forPath:obsPath];
    }

    [animator addBehavior:collision];
    self.gravityCollisionBehavior = collision;

    // 4. Dynamic Item Behavior (Smooth Sliding Physics)
    UIDynamicItemBehavior *itemProps = [[UIDynamicItemBehavior alloc] initWithItems:fallingViews];
    itemProps.elasticity = bounciness;    // Soft, pleasant bounce (0.35)
    itemProps.friction = 0.30;            // Gentle surface friction
    itemProps.resistance = 0.45;          // Fluid air resistance so icons glide smoothly
    itemProps.angularResistance = 0.50;   // Controlled, smooth rotation
    itemProps.allowsRotation = YES;
    [animator addBehavior:itemProps];
    self.gravityItemBehavior = itemProps;

    // 5. Accelerometer / Gyroscope (CoreMotion)
    CMMotionManager *mgr = [[CMMotionManager alloc] init];
    self.gravityMotionManager = mgr;
    if (mgr.isDeviceMotionAvailable) {
        mgr.deviceMotionUpdateInterval = 1.0 / 60.0;
        __weak typeof(self) weakSelf = self;
        __weak CMMotionManager *weakManager = mgr;
        [mgr startDeviceMotionUpdatesToQueue:[NSOperationQueue mainQueue]
                                 withHandler:^(CMDeviceMotion * _Nullable motion, NSError * _Nullable error) {
            SBIconListView *list = weakSelf;
            if (error || !motion || list.gravityMotionManager != weakManager || !list.gravityBehavior) return;
            // Smooth, natural physics vector
            CGFloat gx = motion.gravity.x * 1.2;
            CGFloat gy = -motion.gravity.y * 1.2;
            list.gravityBehavior.gravityDirection = CGVectorMake(gx, gy);
        }];
    }
}

// #pragma mark - Restore icons

%new
- (void)gravitation_stopPhysics {
    [self.gravityMotionManager stopDeviceMotionUpdates];
    self.gravityMotionManager = nil;
    [self.gravityAnimator removeAllBehaviors];
    self.gravityAnimator = nil;
    self.gravityBehavior = nil;
    self.gravityCollisionBehavior = nil;
    self.gravityItemBehavior = nil;
    self.gravityFingerBehavior = nil;
}

%new
- (void)gravitation_restoreGeometry {
    for (UIView *view in self.gravityFallingViews) {
        if (view.superview != self) continue;
        view.transform = [objc_getAssociatedObject(view, kOriginalTransformKey) CGAffineTransformValue];
        view.bounds = [objc_getAssociatedObject(view, kOriginalBoundsKey) CGRectValue];
        view.center = [objc_getAssociatedObject(view, kOriginalCenterKey) CGPointValue];
    }
}

%new
- (void)gravitation_finishRestoring {
    for (UIView *view in self.gravityFallingViews) {
        objc_setAssociatedObject(view, kOriginalCenterKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, kOriginalTransformKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, kOriginalBoundsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    self.gravityFallingViews = nil;
    self.gravityReturnAnimator = nil;
    self.isGravitySimulating = NO;
    activeGravityList = nil;

    void (^restoreScrolling)(void) = self.gravitation_restoreScrolling;
    self.gravitation_restoreScrolling = nil;
    if (restoreScrolling) restoreScrolling();

    [self setNeedsLayout];
}

%new
- (void)gravitation_restoreImmediately {
    if (!self.isGravitySimulating) return;

    [self.gravityReturnAnimator stopAnimation:YES];
    [self gravitation_stopPhysics];
    [UIView performWithoutAnimation:^{
        [self gravitation_restoreGeometry];
    }];
    [self gravitation_finishRestoring];
}

%new
- (void)stopGravitySimulation {
    if (!self.isGravitySimulating || self.gravityReturnAnimator) return;

    [self gravitation_stopPhysics];
    __weak SBIconListView *weakList = self;
    UIViewPropertyAnimator *animator = [[UIViewPropertyAnimator alloc] initWithDuration:0.65
                                                                          dampingRatio:0.76
                                                                             animations:^{
        [weakList gravitation_restoreGeometry];
    }];
    [animator addCompletion:^(UIViewAnimatingPosition position) {
        [weakList gravitation_finishRestoring];
    }];
    self.gravityReturnAnimator = animator;
    [animator startAnimation];
}

// #pragma mark - Touch & Finger Gravity

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.gravityAnimator && isFingerGravityEnabled) {
        UITouch *touch = [touches anyObject];
        CGPoint p = [touch locationInView:self];
        if (!self.gravityFingerBehavior) {
            UIFieldBehavior *field = [UIFieldBehavior radialGravityFieldWithPosition:p];
            field.strength = 35.0;
            field.minimumRadius = 80.0;
            field.falloff = 1.0;
            field.region = [UIRegion infiniteRegion];
            for (UIView *v in self.gravityFallingViews) {
                [field addItem:v];
            }
            [self.gravityAnimator addBehavior:field];
            self.gravityFingerBehavior = field;
        } else {
            self.gravityFingerBehavior.position = p;
        }
        return;
    }
    %orig;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.gravityAnimator && isFingerGravityEnabled) {
        UITouch *touch = [touches anyObject];
        CGPoint p = [touch locationInView:self];
        if (self.gravityFingerBehavior) {
            self.gravityFingerBehavior.position = p;
            if (touch.force > 0) {
                self.gravityFingerBehavior.strength = 35.0 * (1.0 + touch.force);
            }
        }
        return;
    }
    %orig;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.gravityFingerBehavior) {
        [self.gravityAnimator removeBehavior:self.gravityFingerBehavior];
        self.gravityFingerBehavior = nil;
        return;
    }
    %orig;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.gravityFingerBehavior) {
        [self.gravityAnimator removeBehavior:self.gravityFingerBehavior];
        self.gravityFingerBehavior = nil;
        return;
    }
    %orig;
}

%end

// #pragma mark - Allow Tapping Icons to Open Apps

%hook SBIconView

- (void)_handleTap:(id)arg1 {
    [activeGravityList gravitation_restoreImmediately];
    %orig;
}

%end

%hook SBIconController

- (void)iconWasTapped:(id)arg1 {
    [activeGravityList gravitation_restoreImmediately];
    %orig;
}

%end

%hook SBHIconManager

- (BOOL)presentSpotlightFromSource:(NSUInteger)source animated:(BOOL)animated completionHandler:(id)completion {
    [activeGravityList gravitation_restoreImmediately];
    return %orig;
}

- (void)setMainDisplayLibraryViewVisible:(BOOL)visible {
    if (visible) [activeGravityList gravitation_restoreImmediately];
    %orig;
}

- (void)setEditing:(BOOL)editing {
    if (editing) [activeGravityList gravitation_restoreImmediately];
    %orig;
}

- (void)folderControllerWillBeginScrolling:(id)controller {
    [activeGravityList gravitation_restoreImmediately];
    %orig;
}

%end

static void preferencesDidChange(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                 const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        loadPreferences();
        [activeGravityList gravitation_restoreImmediately];
    });
}

static void lockStateDidChange(CFNotificationCenterRef center, void *observer, CFStringRef name,
                               const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [activeGravityList gravitation_restoreImmediately];
    });
}

// #pragma mark - Constructor

%ctor {
    loadPreferences();

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        preferencesDidChange,
        CFSTR("me.kritanta.gravitationprefs/Prefs"),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        lockStateDidChange,
        CFSTR("com.apple.springboard.lockstate"),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );

    dispatch_async(dispatch_get_main_queue(), ^{
        startHardwareShakeDetector();
    });

    NSLog(@"[Gravitation] Loaded");
}
