//
// Copyright 2017 Google Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "EarlGrey.h"
#import "GREYHostApplicationDistantObject+AnimationsTest.h"
#import "GREYHostApplicationDistantObject+RemoteTest.h"
#import "BaseIntegrationTest.h"

@interface OrientationChangeTest : BaseIntegrationTest
- (void)testFaceUpAndDownOrientationChangeWithiOS16 API_AVAILABLE(ios(16));
@end

@implementation OrientationChangeTest

- (void)setUp {
  [super setUp];
  [self openTestViewNamed:@"Rotated Views"];
}

- (void)tearDown {
  [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationPortrait error:nil];
  [self tapBackButton];
  [super tearDown];
}

- (void)testBasicOrientationChange {
  // Test rotating to landscape.
  [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationLandscapeLeft error:nil];
  UIDeviceOrientation orientation = [GREY_REMOTE_CLASS_IN_APP(UIDevice) currentDevice].orientation;
  XCTAssertEqual(orientation, UIDeviceOrientationLandscapeLeft,
                 @"Device orientation should now be left landscape");
  [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationLandscapeRight error:nil];
  orientation = [GREY_REMOTE_CLASS_IN_APP(UIDevice) currentDevice].orientation;
  XCTAssertEqual(orientation, UIDeviceOrientationLandscapeRight,
                 @"Interface orientation should now be right landscape");

  // Test rotating to portrait.
  [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationPortrait error:nil];
  orientation = [GREY_REMOTE_CLASS_IN_APP(UIDevice) currentDevice].orientation;
  XCTAssertEqual(orientation, UIDeviceOrientationPortrait,
                 @"Interface orientation should now be portrait");
}

- (void)testInteractingWithElementsAfterRotation {
  NSArray<NSString *> *buttonNames =
      @[ @"Top Left", @"Top Right", @"Bottom Right", @"Bottom Left", @"Center" ];
  NSArray<NSNumber *> *orientations = @[
    @(UIDeviceOrientationLandscapeLeft), @(UIDeviceOrientationLandscapeRight),
    @(UIDeviceOrientationPortrait)
  ];

  for (NSUInteger i = 0; i < [orientations count]; i++) {
    UIDeviceOrientation orientation = [orientations[i] integerValue];
    [EarlGrey rotateDeviceToOrientation:orientation error:nil];
    UIDeviceOrientation deviceOrientation =
        [[GREY_REMOTE_CLASS_IN_APP(UIDevice) currentDevice] orientation];
    GREYAssertEqual(deviceOrientation, orientation, @"Device orientation should match");
    // Tap clear, check if label was reset
    [[EarlGrey selectElementWithMatcher:GREYButtonTitle(@"Clear")] performAction:GREYTap()];
    [[EarlGrey selectElementWithMatcher:GREYText(@"Last tapped: None")]
        assertWithMatcher:GREYSufficientlyVisible()];
    // Each of the buttons, when tapped, execute an action that changes the |lastTapped| UILabel
    // to contain their locations. We tap each button then check if the label actually changed.
    for (NSString *buttonName in buttonNames) {
      [[EarlGrey selectElementWithMatcher:GREYButtonTitle(buttonName)] performAction:GREYTap()];
      NSString *tappedString = [NSString stringWithFormat:@"Last tapped: %@", buttonName];
      [[EarlGrey selectElementWithMatcher:GREYText(tappedString)]
          assertWithMatcher:GREYSufficientlyVisible()];
    }
  }
}

- (void)testFaceUpAndDownOrientationChangeWithiOS16 {
  NSArray<NSNumber *> *orientations = @[
    @(UIDeviceOrientationPortraitUpsideDown),
    @(UIDeviceOrientationFaceUp),
    @(UIDeviceOrientationFaceDown),
  ];

  for (NSUInteger i = 0; i < [orientations count]; i++) {
    NSError *error;
    UIDeviceOrientation orientation = [orientations[i] integerValue];
    [EarlGrey rotateDeviceToOrientation:orientation error:&error];
    if (error) {
      NSString *errorDescription = [error localizedDescription];
      if (i == 0) {
        XCTAssertTrue([errorDescription containsString:@"portraitUpsideDown"]);
      } else {
        XCTAssertTrue(
            [errorDescription containsString:@"orientation is not supported by the rotation API"]);
      }
    }
  }
}

- (void)testOrientationChangeWithInvalidOrientation {
  UIInterfaceOrientation orientation =
      [[GREYHostApplicationDistantObject sharedInstance] appOrientation];
  XCTAssertEqual(orientation, UIInterfaceOrientationPortrait,
                 @"Invalid orientation doesn't change the actual orientation of the app");
  NSError *error;
  BOOL orientationChange = [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationFaceDown
                                                         error:&error];
  XCTAssertNotNil(error);
  XCTAssertFalse(orientationChange);
  orientation = [[GREYHostApplicationDistantObject sharedInstance] appOrientation];
  XCTAssertEqual(orientation, UIInterfaceOrientationPortrait,
                 @"Invalid orientation doesn't change the actual orientation of the app");
}

/**
 * Ensures that the UIDeviceOrientationDidChangeNotification is seen in both the app and test
 * processes.
 */
- (void)testOrientationChangeNotificationIsObservedInBothProcesses {
  GREYHostApplicationDistantObject *distantObject =
      [GREYHostApplicationDistantObject sharedInstance];
  __block BOOL orientationChanged = NO;
  // Add Observers
  [distantObject addObserverForOrientationChanged];
  [[NSNotificationCenter defaultCenter] addObserverForName:UIDeviceOrientationDidChangeNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(NSNotification *_Nonnull note) {
                                                  orientationChanged = YES;
                                                }];
  // Confirm initial state of BOOLs.
  XCTAssertFalse([distantObject didOrientationChange],
                 @"App's orientation change BOOL should be set to NO when initialized.");
  XCTAssertFalse(orientationChanged,
                 @"Tests's orientation change BOOL should be set to NO when initialized.");
  // Perform rotation.
  [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationLandscapeLeft error:nil];
  // Confirm state of BOOLs after rotation.
  XCTAssertTrue([distantObject didOrientationChange],
                @"App's orientation change BOOL should be set to YES on a change.");
  XCTAssertTrue(orientationChanged,
                @"Test's orientation change BOOL should be set to YES on a change.");
}

/** Verifies all the canonical rotation API's. */
- (void)testOrientationChangeDueToRotation {
  [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationLandscapeLeft error:nil];
  [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationLandscapeRight error:nil];
  [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationPortrait error:nil];

  UIWindow *mainWindow = [GREY_REMOTE_CLASS_IN_APP(GREYUILibUtils) window];
  BOOL hasNotch = mainWindow.safeAreaInsets.bottom > 0;
  if (!hasNotch) {
    [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationPortraitUpsideDown error:nil];
  }
}

- (void)testRotateInterfaceToOrientationWithCompletionHandler {
  NSTimeInterval timeout = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration) + 5.0;

  XCTestExpectation *landscapeExpectation =
      [self expectationWithDescription:@"Rotated interface to landscape left"];
  [EarlGrey rotateInterfaceToOrientation:UIInterfaceOrientationLandscapeLeft
                       completionHandler:^(NSError *error) {
                         XCTAssertTrue([NSThread isMainThread]);
                         XCTAssertNil(error);
                         [landscapeExpectation fulfill];
                       }];
  [self waitForExpectationsWithTimeout:timeout handler:nil];

  UIInterfaceOrientation appOrientation =
      [[GREYHostApplicationDistantObject sharedInstance] appOrientation];
  GREYAssertEqual(appOrientation, UIInterfaceOrientationLandscapeLeft,
                  @"App orientation should now be landscape left.");

  XCTestExpectation *portraitExpectation =
      [self expectationWithDescription:@"Rotated interface back to portrait"];
  [EarlGrey rotateInterfaceToOrientation:UIInterfaceOrientationPortrait
                       completionHandler:^(NSError *error) {
                         XCTAssertTrue([NSThread isMainThread]);
                         XCTAssertNil(error);
                         [portraitExpectation fulfill];
                       }];
  [self waitForExpectationsWithTimeout:timeout handler:nil];

  appOrientation = [[GREYHostApplicationDistantObject sharedInstance] appOrientation];
  GREYAssertEqual(appOrientation, UIInterfaceOrientationPortrait,
                  @"App orientation should now be portrait.");
}

- (void)testRotateInterfaceToOrientationWithCompletionHandlerInvalidOrientation {
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Invalid interface rotation failed"];
  [EarlGrey
      rotateInterfaceToOrientation:UIInterfaceOrientationUnknown
                 completionHandler:^(NSError *error) {
                   XCTAssertTrue([NSThread isMainThread]);
                   XCTAssertNotNil(error);
                   XCTAssertFalse([error isProxy]);
                   XCTAssertTrue([error isKindOfClass:[GREYError class]]);
                   XCTAssertEqualObjects(error.domain, kGREYSyntheticEventInjectionErrorDomain);
                   XCTAssertEqual(error.code, kGREYOrientationChangeFailedErrorCode);
                   [expectation fulfill];
                 }];
  [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testRotateInterfaceToOrientationWithCompletionHandlerPostsNotifications {
  GREYHostApplicationDistantObject *distantObject =
      [GREYHostApplicationDistantObject sharedInstance];
  __block BOOL orientationChanged = NO;
  [distantObject addObserverForOrientationChanged];
  id observer = [[NSNotificationCenter defaultCenter]
      addObserverForName:UIDeviceOrientationDidChangeNotification
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification *_Nonnull note) {
                orientationChanged = YES;
              }];
  [self addTeardownBlock:^{
    [[NSNotificationCenter defaultCenter] removeObserver:observer];
  }];
  GREYAssertFalse([distantObject didOrientationChange],
                  @"App's orientation change BOOL should be NO initially.");
  GREYAssertFalse(orientationChanged, @"Test's orientation change BOOL should be NO initially.");

  NSTimeInterval timeout = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration) + 5.0;
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Rotated interface with notification forwarding"];
  [EarlGrey rotateInterfaceToOrientation:UIInterfaceOrientationLandscapeLeft
                       completionHandler:^(NSError *error) {
                         XCTAssertTrue([NSThread isMainThread]);
                         XCTAssertNil(error);
                         [expectation fulfill];
                       }];
  [self waitForExpectationsWithTimeout:timeout handler:nil];

  GREYAssertTrue([distantObject didOrientationChange],
                 @"App's orientation change BOOL should be YES after rotation.");
  GREYAssertTrue(orientationChanged,
                 @"Test's orientation change BOOL should be YES after rotation.");
}

- (void)testRotateInterfaceToOrientationWithCompletionHandlerTimeout {
  UIWindow *mainWindow =
      [[[GREY_REMOTE_CLASS_IN_APP(UIApplication) sharedApplication] windows] firstObject];
  UIView *animatingView = [[GREYHostApplicationDistantObject sharedInstance]
      viewWithAnimatingSublayerAddedToView:mainWindow
                                forKeyPath:@"rotateInterfaceTimeout"];
  [self addTeardownBlock:^{
    [animatingView removeFromSuperview];
  }];
  GREYExecuteBlockWithConfigurationOverride(kGREYConfigKeyInteractionTimeoutDuration, @(0.1), ^{
    XCTestExpectation *expectation =
        [self expectationWithDescription:@"Interface rotation timed out"];
    [EarlGrey
        rotateInterfaceToOrientation:UIInterfaceOrientationLandscapeLeft
                   completionHandler:^(NSError *error) {
                     XCTAssertTrue([NSThread isMainThread]);
                     XCTAssertNotNil(error);
                     XCTAssertFalse([error isProxy]);
                     XCTAssertTrue([error isKindOfClass:[GREYError class]]);
                     XCTAssertEqualObjects(error.domain, kGREYSyntheticEventInjectionErrorDomain);
                     XCTAssertEqual(error.code, kGREYOrientationChangeFailedErrorCode);
                     XCTAssertTrue([error.localizedDescription
                         containsString:@"Application did not idle before rotating."]);
                     [expectation fulfill];
                   }];
    [self waitForExpectationsWithTimeout:10.0 handler:nil];
  });
}

#if TARGET_OS_SIMULATOR && defined(__IPHONE_27_3) && \
    __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_27_3
/**
 * Hinge angle threshold (in radians) at or below which @c iPhone Duo uses its outer display.
 * Angles strictly greater than @c M_PI_2 (e.g., 135° and 180°) switch to the inner display.
 */
static const CGFloat kHingeUnfoldedThresholdAngle = M_PI_2;

/**
 * Returns the short side length (in points) of @c window's bounds.
 */
static CGFloat WindowShortSide(UIWindow *window) {
  CGSize size = window.bounds.size;
  return MIN(size.width, size.height);
}

/**
 * Waits for @c window's short side to satisfy @c predicate within @c timeout seconds.
 */
static BOOL WaitForWindowShortSide(UIWindow *window, NSString *name, NSTimeInterval timeout,
                                   BOOL (^predicate)(CGFloat shortSide)) {
  GREYCondition *condition = [GREYCondition conditionWithName:name
                                                        block:^BOOL {
                                                          return predicate(WindowShortSide(window));
                                                        }];
  return [condition waitWithTimeout:timeout];
}

/**
 * Waits for SpringBoard's hinge transition animation to settle.
 * @c XCUIHinge has no completion signal and @c GREYWaitForAppToIdle only tracks the app process;
 * without a brief settle wait, rotating immediately after crossing to the inner display can fail
 * with @c UISceneErrorDomain:101 or wedge SpringBoard.
 */
static void WaitForHingeTransitionSettle(void) {
  (void)[[GREYCondition conditionWithName:@"Wait for hinge transition settle"
                                    block:^BOOL {
                                      return NO;
                                    }] waitWithTimeout:2.0];
}

/**
 * Resets the last-tapped label via @c "Clear" and verifies tapping @c "Center" updates it.
 */
static void VerifyCenterButtonTap(void) {
  [[EarlGrey selectElementWithMatcher:GREYButtonTitle(@"Clear")] performAction:GREYTap()];
  [[EarlGrey selectElementWithMatcher:GREYText(@"Last tapped: None")]
      assertWithMatcher:GREYSufficientlyVisible()];
  [[EarlGrey selectElementWithMatcher:GREYButtonTitle(@"Center")] performAction:GREYTap()];
  [[EarlGrey selectElementWithMatcher:GREYText(@"Last tapped: Center")]
      assertWithMatcher:GREYSufficientlyVisible()];
}

/**
 * Verifies orientation changes when a foldable device's hinge is unfolded (where the inner display
 * may have a native orientation offset from @c XCUIDevice).
 */
- (void)testUnfoldedHingeOrientationChange {
  XCUIDevice *sharedDevice = [XCUIDevice sharedDevice];
  XCUIHinge *hinge = [sharedDevice respondsToSelector:@selector(hinge)] ? sharedDevice.hinge : nil;
  XCTSkipIf(!hinge, @"Device does not have a hinge.");

  UIWindow *mainWindow = [GREY_REMOTE_CLASS_IN_APP(GREYUILibUtils) window];
  CGFloat initialShortSide = WindowShortSide(mainWindow);
  CGFloat originalAngle = hinge.angle;
  BOOL wasClosed = originalAngle <= kHingeUnfoldedThresholdAngle;

  [self addTeardownBlock:^{
    hinge.angle = originalAngle;
    if (wasClosed) {
      XCTAssertTrue(WaitForWindowShortSide(mainWindow, @"Wait for hinge restore", 5.0,
                                           ^BOOL(CGFloat shortSide) {
                                             return fabs(shortSide - initialShortSide) < 1.0;
                                           }),
                    @"Display size should restore after closing hinge.");
      WaitForHingeTransitionSettle();
    }
  }];

  hinge.angle = M_PI;
  if (wasClosed) {
    GREYAssertTrue(WaitForWindowShortSide(mainWindow, @"Wait for hinge unfold", 5.0,
                                          ^BOOL(CGFloat shortSide) {
                                            return fabs(shortSide - initialShortSide) >= 1.0;
                                          }),
                   @"Display size should update after unfolding hinge.");
    WaitForHingeTransitionSettle();
  }

  NSArray<NSNumber *> *orientations = @[
    @(UIDeviceOrientationLandscapeLeft),
    @(UIDeviceOrientationLandscapeRight),
    @(UIDeviceOrientationPortrait),
  ];
  for (NSNumber *orientationNumber in orientations) {
    UIDeviceOrientation targetOrientation = [orientationNumber integerValue];
    NSError *error = nil;
    BOOL success = [EarlGrey rotateDeviceToOrientation:targetOrientation error:&error];
    GREYAssertTrue(success, @"Rotation to orientation %ld failed: %@", (long)targetOrientation,
                   error);
    GREYAssertNil(error, @"Expected nil error rotating to orientation %ld, got: %@",
                  (long)targetOrientation, error);
    UIDeviceOrientation appOrientation =
        [GREY_REMOTE_CLASS_IN_APP(UIDevice) currentDevice].orientation;
    GREYAssertEqual(appOrientation, targetOrientation,
                    @"App device orientation should match target while unfolded.");
    VerifyCenterButtonTap();
  }
}

/**
 * Verifies display mode transitions and rotation across intermediate hinge angles (45°, 90°, 135°,
 * and 180°).
 */
- (void)testHingeAngleTransitions {
  XCUIDevice *sharedDevice = [XCUIDevice sharedDevice];
  XCUIHinge *hinge = [sharedDevice respondsToSelector:@selector(hinge)] ? sharedDevice.hinge : nil;
  XCTSkipIf(!hinge, @"Device does not have a hinge.");

  UIWindow *mainWindow = [GREY_REMOTE_CLASS_IN_APP(GREYUILibUtils) window];
  CGFloat initialShortSide = WindowShortSide(mainWindow);
  CGFloat originalAngle = hinge.angle;

  [self addTeardownBlock:^{
    hinge.angle = originalAngle;
    XCTAssertTrue(WaitForWindowShortSide(mainWindow, @"Wait for hinge restore", 5.0,
                                         ^BOOL(CGFloat shortSide) {
                                           return fabs(shortSide - initialShortSide) < 1.0;
                                         }),
                  @"Display size should restore to initial state.");
    WaitForHingeTransitionSettle();
  }];

  if (originalAngle > kHingeUnfoldedThresholdAngle) {
    hinge.angle = 0.0;
    GREYAssertTrue(WaitForWindowShortSide(mainWindow, @"Wait for hinge close", 5.0,
                                          ^BOOL(CGFloat shortSide) {
                                            return shortSide < initialShortSide - 1.0;
                                          }),
                   @"Display size should shrink to outer display when closing hinge.");
  }
  CGFloat closedShortSide = WindowShortSide(mainWindow);

  struct {
    CGFloat angle;
    BOOL expectInnerDisplay;
    UIDeviceOrientation testOrientation;
  } steps[] = {
      {M_PI_4, NO, UIDeviceOrientationLandscapeLeft},
      {M_PI_2, NO, UIDeviceOrientationLandscapeRight},
      {3.0 * M_PI / 4.0, YES, UIDeviceOrientationLandscapeLeft},
      {M_PI, YES, UIDeviceOrientationLandscapeRight},
  };

  for (size_t i = 0; i < sizeof(steps) / sizeof(steps[0]); i++) {
    hinge.angle = steps[i].angle;
    BOOL expectedInner = steps[i].expectInnerDisplay;
    GREYAssertTrue(WaitForWindowShortSide(mainWindow, @"Wait for hinge angle display mode", 5.0,
                                          ^BOOL(CGFloat shortSide) {
                                            return expectedInner
                                                       ? (shortSide > closedShortSide + 1.0)
                                                       : (fabs(shortSide - closedShortSide) < 1.0);
                                          }),
                   @"Display mode did not match expected state at angle %.2f.", steps[i].angle);
    WaitForHingeTransitionSettle();

    NSError *error = nil;
    GREYAssertTrue([EarlGrey rotateDeviceToOrientation:steps[i].testOrientation error:&error],
                   @"Rotation failed at angle %.2f: %@", steps[i].angle, error);
    GREYAssertNil(error, @"Expected nil error rotating at angle %.2f, got: %@", steps[i].angle,
                  error);
    VerifyCenterButtonTap();
    error = nil;
    GREYAssertTrue([EarlGrey rotateDeviceToOrientation:UIDeviceOrientationPortrait error:&error],
                   @"Portrait restore failed at angle %.2f: %@", steps[i].angle, error);
    GREYAssertNil(error, @"Expected nil error restoring portrait at angle %.2f, got: %@",
                  steps[i].angle, error);
  }
}
#endif  // TARGET_OS_SIMULATOR && defined(__IPHONE_27_3) && __IPHONE_OS_VERSION_MAX_ALLOWED >=
        // __IPHONE_27_3

@end
