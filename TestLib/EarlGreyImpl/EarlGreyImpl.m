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

#import "EarlGreyImpl.h"

#import "GREYSyntheticEvents.h"
#import "GREYKeyboard.h"
#import "GREYMatchers.h"
#import "GREYFatalAsserts.h"
#import "GREYConfigKey.h"
#import "GREYTestApplicationDistantObject+Private.h"
#import "GREYError+Private.h"
#import "GREYError.h"
#import "GREYAppleInternals.h"
#import "GREYSystemAlertHandler.h"


#import "EarlGreyImpl+Private.h"
#import "GREYElementInteractionErrorHandler.h"
#import "GREYElementInteractionProxy.h"
#import "GREYOrientationCompensation.h"
#import "GREYRemoteExecutor.h"
#import "GREYDefaultFailureHandler.h"
#import "XCTestCase+GREYTest.h"
#import "XCTestCase+GREYTestPrivate.h"
#import "GREYUIWindowProvider.h"
#import "GREYUILibUtils.h"

NSString *const kGREYUnknownFileName = @"UNKNOWN FILE";

#if TARGET_OS_IOS

static GREYError *ErrorFromException(NSException *exception) {
  NSString *reason = exception.reason
                         ? [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason]
                         : (exception.name ?: @"Unknown exception");
  return GREYErrorMake(kGREYGenericErrorDomain, kGREYGenericErrorCode, reason);
}

static GREYError *GREYErrorFromError(NSError *error) {
  if ([error isKindOfClass:[GREYError class]]) {
    return (GREYError *)error;
  }
  return GREYErrorMake(error.domain ?: kGREYGenericErrorDomain, error.code,
                       error.localizedDescription ?: @"Unknown wait error.");
}

/** Bounded timeouts for Safari automation stages to prevent cumulative stalls before fallback. */
static const CFTimeInterval kSafariLaunchTimeout = 3.0;
static const CFTimeInterval kSafariAddressBarTimeout = 2.0;
static const CFTimeInterval kSafariFocusTimeout = 1.5;
static const CFTimeInterval kSafariOpenDialogTimeout = 4.0;

/** Returns the activity sheet element. */
static XCUIElement *GetActivitySheetElement(XCUIApplication *application) {
  // Before iOS 26, the secondary activity sheet for customizing sharing options is under the same
  // "ActivityListView", which only contains the primary activity sheet on iOS 26. Instead, the
  // container view, which covers both sheets, should be used.
  return iOS26_OR_ABOVE() ? application.otherElements[@"ShareSheet.RemoteContainerView"]
                          : application.otherElements[@"ActivityListView"];
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
#pragma clang diagnostic ignored "-Wunavailable-declarations"
API_AVAILABLE(ios(13.0))
@interface GREYOpenURLContext : UIOpenURLContext

@property(nonatomic, copy) NSURL *URL;

- (instancetype)initWithURL:(NSURL *)URL;

@end

@implementation GREYOpenURLContext

@synthesize URL = _URL;

- (instancetype)initWithURL:(NSURL *)URL {
  SEL initSEL = @selector(init);
  IMP initIMP = [NSObject instanceMethodForSelector:initSEL];
  self = ((id (*)(id, SEL))initIMP)(self, initSEL);
  if (self) {
    _URL = [URL copy];
  }
  return self;
}

- (UISceneOpenURLOptions *)options {
  return nil;
}

- (BOOL)isEqual:(id)object {
  if (self == object) {
    return YES;
  }
  if (![object isKindOfClass:[UIOpenURLContext class]]) {
    return NO;
  }
  UIOpenURLContext *other = (UIOpenURLContext *)object;
  return [self.URL isEqual:other.URL];
}

- (NSUInteger)hash {
  return self.URL.hash;
}

@end
#pragma clang diagnostic pop

#endif  // TARGET_OS_IOS

/**
 * Sets EarlGrey provided default failure handler if there's no failure handler set for the current
 * thread.
 */
static inline void SetDefaultFailureHandler(void) {
  NSDictionary<NSString *, id> *TLSDict = [[NSThread mainThread] threadDictionary];
  [TLSDict setValue:[[GREYDefaultFailureHandler alloc] init] forKey:GREYFailureHandlerKey];
}

/** Returns the current failure handler. If it's @c nil, sets the default one and returns it. */
static inline id<GREYFailureHandler> GREYGetCurrentFailureHandler(void) {
  NSDictionary<NSString *, id> *TLSDict = [[NSThread mainThread] threadDictionary];
  id<GREYFailureHandler> handler = [TLSDict valueForKey:GREYFailureHandlerKey];
  if (!handler) {
    SetDefaultFailureHandler();
    handler = [TLSDict valueForKey:GREYFailureHandlerKey];
  }
  return handler;
}

@interface GREYMatchers (GREYTest)
+ (id<GREYMatcher>)activitySheetPresentMatcher;
@end

#if TARGET_OS_IOS
@interface NSObject (GREYWindowSceneDelegateOrientation)
- (UIInterfaceOrientationMask)supportedInterfaceOrientationsForWindowScene:
    (UIWindowScene *)windowScene;
@end
#endif  // TARGET_OS_IOS

/**
 * The root window matcher that can be set when writing tests on a multi-scene application.
 */
static id<GREYMatcher> gRootWindowMatcher;

@implementation EarlGreyImpl

/**
 * Executes the specified @block in a remote executor background queue.
 *
 * @param block The block to run in aremote executor background queue.
 */
static BOOL ExecuteSyncBlockInBackgroundQueue(BOOL (^block)(void)) {
  __block BOOL success;
  GREYExecuteSyncBlockInBackgroundQueue(^{
    success = block();
  });
  return success;
}

+ (void)load {
  // This needs to be done in load as there may be calls to GREYAssert APIs that access the failure
  // handler directy. If it's not set, they won't be able to raise an error.
  GREYGetCurrentFailureHandler();
}

+ (instancetype)invokedFromFile:(NSString *)fileName lineNumber:(NSUInteger)lineNumber {
  static EarlGreyImpl *instance = nil;
  static dispatch_once_t token = 0;
  dispatch_once(&token, ^{
    instance = [[EarlGreyImpl alloc] initOnce];
  });

  id<GREYFailureHandler> failureHandler = GREYGetCurrentFailureHandler();
  SEL invocationFileAndLineSEL = @selector(setInvocationFile:andInvocationLine:);
  if ([failureHandler respondsToSelector:invocationFileAndLineSEL]) {
    [failureHandler setInvocationFile:fileName andInvocationLine:lineNumber];
  }
  
  
  return instance;
}

- (instancetype)initOnce {
  self = [super init];
  return self;
}

- (id<GREYInteraction>)selectElementWithMatcher:(id<GREYMatcher>)elementMatcher {
  if (!gRootWindowMatcher) {
    return [[GREYElementInteractionProxy alloc] initWithElementMatcher:elementMatcher];
  } else {
    return [[[GREYElementInteractionProxy alloc] initWithElementMatcher:elementMatcher]
        inRoot:gRootWindowMatcher];
  }
}

static GREYError *CreateKeyboardDismissalError(GREYError *dismissalError) {
  NSString *errorDescription =
      [NSString stringWithFormat:@"Failed to dismiss keyboard: %@",
                                 dismissalError.userInfo[kErrorFailureReasonKey]];
  return GREYErrorMake(kGREYKeyboardDismissalErrorDomain, GREYKeyboardDismissalFailedErrorCode,
                       errorDescription);
}

- (BOOL)dismissKeyboardWithError:(NSError **)error {
  __block GREYError *dismissalError = nil;
  BOOL success = ExecuteSyncBlockInBackgroundQueue(^{
    return [GREYKeyboard dismissKeyboardWithoutReturnKeyWithError:&dismissalError];
  });
  if (!success) {
    dismissalError = CreateKeyboardDismissalError(dismissalError);
    if (error) {
      *error = dismissalError;
    } else {
      GREYHandleInteractionError(dismissalError, nil);
    }
  }
  return success;
}

- (void)dismissKeyboardWithCompletionHandler:(void (^)(NSError *error))completionHandler {
  __block BOOL success = NO;
  __block GREYError *localError = nil;
  GREYExecuteAsyncBlockInBackgroundQueue(
      ^{
        GREYError *dismissalError = nil;
        success = [GREYKeyboard dismissKeyboardWithoutReturnKeyWithError:&dismissalError];
        if (!success) {
          localError = CreateKeyboardDismissalError(dismissalError);
        }
      },
      ^{
        if (completionHandler) {
          completionHandler(success ? nil : localError);
        }
      });
}

#if TARGET_OS_IOS

/**
 * Routes the target URL in-app via UISceneDelegate, UIApplicationDelegate, or system openURL.
 *
 * Direct delegate invocation is preferred over system openURL because on iOS 17+, certain
 * registered schemes (e.g. otpauth-migration) are natively intercepted by system sheets
 * (such as Apple Passwords) when routed via SpringBoard, preventing the target application
 * from receiving the payload.
 *
 * @param targetURL The URL to open in the application.
 * @param timeoutInSeconds Maximum time to wait if falling back to asynchronous system openURL.
 * @return YES if the URL was handled by the application, NO otherwise.
 */
static BOOL RouteURLInApp(NSURL *targetURL, double timeoutInSeconds) {
  UIApplication *app = [GREY_REMOTE_CLASS_IN_APP(UIApplication) sharedApplication];
  id<UIApplicationDelegate> delegate = app.delegate;

  NSString *scheme = [targetURL.scheme lowercaseString];
  BOOL isWebURL = [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];

  // Step A: Active UISceneDelegate routing (iOS 13+).
  // Apps adopting UIScene lifecycle route URLs through UISceneDelegate instead of
  // UIApplicationDelegate. UIKit suppresses application:openURL:options: when scene delegates
  // are active.
  if (@available(iOS 13.0, *)) {
    if ([app respondsToSelector:@selector(connectedScenes)]) {
      for (UIScene *scene in app.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive ||
            scene.activationState == UISceneActivationStateForegroundInactive) {
          id<UISceneDelegate> sceneDelegate = (id<UISceneDelegate>)scene.delegate;
          if (isWebURL) {
            if ([sceneDelegate respondsToSelector:@selector(scene:continueUserActivity:)]) {
              NSUserActivity *activity = [[GREY_REMOTE_CLASS_IN_APP(NSUserActivity) alloc]
                  initWithActivityType:NSUserActivityTypeBrowsingWeb];
              activity.webpageURL = targetURL;
              [sceneDelegate scene:scene continueUserActivity:activity];
              return YES;
            }
          } else {
            if ([sceneDelegate respondsToSelector:@selector(scene:openURLContexts:)]) {
              GREYOpenURLContext *context = [[GREYOpenURLContext alloc] initWithURL:targetURL];
              [sceneDelegate scene:scene openURLContexts:[NSSet setWithObject:context]];
              return YES;
            }
          }
        }
      }
    }
  }

  // Steps B and C intentionally target the legacy UIApplicationDelegate URL handlers for apps
  // that have not adopted the UIScene lifecycle. These handlers are deprecated as of iOS 26 in
  // favor of UISceneDelegate (handled in Step A above).
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  // Step B: Universal links (http/https) route via NSUserActivityTypeBrowsingWeb on app delegate.
  if (isWebURL) {
    NSUserActivity *activity = [[GREY_REMOTE_CLASS_IN_APP(NSUserActivity) alloc]
        initWithActivityType:NSUserActivityTypeBrowsingWeb];
    activity.webpageURL = targetURL;
    if ([delegate
            respondsToSelector:@selector(application:continueUserActivity:restorationHandler:)]) {
      return [delegate application:app
              continueUserActivity:activity
                restorationHandler:^(NSArray<id<UIUserActivityRestoring>> *restorableObjects){
                }];
    }
  }

  // Step C: Custom schemes route directly to UIApplicationDelegate methods.
  // Direct delegate calls bypass iOS 17+ system interception (e.g. Apple Passwords intercepting
  // otpauth-migration URLs) which would otherwise steal foreground from the app under test.
  if ([delegate respondsToSelector:@selector(application:openURL:options:)]) {
    return [delegate application:app openURL:targetURL options:@{}];
  }
#pragma clang diagnostic pop

  // Step D: Fallback to system openURL if neither scene nor app delegates handle custom URLs.
  // Synchronized using GREYCondition on the caller thread to prevent blocking eDO's appProxyQueue.
  NSObject *lock = [[NSObject alloc] init];
  __block BOOL handled = NO;
  __block BOOL completed = NO;
  [app openURL:targetURL
      options:@{}
      completionHandler:^(BOOL success) {
        @synchronized(lock) {
          handled = success;
          completed = YES;
        }
      }];

  GREYCondition *openURLCondition = [GREYCondition conditionWithName:@"Wait for openURL completion"
                                                               block:^BOOL {
                                                                 @synchronized(lock) {
                                                                   return completed;
                                                                 }
                                                               }];
  BOOL conditionSuccess = [openURLCondition waitWithTimeout:timeoutInSeconds pollInterval:0.1];
  return conditionSuccess && handled;
}

/** Validates @c URL and brings @c application to the foreground before in-app routing. */
static NSURL *PrepareInAppDispatch(NSString *URL, XCUIApplication *application,
                                   double *timeoutInSeconds, NSError **error) {
  // Validate the deep link URL. Guard against Objective-C callers passing nil despite nonnull,
  // since +[NSURL URLWithString:nil] throws NSInvalidArgumentException.
  NSURL *targetURL = URL ? [NSURL URLWithString:URL] : nil;
  if (!targetURL) {
    if (error) {
      *error = GREYErrorMake(kGREYDeeplinkErrorDomain, GREYDeeplinkActionFailedError,
                             @"Deeplink open action failed since URL is invalid.");
    }
    return nil;
  }

  double timeout = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration);

  // Ensure target application is in foreground before dispatching URL payload.
  [application activate];
  BOOL running = [application waitForState:XCUIApplicationStateRunningForeground timeout:timeout];
  if (!running) {
    if (error) {
      *error = GREYErrorMake(kGREYDeeplinkErrorDomain, GREYDeeplinkActionFailedError,
                             @"Deeplink open action failed because target application failed to "
                             @"enter foreground.");
    }
    return nil;
  }

  *timeoutInSeconds = timeout;
  return targetURL;
}

static BOOL DispatchInApp(NSString *URL, XCUIApplication *application, NSError **error) {
  double timeoutInSeconds = 0.0;
  NSURL *targetURL = PrepareInAppDispatch(URL, application, &timeoutInSeconds, error);
  if (!targetURL) {
    return NO;
  }

  // Deliver URL payload in-app on a remote executor background queue to prevent eDO deadlocks.
  __block BOOL handled = NO;
  GREYExecuteSyncBlockInBackgroundQueue(^{
    handled = RouteURLInApp(targetURL, timeoutInSeconds);
  });

  if (!handled) {
    if (error) {
      *error = GREYErrorMake(kGREYDeeplinkErrorDomain, GREYDeeplinkActionFailedError,
                             @"Deeplink open action failed in application URL routing.");
    }
    return NO;
  }

  // Synchronize with the app's main run loop to ensure any view transitions or modals settle.
  GREYWaitForAppToIdle(@"Wait for application to idle after in-app deep link dispatch.");
  return YES;
}

static void DispatchInAppAsync(NSString *URL, XCUIApplication *application,
                               void (^completionHandler)(NSError *error)) {
  double timeoutInSeconds = 0.0;
  NSError *prepareError = nil;
  NSURL *targetURL = nil;
  @try {
    targetURL = PrepareInAppDispatch(URL, application, &timeoutInSeconds, &prepareError);
  } @catch (NSException *exception) {
    prepareError = ErrorFromException(exception);
  }
  if (!targetURL) {
    dispatch_async(dispatch_get_main_queue(), ^{
      completionHandler(prepareError);
    });
    return;
  }

  __block BOOL handled = NO;
  __block GREYError *routeExceptionError = nil;
  GREYExecuteAsyncBlockInBackgroundQueue(
      ^{
        @try {
          handled = RouteURLInApp(targetURL, timeoutInSeconds);
        } @catch (NSException *exception) {
          routeExceptionError = ErrorFromException(exception);
        }
      },
      ^{
        if (routeExceptionError) {
          completionHandler(routeExceptionError);
          return;
        }
        if (!handled) {
          completionHandler(
              GREYErrorMake(kGREYDeeplinkErrorDomain, GREYDeeplinkActionFailedError,
                            @"Deeplink open action failed in application URL routing."));
          return;
        }
        GREYWaitForAppToIdleWithCompletionHandler(completionHandler);
      });
}
#endif  // TARGET_OS_IOS

#if defined(__IPHONE_11_0)
#if TARGET_OS_IOS
static BOOL OpenDeepLinkViaSafari(NSString *URL, XCUIApplication *application) {
  // Guard against Objective-C callers passing nil despite nonnull before launching Safari.
  if (!URL) {
    return NO;
  }
  // Attempt Safari UI automation first with bounded stage timeouts; caller falls back to in-app
  // eDO dispatch if Safari fails to launch, address bar cannot be focused, or dialog is delayed.
  XCUIApplication *safariApp =
      [[XCUIApplication alloc] initWithBundleIdentifier:@"com.apple.mobilesafari"];
  [safariApp activate];
  BOOL safariRunning = [safariApp waitForState:XCUIApplicationStateRunningForeground
                                       timeout:kSafariLaunchTimeout];
  if (!safariRunning) {
    [safariApp terminate];
    return NO;
  }

  // Safari's address bar representation in the accessibility hierarchy varies across iOS
  // versions, tab bar layout modes, and interaction states:
  // - iOS 16+: With the redesigned unified tab bar (SFTabBar), the collapsed address bar renders
  //   as "TabBarItemTitle" (either as a Button or an unfocused TextField).
  // - iOS 15 / 15.2: The address bar exposes the placeholder label "Search or enter website name"
  //   as a Button when unfocused, transitioning to a TextField upon focus.
  // - iOS 14 and earlier: The address bar accessibility identifier is "URL" (a Button when not
  //   editing, or a TextField when first responder).
  // Depending on whether a start page is active, whether tabs are shown, or whether single-tab
  // mode is enabled, Safari may expose either a Button or TextField for these identifiers.
  // We poll all candidate identifiers and element types in parallel to avoid cumulative timeouts.
  XCUIElement *addressElement = nil;
  CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + kSafariAddressBarTimeout;
  while (CFAbsoluteTimeGetCurrent() < deadline) {
    if (safariApp.textFields[@"Search or enter website name"].exists) {
      addressElement = safariApp.textFields[@"Search or enter website name"];
      break;
    }
    if (safariApp.buttons[@"Search or enter website name"].exists) {
      addressElement = safariApp.buttons[@"Search or enter website name"];
      break;
    }
    if (safariApp.textFields[@"TabBarItemTitle"].exists) {
      addressElement = safariApp.textFields[@"TabBarItemTitle"];
      break;
    }
    if (safariApp.buttons[@"TabBarItemTitle"].exists) {
      addressElement = safariApp.buttons[@"TabBarItemTitle"];
      break;
    }
    if (safariApp.buttons[@"URL"].exists && safariApp.hittable) {
      addressElement = safariApp.buttons[@"URL"];
      break;
    }
    if (safariApp.textFields[@"URL"].exists) {
      addressElement = safariApp.textFields[@"URL"];
      break;
    }
    [NSThread sleepForTimeInterval:0.1];
  }

  if (!addressElement) {
    [safariApp terminate];
    return NO;
  }

  [addressElement tap];

  // Ensure the input field appears and gains keyboard focus before typing to prevent
  // unhandled event synthesis failure in XCTest. Dismiss any swipe tutorial popup if present.
  XCUIElement *inputField = nil;
  BOOL hasFocus = NO;
  CFAbsoluteTime focusDeadline = CFAbsoluteTimeGetCurrent() + kSafariFocusTimeout;
  while (CFAbsoluteTimeGetCurrent() < focusDeadline) {
    if (@available(iOS 15.0, *)) {
      XCUIElement *swipeTutorialButton =
          safariApp.otherElements[@"UIContinuousPathIntroductionView"].buttons[@"Continue"];
      if (swipeTutorialButton.exists) {
        [swipeTutorialButton tap];
      }
    }

    // Once tapped, Safari transitions the address bar into an active text field. The resulting
    // first-responder element depends on the iOS version and layout mode:
    // - Most iOS versions (including iOS 16/17): The active editing field becomes
    // textFields[@"URL"].
    // - iOS 15 / single-tab layouts: The field may retain textFields[@"Search or enter website
    // name"].
    // - Modern tab bar layouts before transition completes: The field may remain
    //   textFields[@"TabBarItemTitle"].
    // We check all candidate text field identifiers to locate the active editing element.
    inputField = nil;
    if (safariApp.textFields[@"URL"].exists) {
      inputField = safariApp.textFields[@"URL"];
    } else if (safariApp.textFields[@"Search or enter website name"].exists) {
      inputField = safariApp.textFields[@"Search or enter website name"];
    } else if (safariApp.textFields[@"TabBarItemTitle"].exists) {
      inputField = safariApp.textFields[@"TabBarItemTitle"];
    }

    BOOL focused = NO;
    @try {
      focused = [[inputField valueForKey:@"hasKeyboardFocus"] boolValue];
    } @catch (NSException *exception) {
      // Ignore if private property is not accessible.
    }

    if (inputField && focused) {
      hasFocus = YES;
      break;
    }
    [NSThread sleepForTimeInterval:0.1];
  }

  if (!hasFocus) {
    [safariApp terminate];
    return NO;
  }

  [inputField typeText:URL];
  [safariApp.buttons[@"Go"] tap];

  XCUIElement *openButton = safariApp.buttons[@"Open"];
  if ([openButton waitForExistenceWithTimeout:kSafariOpenDialogTimeout]) {
    [openButton tap];
    if ([application waitForState:XCUIApplicationStateRunningForeground
                          timeout:kSafariOpenDialogTimeout]) {
      return YES;
    }
  }

  // If Safari Open prompt didn't appear within timeout or target application failed to enter
  // foreground, terminate Safari and return NO so the caller falls back to in-app dispatch.
  [safariApp terminate];
  return NO;
}
#endif  // TARGET_OS_IOS

- (BOOL)openDeepLinkURL:(NSString *)URL
        withApplication:(XCUIApplication *)application
                  error:(NSError **)error {
#if TARGET_OS_IOS
  if (OpenDeepLinkViaSafari(URL, application)) {
    GREYWaitForAppToIdle(@"Wait for application to idle after Safari deep link transition.");
    return YES;
  }
  return DispatchInApp(URL, application, error);
#endif  // TARGET_OS_IOS
  return NO;
}

- (void)openDeepLinkURL:(NSString *)URL
        withApplication:(XCUIApplication *)application
      completionHandler:(void (^)(NSError *error))completionHandler {
#if TARGET_OS_IOS
  GREYFatalAssertMainThread();
  BOOL openedViaSafari = NO;
  NSException *safariException = nil;
  @try {
    openedViaSafari = OpenDeepLinkViaSafari(URL, application);
  } @catch (NSException *exception) {
    safariException = exception;
  }
  if (safariException) {
    GREYError *error = ErrorFromException(safariException);
    dispatch_async(dispatch_get_main_queue(), ^{
      completionHandler(error);
    });
    return;
  }
  if (openedViaSafari) {
    GREYWaitForAppToIdleWithCompletionHandler(completionHandler);
    return;
  }
  DispatchInAppAsync(URL, application, completionHandler);
#else
  GREYError *unsupportedError =
      GREYErrorMake(kGREYDeeplinkErrorDomain, GREYDeeplinkActionFailedError,
                    @"Deeplink open action is only supported on iOS.");
  dispatch_async(dispatch_get_main_queue(), ^{
    completionHandler(unsupportedError);
  });
#endif  // TARGET_OS_IOS
}
#endif  // defined(__IPHONE_11_0)

- (BOOL)shakeDeviceWithError:(NSError **)error {
  __block GREYError *shakeDeviceError = nil;
  BOOL success = ExecuteSyncBlockInBackgroundQueue(^{
    double timeoutInSeconds = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration);
    void (^shakeBlock)(void) = ^{
      [GREY_REMOTE_CLASS_IN_APP(GREYSyntheticEvents) shakeDevice];
    };
    return [[GREYUIThreadExecutor sharedInstance] executeSyncWithTimeout:timeoutInSeconds
                                                                   block:shakeBlock
                                                                   error:&shakeDeviceError];
  });
  if (!success && error) {
    *error = shakeDeviceError;
  }
  return success;
}

- (void)shakeDeviceWithCompletionHandler:(void (^)(NSError *error))completionHandler {
  __block BOOL success = NO;
  __block GREYError *localError = nil;
  GREYExecuteAsyncBlockInBackgroundQueue(
      ^{
        double timeoutInSeconds = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration);
        GREYError *shakeDeviceError = nil;
        void (^shakeBlock)(void) = ^{
          [GREY_REMOTE_CLASS_IN_APP(GREYSyntheticEvents) shakeDevice];
        };
        success = [[GREYUIThreadExecutor sharedInstance] executeSyncWithTimeout:timeoutInSeconds
                                                                          block:shakeBlock
                                                                          error:&shakeDeviceError];
        if (!success && shakeDeviceError) {
          localError = [[GREYError alloc] initWithError:shakeDeviceError];
        }
      },
      ^{
        if (completionHandler) {
          completionHandler(success ? nil : localError);
        }
      });
}

- (void)handleException:(GREYFrameworkException *)exception details:(NSString *)details {
  id<GREYFailureHandler> failureHandler = GREYGetCurrentFailureHandler();
  [failureHandler handleException:exception details:details];
}

- (nullable NSException *)handleExceptionWithoutRaising:(GREYFrameworkException *)exception
                                                details:(nullable NSString *)details
                                                   file:(nullable NSString *)file
                                                   line:(NSUInteger)line {
  id<GREYFailureHandler> failureHandler = GREYGetCurrentFailureHandler();
  XCTestCase *currentTestCase = [XCTestCase grey_currentTestCase];
  NSUInteger issueCountBefore = [XCTestCase grey_recordedIssueCount];
  BOOL originalContinueAfterFailure = currentTestCase ? currentTestCase.continueAfterFailure : YES;
  __block NSException *unhandledException = nil;
  [XCTestCase grey_performWithoutRecordIssueInterruption:^{
    @try {
      [failureHandler handleException:exception details:details];
    } @catch (NSException *caughtException) {
      if (!currentTestCase) {
        unhandledException = caughtException;
        return;
      }
      if ([XCTestCase grey_recordedIssueCount] == issueCountBefore) {
        currentTestCase.continueAfterFailure = YES;
        NSString *compactDescription = exception.reason.length ? exception.reason : exception.name;
        if (!compactDescription.length) {
          compactDescription = caughtException.reason.length
                                   ? caughtException.reason
                                   : (caughtException.name.length ? caughtException.name
                                                                  : @"EarlGrey assertion failed.");
        }
        NSMutableArray<NSString *> *detailParts = [NSMutableArray array];
        if (details.length) {
          [detailParts addObject:details];
        }
        if (caughtException.reason.length &&
            ![caughtException.reason isEqualToString:compactDescription]) {
          [detailParts addObject:caughtException.reason];
        } else if (!caughtException.reason.length && caughtException.name.length &&
                   ![caughtException.name isEqualToString:compactDescription]) {
          [detailParts addObject:caughtException.name];
        }
        NSString *detailedDescription =
            detailParts.count ? [detailParts componentsJoinedByString:@"\n"] : nil;
        XCTSourceCodeContext *context = nil;
        if (file.length && line <= (NSUInteger)NSIntegerMax) {
          XCTSourceCodeLocation *location =
              [[XCTSourceCodeLocation alloc] initWithFilePath:file lineNumber:(NSInteger)line];
          context = [[XCTSourceCodeContext alloc] initWithLocation:location];
        } else {
          context = [[XCTSourceCodeContext alloc] init];
        }
        XCTIssue *issue = [[XCTIssue alloc] initWithType:XCTIssueTypeAssertionFailure
                                      compactDescription:compactDescription
                                     detailedDescription:detailedDescription
                                       sourceCodeContext:context
                                         associatedError:nil
                                             attachments:@[]];
        [currentTestCase recordIssue:issue];
      }
    } @finally {
      if (currentTestCase) {
        currentTestCase.continueAfterFailure = originalContinueAfterFailure;
      }
    }
  }];
  return unhandledException;
}

- (BOOL)isKeyboardShownWithError:(NSError **)error {
  __block GREYError *keyboardShownError = nil;
  BOOL keyboardShown = ExecuteSyncBlockInBackgroundQueue(^{
    return [GREYKeyboard keyboardShownWithError:&keyboardShownError];
  });
  // Handle keyboardShownError if any, if the app failed to idle.
  if (keyboardShownError) {
    if (error) {
      *error = keyboardShownError;
    } else {
      GREYHandleInteractionError(keyboardShownError, nil);
    }
  }
  return keyboardShown;
}

- (void)isKeyboardShownWithCompletionHandler:(void (^)(BOOL isShown,
                                                       NSError *error))completionHandler {
  __block BOOL keyboardShown = NO;
  __block GREYError *localError = nil;
  GREYExecuteAsyncBlockInBackgroundQueue(
      ^{
        GREYError *keyboardShownError = nil;
        keyboardShown = [GREYKeyboard keyboardShownWithError:&keyboardShownError];
        if (keyboardShownError) {
          localError = [[GREYError alloc] initWithError:keyboardShownError];
        }
      },
      ^{
        if (completionHandler) {
          completionHandler(keyboardShown, localError);
        }
      });
}

- (void)setHostApplicationCrashHandler:(nullable GREYHostApplicationCrashHandler)handler {
  [XCTestCase grey_setHostApplicationCrashHandler:handler];
}

- (void)setRemoteExecutionDispatchPolicy:(GREYRemoteExecutionDispatchPolicy)dispatchPolicy {
  GREYError *setPolicyError;
  GREYTestApplicationDistantObject *distantObject = GREYTestApplicationDistantObject.sharedInstance;
  if (![distantObject setDispatchPolicy:dispatchPolicy error:&setPolicyError]) {
    GREYHandleInteractionError(setPolicyError, nil);
  }
}

- (void)setRootMatcherForSubsequentInteractions:(nullable id<GREYMatcher>)rootWindowMatcher {
  gRootWindowMatcher = rootWindowMatcher;
}

#pragma mark - Rotation

#if TARGET_OS_IOS

// Tracks the most recent compensated XCUIDevice orientation so repeat rotations to an already
// matching scene avoid rotating XCUIDevice away and triggering another 2s denial grace period.
static GREYOrientationCompensationCache gCompensationCache = {UIInterfaceOrientationUnknown,
                                                              UIDeviceOrientationUnknown};

#if (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 160000)
static const CFTimeInterval kUnsupportedOrientationWaitTimeout = 1.0;
static const CFTimeInterval kGeometryDeniedGracePeriod = 2.0;
static const CFTimeInterval kCompensatedOrientationWaitTimeout = 5.0;

/**
 * Returns @c YES if @c scene and its active orientation-governing view controller support
 * rotating to @c interfaceOrientation.
 */
static BOOL IsInterfaceOrientationSupportedByScene(UIWindowScene *scene,
                                                   UIInterfaceOrientation interfaceOrientation,
                                                   UIDevice *currentDevice)
    API_AVAILABLE(ios(16.0)) {
  if (!scene) {
    return NO;
  }
  UIInterfaceOrientationMask targetMask =
      [GREYConstants interfaceOrientationMaskForInterfaceOrientation:interfaceOrientation];
  if (targetMask == 0) {
    return NO;
  }

  UIWindow *keyWindow =
      [GREY_REMOTE_CLASS_IN_APP(GREYUIWindowProvider) keyWindowForSharedApplication];
  if (!keyWindow || (keyWindow.windowScene && keyWindow.windowScene != scene)) {
    keyWindow = scene.keyWindow ?: scene.windows.firstObject;
  }
  // Only full screen presentations take over the orientation decision, and on iPad with
  // multitasking enabled (!UIRequiresFullScreen), UIKit ignores the view controller's
  // supportedInterfaceOrientations when rotating the scene.
  BOOL requiresFullScreen = currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad ||
                            [[[GREY_REMOTE_CLASS_IN_APP(NSBundle) mainBundle]
                                objectForInfoDictionaryKey:@"UIRequiresFullScreen"] boolValue];

  UIInterfaceOrientationMask supportedOrientations = 0;
  BOOL hasSceneSupportedOrientations = NO;
  if (requiresFullScreen) {
    if (@available(iOS 27.0, *)) {
      id sceneDelegate = scene.delegate;
      if ([sceneDelegate
              respondsToSelector:@selector(supportedInterfaceOrientationsForWindowScene:)]) {
        supportedOrientations = [sceneDelegate supportedInterfaceOrientationsForWindowScene:scene];
        hasSceneSupportedOrientations = YES;
      }
    }
  }
  if (!hasSceneSupportedOrientations) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    UIApplication *sharedApp = [GREY_REMOTE_CLASS_IN_APP(UIApplication) sharedApplication];
    supportedOrientations = [sharedApp supportedInterfaceOrientationsForWindow:keyWindow];
#pragma clang diagnostic pop
  }

  if (requiresFullScreen) {
    UIViewController *orientationViewController = keyWindow.rootViewController;
    if (!orientationViewController) {
      for (UIWindow *window in scene.windows) {
        if (window.rootViewController) {
          orientationViewController = window.rootViewController;
          break;
        }
      }
    }
    UIViewController *presented = orientationViewController.presentedViewController;
    while (presented && (presented.modalPresentationStyle == UIModalPresentationFullScreen ||
                         presented.modalPresentationStyle == UIModalPresentationOverFullScreen)) {
      orientationViewController = presented;
      presented = presented.presentedViewController;
    }
    if (orientationViewController) {
      UIInterfaceOrientationMask vcSupportedOrientations =
          orientationViewController.supportedInterfaceOrientations;
      // An empty UINavigationController or similar container returns 0 from
      // supportedInterfaceOrientations, in which case UIKit falls back to the window's
      // supported orientations. Only mask by the view controller's supported orientations
      // if it specifies a non-zero mask.
      if (vcSupportedOrientations != 0) {
        supportedOrientations &= vcSupportedOrientations;
      }
    }
  }
  return (supportedOrientations & targetMask) != 0;
}

/**
 * Returns @c YES when @c scene is an iPad scene whose bounds do not fill @c scene.screen (such as
 * Split View, Slide Over, or a non-fullscreen Stage Manager window).
 */
static BOOL IsSceneInPadSplitView(UIWindowScene *scene, UIDevice *currentDevice)
    API_AVAILABLE(ios(16.0)) {
  UIUserInterfaceIdiom idiom = currentDevice.userInterfaceIdiom;
  if (idiom != UIUserInterfaceIdiomPad || !scene) {
    return NO;
  }
  UIScreen *screen = scene.screen;
  if (!screen) {
    return NO;
  }
  CGSize sceneSize;
#if (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 260000)
  if (@available(iOS 26.0, *)) {
    sceneSize = scene.effectiveGeometry.coordinateSpace.bounds.size;
  } else
#endif
  {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    sceneSize = scene.coordinateSpace.bounds.size;
#pragma clang diagnostic pop
  }
  return GREYIsSceneSizeInPadSplitView(idiom, sceneSize, screen.bounds.size);
}

/**
 * Dispatches a scene geometry rotation request to @c interfaceOrientation, waits for completion or
 * denial, and falls back to compensated @c XCUIDevice orientation when programmatic geometry
 * updates are denied while the app supports @c interfaceOrientation.
 *
 * @return @c YES if execution completed without dispatch or idling failure, or @c NO otherwise
 *         (with @c outSyncError populated if idling failed).
 */
static BOOL RequestAndWaitForSceneRotation(UIWindowScene *scene,
                                           UIInterfaceOrientation interfaceOrientation,
                                           XCUIDevice *sharedDevice, UIDevice *currentDevice,
                                           BOOL appSupportsOrientation,
                                           CFTimeInterval interactionTimeout,
                                           NSError **outGeometryError, BOOL *outUsedCompensation,
                                           GREYError **outSyncError) API_AVAILABLE(ios(16.0)) {
  NSObject *errorLock = [[NSObject alloc] init];
  __block NSError *geometryError = nil;
  __block CFAbsoluteTime requestDeniedDeadline = 0;
  void (^geometryErrorHandler)(NSString *, NSInteger, NSString *) =
      ^(NSString *domain, NSInteger code, NSString *localizedDescription) {
        if (!domain && code == 0 && !localizedDescription) {
          return;
        }
        NSDictionary<NSErrorUserInfoKey, id> *userInfo =
            localizedDescription ? @{NSLocalizedDescriptionKey : localizedDescription} : nil;
        NSError *localErr =
            [NSError errorWithDomain:(domain ?: @"UnknownDomain") code:code userInfo:userInfo];
        @synchronized(errorLock) {
          geometryError = localErr;
        }
      };
  if (![GREY_REMOTE_CLASS_IN_APP(GREYUILibUtils) rotateWindowScene:scene
                                            toInterfaceOrientation:interfaceOrientation
                                                      errorHandler:geometryErrorHandler]) {
    return NO;
  }

  GREYCondition *rotationWait = [GREYCondition
      conditionWithName:@"Wait for scene geometry orientation"
                  block:^BOOL {
                    if (scene.effectiveGeometry.interfaceOrientation == interfaceOrientation) {
                      return YES;
                    }
                    @synchronized(errorLock) {
                      NSError *currentError = geometryError;
                      if (currentError) {
                        if (!GREYIsGeometryRequestDeniedError(currentError)) {
                          return YES;
                        }
                        if (requestDeniedDeadline == 0) {
                          requestDeniedDeadline =
                              CFAbsoluteTimeGetCurrent() + kGeometryDeniedGracePeriod;
                        } else if (CFAbsoluteTimeGetCurrent() >= requestDeniedDeadline) {
                          return YES;
                        }
                      }
                    }
                    return NO;
                  }];
  CFTimeInterval waitTimeout = appSupportsOrientation
                                   ? interactionTimeout
                                   : MIN(interactionTimeout, kUnsupportedOrientationWaitTimeout);
  (void)[rotationWait waitWithTimeout:waitTimeout pollInterval:0.1];

  NSError *capturedGeometryError = nil;
  @synchronized(errorLock) {
    capturedGeometryError = geometryError;
  }
  if (outGeometryError) {
    *outGeometryError = capturedGeometryError;
  }

  // In windowing modes that disallow programmatic geometry updates (e.g., unfolded foldable
  // displays such as iPhone Duo, where the inner display's native orientation is rotated relative
  // to XCUIDevice), compensate using the observed clockwise offset between XCUIDevice and the
  // scene's effectiveGeometry.
  if (GREYShouldAttemptOrientationCompensation(
          scene.effectiveGeometry.interfaceOrientation, interfaceOrientation, capturedGeometryError,
          appSupportsOrientation, IsSceneInPadSplitView(scene, currentDevice))) {
    // Wait for any in-flight rotation triggered by [sharedDevice setOrientation:] to finish
    // before sampling scene.effectiveGeometry.interfaceOrientation to compute the offset.
    if (!GREYWaitForAppToIdleWithTimeoutAndError(interactionTimeout, outSyncError)) {
      return NO;
    }
    if (scene.effectiveGeometry.interfaceOrientation != interfaceOrientation) {
      UIDeviceOrientation priorDeviceOrientation = sharedDevice.orientation;
      UIDeviceOrientation compensatedOrientation =
          GREYCompensatedDeviceOrientationForTargetOrientation(
              interfaceOrientation, priorDeviceOrientation,
              scene.effectiveGeometry.interfaceOrientation);
      if (compensatedOrientation != UIDeviceOrientationUnknown) {
        [sharedDevice setOrientation:compensatedOrientation];
        GREYCondition *compensatedWait =
            [GREYCondition conditionWithName:@"Wait for compensated scene geometry orientation"
                                       block:^BOOL {
                                         return scene.effectiveGeometry.interfaceOrientation ==
                                                interfaceOrientation;
                                       }];
        CFTimeInterval compensatedTimeout =
            MIN(interactionTimeout, kCompensatedOrientationWaitTimeout);
        BOOL didApplyCompensatedOrientation = NO;
        if ([compensatedWait waitWithTimeout:compensatedTimeout pollInterval:0.1]) {
          if (!GREYWaitForAppToIdleWithTimeoutAndError(interactionTimeout, outSyncError)) {
            return NO;
          }
          if (scene.effectiveGeometry.interfaceOrientation == interfaceOrientation) {
            GREYUpdateOrientationCompensationCache(&gCompensationCache, YES, interfaceOrientation,
                                                   compensatedOrientation,
                                                   UIDeviceOrientationUnknown);
            if (outUsedCompensation) {
              *outUsedCompensation = YES;
            }
            didApplyCompensatedOrientation = YES;
          }
        }
        if (!didApplyCompensatedOrientation) {
          [sharedDevice setOrientation:priorDeviceOrientation];
          // Wait for the rollback rotation to settle so CreateRotationError and callers do not
          // sample an unsettled scene state.
          (void)GREYWaitForAppToIdleWithTimeoutAndError(interactionTimeout, nil);
        }
      }
    }
  }
  return YES;
}
#endif  // (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 160000)

/**
 * Rotates the application's active window scene (on iOS 16+) or UIDevice (on earlier iOS versions)
 * to match @c interfaceOrientation.
 *
 * @param interfaceOrientation           The target interface orientation.
 * @param sharedDevice                   The XCUIDevice instance used to update hardware
 * orientation.
 * @param currentDevice                  The remote UIDevice instance in the host application.
 * @param interactionTimeout             Maximum time in seconds to wait for scene rotation.
 * @param[out] outScene                  Populated with the active UIWindowScene on iOS 16+.
 * @param[out] outGeometryError          Populated if UIKit rejects the scene geometry update.
 * @param[out] outSyncErrorAfterRotation Populated if the application fails to idle after rotation.
 *
 * @return @c YES if the application rotated to @c interfaceOrientation, @c NO otherwise.
 */
static BOOL RotateApplicationToOrientation(UIInterfaceOrientation interfaceOrientation,
                                           XCUIDevice *sharedDevice, UIDevice *currentDevice,
                                           CFTimeInterval interactionTimeout,
                                           UIWindowScene **outScene, NSError **outGeometryError,
                                           GREYError **outSyncErrorAfterRotation) {
  UIDeviceOrientation deviceOrientation =
      [GREYConstants deviceOrientationForInterfaceOrientation:interfaceOrientation];
#if (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 160000)
  if (@available(iOS 16.0, *)) {
    UIWindowScene *scene = [GREY_REMOTE_CLASS_IN_APP(GREYUILibUtils) activeWindowScene];
    if (outScene) {
      *outScene = scene;
    }
    if (!scene) {
      return NO;
    }
    if (scene.effectiveGeometry.interfaceOrientation == interfaceOrientation) {
      if (currentDevice.orientation != deviceOrientation) {
        [currentDevice setOrientation:deviceOrientation animated:NO];
        return GREYWaitForAppToIdleWithTimeoutAndError(interactionTimeout,
                                                       outSyncErrorAfterRotation);
      }
      return YES;
    }

    // On iOS 27+, changing XCUIDevice.orientation alone does not always update
    // UIDevice.currentDevice.orientation in-process. Pre-sync currentDevice and idle intentionally
    // BEFORE IsInterfaceOrientationSupportedByScene and requestGeometryUpdateWithPreferences:
    // (note: this mutates UIDevice.currentDevice.orientation and posts
    // UIDeviceOrientationDidChangeNotification even if the scene later rejects the rotation) so
    // orientation-change observers (such as fullscreen modal dismissals that unlock the target
    // orientation) settle first; PortraitUpsideDown is excluded because iOS 27/notched devices may
    // ignore or reject upside-down hardware orientation. We sync currentDevice again below after
    // scene rotation succeeds in case UIKit rotated the scene without updating UIDevice.
    if (@available(iOS 27.0, *)) {
      if (interfaceOrientation != UIInterfaceOrientationPortraitUpsideDown &&
          currentDevice.orientation != deviceOrientation) {
        [currentDevice setOrientation:deviceOrientation animated:NO];
        if (!GREYWaitForAppToIdleWithTimeoutAndError(interactionTimeout,
                                                     outSyncErrorAfterRotation)) {
          return NO;
        }
        scene = [GREY_REMOTE_CLASS_IN_APP(GREYUILibUtils) activeWindowScene];
        if (outScene) {
          *outScene = scene;
        }
        if (!scene) {
          return NO;
        }
        if (scene.effectiveGeometry.interfaceOrientation == interfaceOrientation) {
          return YES;
        }
      }
    }

    BOOL appSupportsOrientation =
        IsInterfaceOrientationSupportedByScene(scene, interfaceOrientation, currentDevice);
    NSError *localGeometryError = nil;
    BOOL usedCompensation = NO;
    if (!RequestAndWaitForSceneRotation(scene, interfaceOrientation, sharedDevice, currentDevice,
                                        appSupportsOrientation, interactionTimeout,
                                        &localGeometryError, &usedCompensation,
                                        outSyncErrorAfterRotation)) {
      return NO;
    }

    if (scene.effectiveGeometry.interfaceOrientation != interfaceOrientation &&
        !appSupportsOrientation &&
        IsInterfaceOrientationSupportedByScene(scene, interfaceOrientation, currentDevice)) {
      localGeometryError = nil;
      if (!RequestAndWaitForSceneRotation(scene, interfaceOrientation, sharedDevice, currentDevice,
                                          YES, interactionTimeout, &localGeometryError,
                                          &usedCompensation, outSyncErrorAfterRotation)) {
        return NO;
      }
    }

    if (scene.effectiveGeometry.interfaceOrientation != interfaceOrientation) {
      if (outGeometryError) {
        *outGeometryError = localGeometryError;
      }
      return NO;
    }
    if (!usedCompensation) {
      GREYUpdateOrientationCompensationCache(&gCompensationCache, NO, interfaceOrientation,
                                             sharedDevice.orientation, deviceOrientation);
    }
    if (currentDevice.orientation != deviceOrientation) {
      [currentDevice setOrientation:deviceOrientation animated:NO];
    }
    return GREYWaitForAppToIdleWithTimeoutAndError(interactionTimeout, outSyncErrorAfterRotation);
  }
#endif  // (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 160000)
  if (currentDevice.orientation != deviceOrientation) {
    [currentDevice setOrientation:deviceOrientation animated:NO];
  }
  if (currentDevice.orientation != deviceOrientation) {
    return NO;
  }
  return GREYWaitForAppToIdleWithTimeoutAndError(interactionTimeout, outSyncErrorAfterRotation);
}

/**
 * Builds a @c GREYError describing why interface rotation to @c interfaceOrientation failed.
 */
static GREYError *CreateRotationError(UIInterfaceOrientation interfaceOrientation,
                                      UIDeviceOrientation deviceOrientation,
                                      XCUIDevice *sharedDevice, UIDevice *currentDevice,
                                      UIWindowScene *scene, GREYError *syncErrorBeforeRotation,
                                      GREYError *syncErrorAfterRotation, NSError *geometryError) {
  NSString *errorDescription = nil;
  NSMutableDictionary<NSString *, id> *errorDetails = [[NSMutableDictionary alloc] init];

  if (syncErrorBeforeRotation) {
    errorDetails[kErrorDetailRecoverySuggestionKey] =
        syncErrorBeforeRotation.userInfo[kErrorFailureReasonKey];
    errorDescription = @"Application did not idle before rotating.";
  } else if (syncErrorAfterRotation) {
    errorDetails[kErrorDetailRecoverySuggestionKey] =
        syncErrorAfterRotation.userInfo[kErrorFailureReasonKey];
    errorDescription =
        @"Application did not idle after rotating and before verifying the rotation.";
  } else if (interfaceOrientation == UIInterfaceOrientationUnknown) {
    errorDescription = [NSString
        stringWithFormat:
            @"Could not rotate application to orientation: %tu because the orientation is not "
            @"supported by the rotation API. The supported orientations are "
            @"UIDeviceOrientationPortrait (%tu), UIDeviceOrientationPortraitUpsideDown (%tu), "
            @"UIDeviceOrientationLandscapeLeft (%tu), UIDeviceOrientationLandscapeRight (%tu).",
            deviceOrientation, UIDeviceOrientationPortrait, UIDeviceOrientationPortraitUpsideDown,
            UIDeviceOrientationLandscapeLeft, UIDeviceOrientationLandscapeRight];
  } else if (interfaceOrientation == UIInterfaceOrientationPortraitUpsideDown && !geometryError) {
    errorDescription = @"Could not rotate the device to portraitUpsideDown because the hosting "
                       @"device doesn't support this orientation.";
  } else {
    UIDeviceOrientation appDeviceOrientation = currentDevice.orientation;
#if (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 160000)
    if (@available(iOS 16.0, *)) {
      if (!scene) {
        scene = [GREY_REMOTE_CLASS_IN_APP(GREYUILibUtils) activeWindowScene];
      }
      appDeviceOrientation = [GREYConstants
          deviceOrientationForInterfaceOrientation:scene.effectiveGeometry.interfaceOrientation];
    }
#endif  // (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 160000)
    errorDescription = [NSString
        stringWithFormat:@"Could not rotate application to orientation: %tu. After applying "
                         @"the orientation, either XCUIDevice orientation (%tu) or application "
                         @"orientation (%tu) doesn't match the requested orientation.",
                         deviceOrientation, sharedDevice.orientation, appDeviceOrientation];
    if (geometryError) {
      NSString *geometryErrorDetails =
          [NSString stringWithFormat:@"%@ (%@:%ld)", geometryError.localizedDescription,
                                     geometryError.domain, (long)geometryError.code];
      errorDescription = [NSString stringWithFormat:@"%@ Underlying geometry update error: %@.",
                                                    errorDescription, geometryErrorDetails];
      errorDetails[kErrorDescriptionKey] = geometryErrorDetails;
    }
    errorDetails[kErrorDetailRecoverySuggestionKey] =
        @"Verify if orientation is locked (e.g. shouldAutorotate returns NO, or "
        @"supportedInterfaceOrientations does not match the target orientation).";
  }

  return GREYErrorMakeWithUserInfo(kGREYSyntheticEventInjectionErrorDomain,
                                   kGREYOrientationChangeFailedErrorCode, errorDescription,
                                   errorDetails);
}

- (BOOL)rotateInterfaceToOrientation:(UIInterfaceOrientation)interfaceOrientation
                               error:(NSError **)error {
  GREYError *syncErrorBeforeRotation = nil;
  GREYError *syncErrorAfterRotation = nil;
  NSError *geometryError = nil;
  UIWindowScene *scene = nil;
  BOOL success = NO;
  __block BOOL sendOrientationChangeNotification = NO;
  XCUIDevice *sharedDevice = [XCUIDevice sharedDevice];
  UIDevice *currentDevice = [GREY_REMOTE_CLASS_IN_APP(UIDevice) currentDevice];
  UIDeviceOrientation deviceOrientation =
      [GREYConstants deviceOrientationForInterfaceOrientation:interfaceOrientation];

  if (interfaceOrientation != UIInterfaceOrientationUnknown) {
    NSNotificationCenter *notificationCenter =
        [GREY_REMOTE_CLASS_IN_APP(NSNotificationCenter) defaultCenter];
    // Listen for UIDeviceOrientationDidChangeNotification on the app side to check if an
    // orientation change notification was posted.
    id notificationObserver =
        [notificationCenter addObserverForName:UIDeviceOrientationDidChangeNotification
                                        object:nil
                                         queue:nil
                                    usingBlock:^(NSNotification *_Nonnull note) {
                                      sendOrientationChangeNotification = YES;
                                    }];

    @try {
      CFTimeInterval interactionTimeout =
          GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration);
      if (GREYWaitForAppToIdleWithTimeoutAndError(interactionTimeout, &syncErrorBeforeRotation)) {
        BOOL alreadyAtTargetOrientation = NO;
#if (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 160000)
        if (@available(iOS 16.0, *)) {
          UIWindowScene *currentScene =
              [GREY_REMOTE_CLASS_IN_APP(GREYUILibUtils) activeWindowScene];
          alreadyAtTargetOrientation =
              currentScene &&
              currentScene.effectiveGeometry.interfaceOrientation == interfaceOrientation;
        }
#endif
        if (GREYShouldSetXCUIDeviceOrientation(interfaceOrientation, deviceOrientation,
                                               alreadyAtTargetOrientation, sharedDevice.orientation,
                                               gCompensationCache)) {
          GREYResetOrientationCompensationCache(&gCompensationCache);
          [sharedDevice setOrientation:deviceOrientation];
        }
        if (GREYWaitForAppToIdleWithTimeoutAndError(interactionTimeout, &syncErrorAfterRotation)) {
          success = RotateApplicationToOrientation(interfaceOrientation, sharedDevice,
                                                   currentDevice, interactionTimeout, &scene,
                                                   &geometryError, &syncErrorAfterRotation);
        }
      }
    } @finally {
      // Stop listening for orientation change notifications.
      [notificationCenter removeObserver:notificationObserver];
    }
  }

  if (!success) {
    GREYError *rotationError =
        CreateRotationError(interfaceOrientation, deviceOrientation, sharedDevice, currentDevice,
                            scene, syncErrorBeforeRotation, syncErrorAfterRotation, geometryError);
    GREYHandleInteractionError(rotationError, error);
    return NO;
  }

  // Send a notification for the orientation change to the test side since we have confirmed the
  // app has changed its orientation.
  if (sendOrientationChangeNotification) {
    [[NSNotificationCenter defaultCenter]
        postNotificationName:UIDeviceOrientationDidChangeNotification
                      object:nil];
  }

  return YES;
}

- (BOOL)rotateDeviceToOrientation:(UIDeviceOrientation)deviceOrientation error:(NSError **)error {
  UIInterfaceOrientation interfaceOrientation =
      [GREYConstants interfaceOrientationForDeviceOrientation:deviceOrientation];
  return [self rotateInterfaceToOrientation:interfaceOrientation error:error];
}

// Schedules work on the main run loop outside dispatch_get_main_queue() so nested eDO callbacks
// (e.g. UIDeviceOrientationDidChangeNotification) and run-loop waits inside
// RotateApplicationToOrientation do not deadlock the serial main dispatch queue. Note that
// RotateApplicationToOrientation still executes synchronous GREYCondition /
// GREYWaitForAppToIdleWithTimeoutAndError waits inside the run-loop callout, spinning
// CFRunLoopRun() synchronously on the main thread during those stages.
static void PerformOnMainRunLoop(dispatch_block_t block) {
  CFRunLoopRef mainRunLoop = CFRunLoopGetMain();
  CFRunLoopPerformBlock(mainRunLoop, kCFRunLoopCommonModes, block);
  CFRunLoopWakeUp(mainRunLoop);
}

- (void)rotateInterfaceToOrientation:(UIInterfaceOrientation)interfaceOrientation
                   completionHandler:(void (^)(NSError *error))completionHandler {
  UIDeviceOrientation deviceOrientation =
      [GREYConstants deviceOrientationForInterfaceOrientation:interfaceOrientation];

  if (interfaceOrientation == UIInterfaceOrientationUnknown) {
    GREYError *rotationError =
        CreateRotationError(interfaceOrientation, deviceOrientation, nil, nil, nil, nil, nil, nil);
    PerformOnMainRunLoop(^{
      completionHandler(rotationError);
    });
    return;
  }

  PerformOnMainRunLoop(^{
    XCUIDevice *sharedDevice = nil;
    UIDevice *currentDevice = nil;
    __block BOOL sendOrientationChangeNotification = NO;
    NSObject *notificationLock = [[NSObject alloc] init];
    NSNotificationCenter *notificationCenter = nil;
    id notificationObserver = nil;
    CFTimeInterval interactionTimeout = 0;
    NSException *setupException = nil;
    @try {
      sharedDevice = [XCUIDevice sharedDevice];
      interactionTimeout = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration);
      currentDevice = [GREY_REMOTE_CLASS_IN_APP(UIDevice) currentDevice];
      notificationCenter = [GREY_REMOTE_CLASS_IN_APP(NSNotificationCenter) defaultCenter];
      notificationObserver =
          [notificationCenter addObserverForName:UIDeviceOrientationDidChangeNotification
                                          object:nil
                                           queue:nil
                                      usingBlock:^(NSNotification *_Nonnull note) {
                                        @synchronized(notificationLock) {
                                          sendOrientationChangeNotification = YES;
                                        }
                                      }];
    } @catch (NSException *exception) {
      setupException = exception;
    }
    if (setupException) {
      completionHandler(ErrorFromException(setupException));
      return;
    }

    dispatch_block_t removeObserverSafely = ^{
      if (!notificationCenter || !notificationObserver) {
        return;
      }
      @try {
        [notificationCenter removeObserver:notificationObserver];
      } @catch (NSException *ignored) {
      }
    };

    void (^finishRotation)(BOOL, UIWindowScene *, GREYError *, GREYError *, NSError *) =
        ^(BOOL success, UIWindowScene *scene, GREYError *syncErrorBeforeRotation,
          GREYError *syncErrorAfterRotation, NSError *geometryError) {
          removeObserverSafely();
          if (!success) {
            GREYError *rotationError = nil;
            @try {
              rotationError = CreateRotationError(
                  interfaceOrientation, deviceOrientation, sharedDevice, currentDevice, scene,
                  syncErrorBeforeRotation, syncErrorAfterRotation, geometryError);
            } @catch (NSException *exception) {
              rotationError = ErrorFromException(exception);
            }
            completionHandler(rotationError);
            return;
          }
          BOOL shouldPostNotification = NO;
          @synchronized(notificationLock) {
            shouldPostNotification = sendOrientationChangeNotification;
          }
          if (shouldPostNotification) {
            [[NSNotificationCenter defaultCenter]
                postNotificationName:UIDeviceOrientationDidChangeNotification
                              object:nil];
          }
          completionHandler(nil);
        };

    void (^handleException)(NSException *) = ^(NSException *exception) {
      removeObserverSafely();
      completionHandler(ErrorFromException(exception));
    };

    GREYWaitForAppToIdleWithTimeoutAndCompletionHandler(
        interactionTimeout, ^(NSError *beforeWaitError) {
          if (beforeWaitError) {
            GREYError *syncError = GREYErrorFromError(beforeWaitError);
            PerformOnMainRunLoop(^{
              finishRotation(NO, nil, syncError, nil, nil);
            });
            return;
          }
          PerformOnMainRunLoop(^{
            NSException *prepareException = nil;
            @try {
              BOOL alreadyAtTargetOrientation = NO;
#if (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 160000)
              if (@available(iOS 16.0, *)) {
                UIWindowScene *currentScene =
                    [GREY_REMOTE_CLASS_IN_APP(GREYUILibUtils) activeWindowScene];
                alreadyAtTargetOrientation =
                    currentScene &&
                    currentScene.effectiveGeometry.interfaceOrientation == interfaceOrientation;
              }
#endif
              if (GREYShouldSetXCUIDeviceOrientation(
                      interfaceOrientation, deviceOrientation, alreadyAtTargetOrientation,
                      sharedDevice.orientation, gCompensationCache)) {
                GREYResetOrientationCompensationCache(&gCompensationCache);
                [sharedDevice setOrientation:deviceOrientation];
              }
            } @catch (NSException *exception) {
              prepareException = exception;
            }
            if (prepareException) {
              handleException(prepareException);
              return;
            }
            GREYWaitForAppToIdleWithTimeoutAndCompletionHandler(
                interactionTimeout, ^(NSError *afterWaitError) {
                  if (afterWaitError) {
                    GREYError *syncError = GREYErrorFromError(afterWaitError);
                    PerformOnMainRunLoop(^{
                      finishRotation(NO, nil, nil, syncError, nil);
                    });
                    return;
                  }
                  PerformOnMainRunLoop(^{
                    UIWindowScene *scene = nil;
                    NSError *geometryError = nil;
                    GREYError *syncErrorAfterRotation = nil;
                    BOOL success = NO;
                    NSException *rotationException = nil;
                    @try {
                      success = RotateApplicationToOrientation(
                          interfaceOrientation, sharedDevice, currentDevice, interactionTimeout,
                          &scene, &geometryError, &syncErrorAfterRotation);
                    } @catch (NSException *exception) {
                      rotationException = exception;
                    }
                    if (rotationException) {
                      handleException(rotationException);
                      return;
                    }
                    finishRotation(success, scene, nil, syncErrorAfterRotation, geometryError);
                  });
                });
          });
        });
  });
}

- (NSString *)SystemAlertTextWithError:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] systemAlertTextWithError:error];
}

/** Standalone API for GREYSystemAlertHandler::systemAlertType. */
- (GREYSystemAlertType)SystemAlertType {
  return [[GREYSystemAlertHandler sharedHandler] systemAlertType];
}

/** Standalone API for GREYSystemAlertHandler::acceptSystemDialogWithError:. */
- (BOOL)AcceptSystemDialogWithError:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] acceptSystemDialogWithError:error];
}

/** Standalone API for GREYSystemAlertHandler::denySystemDialogWithError:. */
- (BOOL)DenySystemDialogWithError:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] denySystemDialogWithError:error];
}

/** Standalone API for GREYSystemAlertHandler::tapSystemDialogButtonWithText:error:. */
- (BOOL)TapSystemDialogButtonWithText:(NSString *)text error:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] tapSystemDialogButtonWithText:text error:error];
}

/** Standalone API for GREYSystemAlertHandler::typeSystemAlertText:forPlaceholderText:error:. */
- (BOOL)TypeSystemAlertText:(NSString *)textToType
         forPlaceholderText:(NSString *)placeholderText
                      error:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] typeSystemAlertText:textToType
                                                  forPlaceholderText:placeholderText
                                                               error:error];
}

/** Standalone API for GREYSystemAlertHandler::waitForAlertVisibility:withTimeout:. */
- (BOOL)WaitForAlertVisibility:(BOOL)visible withTimeout:(CFTimeInterval)seconds {
  return [[GREYSystemAlertHandler sharedHandler] waitForAlertVisibility:visible
                                                            withTimeout:seconds];
}

- (BOOL)activitySheetPresentWithError:(NSError **)error {
  return [self activitySheetWithError:error] != nil;
}

- (XCUIElement *)activitySheetWithError:(NSError **)error {
  GREYError *localError;
  XCUIApplication *currentApplication = [[XCUIApplication alloc] init];
  double timeoutInSeconds = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration);
  XCUIElement *activitySheet = GetActivitySheetElement(currentApplication);
  BOOL result = [activitySheet waitForExistenceWithTimeout:timeoutInSeconds];
  // Acts as a defensive check for EarlGrey synchronization. For iOS 16, the matcher would just be
  // grey_kindOfClassName(@"_UIActivityContentCollectionView").
  [[EarlGrey selectElementWithMatcher:[GREYMatchers activitySheetPresentMatcher]]
      assertWithMatcher:[GREYMatchers matcherForNotNil]
                  error:&localError];
  if (!result) {
    localError =
        GREYErrorMake(kGREYActivitySheetHandlingErrorDomain,
                      GREYActivitySheetHandlingSheetNotPresent, @"Activity Sheet not present");
    GREYHandleInteractionError(localError, error);
    return nil;
  }
  return activitySheet;
}

- (BOOL)activitySheetAbsentWithError:(NSError **)error {
  GREYError *localError;
  [[EarlGrey selectElementWithMatcher:[GREYMatchers activitySheetPresentMatcher]]
      assertWithMatcher:[GREYMatchers matcherForNil]
                  error:&localError];
  // If there is no error, then the sheet is absent, so we don't need to check again.
  if (!localError) {
    return YES;
  }

  XCUIApplication *application = [[XCUIApplication alloc] init];
  double timeoutInSeconds = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration);
  if ([GetActivitySheetElement(application) waitForNonExistenceWithTimeout:timeoutInSeconds]) {
    return YES;
  }

  localError = GREYErrorMake(kGREYActivitySheetHandlingErrorDomain,
                             GREYActivitySheetHandlingSheetNotAbsent, @"Activity Sheet present.");
  GREYHandleInteractionError(localError, error);
  return NO;
}

- (BOOL)activitySheetPresentWithURL:(NSString *)URL error:(NSError **)error NS_SWIFT_NOTHROW {
  GREYError *localError;
  BOOL sheetPresent = [self activitySheetPresentWithError:&localError];
  if (sheetPresent) {
    XCUIApplication *application = [[XCUIApplication alloc] init];
    double timeoutInSeconds = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration);
    sheetPresent = [application.otherElements[URL] waitForExistenceWithTimeout:timeoutInSeconds];
  }
  if (!sheetPresent) {
    NSString *description =
        [NSString stringWithFormat:@"Activity Sheet with URL couldn't be found: %@", URL];
    localError = GREYErrorMake(kGREYActivitySheetHandlingErrorDomain,
                               GREYActivitySheetHandlingSheetWithURLNotPresent, description);
    GREYHandleInteractionError(localError, error);
    return NO;
  }
  return sheetPresent;
}

- (void)tapElementInActivitySheetWithID:(NSString *)identifier error:(NSError **)error {
  [[self elementInActivitySheetWithID:identifier type:XCUIElementTypeAny error:error] tap];
}

- (BOOL)tapButtonInActivitySheetWithId:(NSString *)identifier error:(NSError **)error {
  XCUIElement *button = [self buttonInActivitySheetWithID:identifier error:error];
  [button tap];
  return button != nil;
}

- (BOOL)buttonPresentInActivitySheetWithId:(NSString *)identifier error:(NSError **)error {
  return [self buttonInActivitySheetWithID:identifier error:error] != nil;
}

- (XCUIElement *)buttonInActivitySheetWithID:(NSString *)identifier
                                       error:(NSError **)error API_AVAILABLE(ios(17)) {
  if ([identifier isEqualToString:@"Close"]) {
    return [self elementInActivitySheetWithID:identifier type:XCUIElementTypeButton error:error];
  }
  return [self elementInActivitySheetWithID:identifier type:XCUIElementTypeStaticText error:error];
}

- (XCUIElement *)elementInActivitySheetWithID:(NSString *)identifier
                                         type:(XCUIElementType)type
                                        error:(NSError **)error API_AVAILABLE(ios(17)) {
  XCUIElement *activitySheet = [self activitySheetWithError:error];
  if (!activitySheet) {
    return nil;
  }

  XCUIElementQuery *activityTexts = [activitySheet descendantsMatchingType:type];
  XCUIElement *element = [activityTexts elementMatchingType:type identifier:identifier];

  double timeoutInSeconds = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration);
  if ([element waitForExistenceWithTimeout:timeoutInSeconds]) {
    return element;
  }

  NSString *description = [NSString
      stringWithFormat:@"Activity Sheet element not present with identifier: %@", identifier];
  GREYError *localError =
      GREYErrorMake(kGREYActivitySheetHandlingErrorDomain,
                    GREYActivitySheetHandlingSheetElementNotPresent, description);
  GREYHandleInteractionError(localError, error);
  return nil;
}

- (BOOL)closeActivitySheetWithError:(NSError **)error {
  if (![self activitySheetPresentWithError:error]) {
    return NO;
  }

  // Popover dismiss region is present on iPads and sheets with small detents on iOS 26.
  XCUIApplication *currentApplication = [[XCUIApplication alloc] init];
  XCUIElement *dismissRegion = currentApplication.otherElements[@"PopoverDismissRegion"];
  if (dismissRegion.exists && dismissRegion.hittable) {
    [dismissRegion tap];
    return YES;
  }
  return [self tapButtonInActivitySheetWithId:@"Close" error:error];
}

#endif  // TARGET_OS_IOS

@end
