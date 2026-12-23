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

#import "XCTestCase+GREYTest.h"
#import "XCTestCase+GREYTestPrivate.h"

#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <stddef.h>

#import "GREYFatalAsserts.h"
#import "GREYTestApplicationDistantObject+Private.h"
#import "GREYTestApplicationDistantObject.h"
#import "GREYError.h"
#import "GREYLogger.h"
#import "GREYSwizzler.h"
#import "GREYFailureScreenshotSaver.h"
#import "GREYTestCaseInvocation.h"

/**
 * Stack of XCTestCase objects being being executed. This enables the tracking of different nested
 * tests that have been invoked. If empty, then the run is outside the context of a running test.
 */
static NSMutableArray<XCTestCase *> *gExecutingTestCaseStack;

/** Block which will be called when EarlGrey detects that the app-under-test has crashed. */
static void (^gHostApplicationCrashHandler)(void);

/** The port number of the last app-under-test which has crashed. */
static uint16_t gHostApplicationPortForLastCrash;

/** The failure count within a test case. */
static NSUInteger gFailureCount;

/** Thread-local count of recorded XCTest issues on the current thread. */
static __thread NSUInteger gRecordedIssueCount;

/** Thread-local recursion depth for suppressing @c continueAfterFailure interruption. */
static __thread NSInteger gSuppressRecordIssueInterruptionDepth;

// Extern constants.
NSString *const kGREYXCTestCaseInstanceWillSetUp = @"GREYXCTestCaseInstanceWillSetUp";
NSString *const kGREYXCTestCaseInstanceDidSetUp = @"GREYXCTestCaseInstanceDidSetUp";
NSString *const kGREYXCTestCaseInstanceWillTearDown = @"GREYXCTestCaseInstanceWillTearDown";
NSString *const kGREYXCTestCaseInstanceDidTearDown = @"GREYXCTestCaseInstanceDidTearDown";
NSString *const kGREYXCTestCaseInstanceDidPass = @"GREYXCTestCaseInstanceDidPass";
NSString *const kGREYXCTestCaseInstanceDidFail = @"GREYXCTestCaseInstanceDidFail";
NSString *const kGREYXCTestCaseInstanceDidFinish = @"GREYXCTestCaseInstanceDidFinish";
NSString *const kGREYXCTestCaseNotificationKey = @"GREYXCTestCaseNotificationKey";

@interface XCTestCase (GREYTestInternal)
- (void)grey_sendNotification:(NSString *)notificationName;
- (void)saveXCUITestRelatedScreenshot;
@end

/**
 * Checks if there's an app-under-test crash which hasn't been handled yet. If that's the case,
 * @c handler will be invoked. @c handler can indicate that the crash has been handled by returning
 * @c YES. If @c NO is returned by @c handler, the next invocation to this method will again invoke
 * the passed in @c handler to handle the crash.
 *
 * @param handler The block that will be invoked when there is an unhandled app-under-test crash.
 */
static void CheckUnhandledHostApplicationCrashWithHandler(BOOL (^handler)(void));

static void *const kGREYSetUpRunKey = (void *)&kGREYSetUpRunKey;
static void *const kGREYTearDownRunKey = (void *)&kGREYTearDownRunKey;
static void *const kGREYTearDownWithCompletionRunKey = (void *)&kGREYTearDownWithCompletionRunKey;

/**
 * Swizzles either -[setUp] or -[tearDown] on |klass| using a block-based implementation.
 *
 * Every class is hooked directly because tests are not expected to call `[super setUp]` or
 * `[super tearDown]`. The run key guards against nested hooks and duplicate notifications
 * when a subclass does call `[super ...]`.
 */
static void SwizzleLifecycleMethod(Class klass, SEL selector, void *const runKey,
                                   void (^preInvokeBlock)(XCTestCase *testCase),
                                   void (^postInvokeBlock)(XCTestCase *testCase)) {
  Method method = class_getInstanceMethod(klass, selector);
  GREYFatalAssertWithMessage(method != NULL, @"Cannot swizzle %@ %@", klass,
                             NSStringFromSelector(selector));
  IMP originalIMP = method_getImplementation(method);
  const char *types = method_getTypeEncoding(method);
  IMP hookIMP = imp_implementationWithBlock(^(XCTestCase *testCase) {
    if (!objc_getAssociatedObject(testCase, runKey)) {
      objc_setAssociatedObject(testCase, runKey, @(YES), OBJC_ASSOCIATION_RETAIN);
      @try {
        if (preInvokeBlock) {
          preInvokeBlock(testCase);
        }

        ((void (*)(id, SEL))originalIMP)(testCase, selector);

        if (postInvokeBlock) {
          postInvokeBlock(testCase);
        }
      } @finally {
        objc_setAssociatedObject(testCase, runKey, nil, OBJC_ASSOCIATION_RETAIN);
      }
    } else {
      ((void (*)(id, SEL))originalIMP)(testCase, selector);
    }
  });
  if (!class_addMethod(klass, selector, hookIMP, types)) {
    method_setImplementation(method, hookIMP);
  }
}

static void SwizzleSetUp(Class klass) {
  SwizzleLifecycleMethod(
      klass, @selector(setUp), kGREYSetUpRunKey,
      ^(XCTestCase *testCase) {
        gFailureCount = testCase.testRun.failureCount;
        [testCase grey_sendNotification:kGREYXCTestCaseInstanceWillSetUp];
        [XCTestCase grey_checkAndInvokeHostApplicationCrashHandler];
      },
      ^(XCTestCase *testCase) {
        [testCase grey_sendNotification:kGREYXCTestCaseInstanceDidSetUp];
      });
}

static void SwizzleTearDown(Class klass) {
  SwizzleLifecycleMethod(
      klass, @selector(tearDown), kGREYTearDownRunKey,
      ^(XCTestCase *testCase) {
        [testCase saveXCUITestRelatedScreenshot];
        [testCase grey_sendNotification:kGREYXCTestCaseInstanceWillTearDown];
        [XCTestCase grey_checkAndInvokeHostApplicationCrashHandler];
      },
      nil);
}

/**
 * Swizzles -[tearDownWithCompletionHandler:] on |klass| using a block-based implementation.
 *
 * Every class is hooked directly because tests are not expected to call
 * `[super tearDownWithCompletionHandler:]`. The run key guards against nested hooks when a
 * subclass calls super.
 */
static void SwizzleTearDownWithCompletionHandler(Class klass) {
  SEL selector = @selector(tearDownWithCompletionHandler:);
  Method method = class_getInstanceMethod(klass, selector);
  if (!method) {
    return;
  }
  IMP originalIMP = method_getImplementation(method);
  const char *types = method_getTypeEncoding(method);
  IMP hookIMP = imp_implementationWithBlock(^(XCTestCase *testCase,
                                              void (^completion)(NSError *error)) {
    if (!objc_getAssociatedObject(testCase, kGREYTearDownWithCompletionRunKey)) {
      objc_setAssociatedObject(testCase, kGREYTearDownWithCompletionRunKey, @(YES),
                               OBJC_ASSOCIATION_RETAIN);
      __weak __typeof__(testCase) weakSelf = testCase;
      void (^customCompletion)(NSError *) = ^(NSError *error) {
        __typeof__(testCase) strongSelf = weakSelf;
        GREYFatalAssertWithMessage(strongSelf, @"The test case should not have been deallocated.");
        completion(error);
        [strongSelf grey_sendNotification:kGREYXCTestCaseInstanceDidTearDown];
        objc_setAssociatedObject(strongSelf, kGREYTearDownWithCompletionRunKey, nil,
                                 OBJC_ASSOCIATION_RETAIN);
      };

      ((void (*)(id, SEL, void (^)(NSError *)))originalIMP)(testCase, selector, customCompletion);
    } else {
      ((void (*)(id, SEL, void (^)(NSError *)))originalIMP)(testCase, selector, completion);
    }
  });
  if (!class_addMethod(klass, selector, hookIMP, types)) {
    method_setImplementation(method, hookIMP);
  }
}

@implementation XCTestCase (GREYTest)

+ (void)load {
  // Extra check added in case an app might be built on Xcode 12, but running on a lower Xcode.
  GREYSwizzler *swizzler = [[GREYSwizzler alloc] init];
  BOOL swizzleSuccess = [swizzler swizzleClass:self
                         replaceInstanceMethod:@selector(invokeTest)
                                    withMethod:@selector(grey_invokeTest)];
  GREYFatalAssertWithMessage(swizzleSuccess, @"Cannot swizzle XCTestCase::invokeTest");

  SEL recordFailureSelector = @selector(recordIssue:);
  SEL swizzledRecordFailureSelector = @selector(grey_recordIssue:);
  swizzleSuccess = [swizzler swizzleClass:self
                    replaceInstanceMethod:recordFailureSelector
                               withMethod:swizzledRecordFailureSelector];
  GREYFatalAssertWithMessage(swizzleSuccess, @"Cannot swizzle XCTestCase::%@",
                             NSStringFromSelector(recordFailureSelector));
  gExecutingTestCaseStack = [[NSMutableArray alloc] init];
}

+ (void)grey_setHostApplicationCrashHandler:(nullable void (^)(void))hostApplicationCrashHandler {
  GREYFatalAssertWithMessage([NSThread isMainThread],
                             @"You must set the crash handler on main thread.");
  CheckUnhandledHostApplicationCrashWithHandler(^{
    GREYLog(
        @"WARNING: The crash handler is overridden right after the crash of app-under-test. This "
        @"may cause the crash being handled in an unexpected way.");
    return NO;
  });
  gHostApplicationCrashHandler = hostApplicationCrashHandler;
}

+ (void)grey_checkAndInvokeHostApplicationCrashHandler {
  CheckUnhandledHostApplicationCrashWithHandler(^{
    // Retain a local strong copy so self-clearing handlers cannot deallocate the active block.
    void (^crashHandler)(void) = gHostApplicationCrashHandler;
    if (crashHandler) {
      crashHandler();
    }
    return YES;
  });
}

+ (XCTestCase *)grey_currentTestCase {
  return [gExecutingTestCaseStack lastObject];
}

+ (NSUInteger)grey_recordedIssueCount {
  return gRecordedIssueCount;
}

+ (void)grey_performWithoutRecordIssueInterruption:(void (^)(void))block {
  gSuppressRecordIssueInterruptionDepth++;
  @try {
    block();
  } @finally {
    gSuppressRecordIssueInterruptionDepth--;
  }
}

- (void)grey_recordIssue:(XCTIssue *)issue {
  gRecordedIssueCount++;
  [self grey_setStatus:kGREYXCTestCaseStatusFailed];
  BOOL originalContinueAfterFailure = self.continueAfterFailure;
  BOOL suppressInterruption =
      gSuppressRecordIssueInterruptionDepth > 0 && !originalContinueAfterFailure;
  if (suppressInterruption) {
    self.continueAfterFailure = YES;
  }
  @try {
    INVOKE_ORIGINAL_IMP1(void, @selector(grey_recordIssue:), issue);
  } @finally {
    if (suppressInterruption) {
      self.continueAfterFailure = originalContinueAfterFailure;
    }
  }
}

- (NSString *)grey_testMethodName {
  // XCTest.name is represented as "-[<testClassName> <testMethodName>]"
  NSCharacterSet *charsetToStrip =
      [NSMutableCharacterSet characterSetWithCharactersInString:@"-[]"];

  // Resulting string after stripping: <testClassName> <testMethodName>
  NSString *strippedName = [self.name stringByTrimmingCharactersInSet:charsetToStrip];
  // Split string by whitespace.
  NSArray<NSString *> *testClassAndTestMethods =
      [strippedName componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];

  // Test method name will be 2nd item in the array.
  if (testClassAndTestMethods.count <= 1) {
    return nil;
  } else {
    return [testClassAndTestMethods objectAtIndex:1];
  }
}

- (NSString *)grey_testClassName {
  return NSStringFromClass([self class]);
}

- (GREYXCTestCaseStatus)grey_status {
  id status = objc_getAssociatedObject(self, @selector(grey_status));
  return (GREYXCTestCaseStatus)[status unsignedIntegerValue];
}

- (void)grey_markAsFailedAtLine:(NSUInteger)line
                         inFile:(NSString *)file
                    description:(NSString *)description {
  // If the test fails outside of the main thread in a nested runloop, it will not be interrupted
  // until it's back in the outer most runloop. _XCTFailureHandler will mark the test as failed
  // and interrupt the runloop.
  _XCTFailureHandler(self, NO, file.UTF8String, line, @"Immediately halt execution of testcase",
                     @"%@", description);
}

#pragma mark - Private

- (BOOL)grey_isSwizzled {
  return [objc_getAssociatedObject([self class], @selector(grey_isSwizzled)) boolValue];
}

- (void)grey_markSwizzled {
  objc_setAssociatedObject([self class], @selector(grey_isSwizzled), @(YES),
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)grey_invokeTest {
  self.continueAfterFailure = YES;
  @autoreleasepool {
    if (![self grey_isSwizzled]) {
      Class selfClass = [self class];
      SwizzleSetUp(selfClass);
      SwizzleTearDown(selfClass);
      SwizzleTearDownWithCompletionHandler(selfClass);
      [self grey_markSwizzled];
    }

    // Change invocation type to GREYTestCaseInvocation to set grey_status to failed if the test
    // method throws an exception. This ensure grey_status is accurate in the test case teardown.
    Class originalInvocationClass = nil;
    if (@available(iOS 15.0, *)) {
      // Pointer authentication will be enforced and cause a crash here, and this will be handled
      // by recordIssue: on latest runtimes.
    } else {
      originalInvocationClass = object_setClass(self.invocation, [GREYTestCaseInvocation class]);
    }

    @try {
      [gExecutingTestCaseStack addObject:self];
      [self grey_setStatus:kGREYXCTestCaseStatusUnknown];
      INVOKE_ORIGINAL_IMP(void, @selector(grey_invokeTest));

      // The test may have been marked as failed if a failure was recorded with the
      // recordFailureWithDescription:... method. In this case, we can't consider the test has
      // passed.
      if ([self grey_status] != kGREYXCTestCaseStatusFailed) {
        [self grey_setStatus:kGREYXCTestCaseStatusPassed];
      }
    } @catch (NSException *exception) {
      [self grey_setStatus:kGREYXCTestCaseStatusFailed];
      @throw;  // NOLINT
    } @finally {
      switch ([self grey_status]) {
        case kGREYXCTestCaseStatusFailed:
          [self grey_sendNotification:kGREYXCTestCaseInstanceDidFail];
          break;
        case kGREYXCTestCaseStatusPassed:
          [self grey_sendNotification:kGREYXCTestCaseInstanceDidPass];
          break;
        case kGREYXCTestCaseStatusUnknown:
          self.continueAfterFailure = YES;
          [self grey_recordFailure:@__FILE__
                              line:__LINE__
                       description:@"Test has finished with unknown status."];
          break;
      }
      // Reset to the original class on iOS 14 and prior.
      if (originalInvocationClass != nil) {
        object_setClass(self.invocation, originalInvocationClass);
      }
      [self grey_sendNotification:kGREYXCTestCaseInstanceDidFinish];
      // We only reset the current test case after all possible notifications have been sent.
      [gExecutingTestCaseStack removeLastObject];
    }
  }
}

/**
 * Saves an XCUITest screenshot when there's an XCTest failure. Will not be hit if it's just an
 * EarlGrey failure. The image is saved at a separate location (since the exception is null) and
 * will not overwrite an EarlGrey screenshot.
 */
- (void)saveXCUITestRelatedScreenshot {
  // XCTestRun failureCount will not change if there is an EarlGrey failure but only if an XCUITest
  // failure happens. In this case, add a test-side screenshot.
  if (self.testRun.failureCount > gFailureCount) {
    XCUIApplication *application = [[XCUIApplication alloc] init];
    if (application.state == XCUIApplicationStateRunningForeground) {
      XCUIScreenshot *screenshot = [XCUIScreen mainScreen].screenshot;
      UIImage *screenshotImage = screenshot.image;
      if (!screenshotImage) {
        GREYLog(@"Failed to capture test-side screenshot at failure.");
        return;
      }
      NSString *screenshotDir = [GREYFailureScreenshotSaver failureScreenshotPathForException:nil];
      NSDictionary<NSString *, UIImage *> *screenshotDict =
          @{kGREYTestScreenshotAtFailure : screenshotImage};
      GREYFailureScreenshots *screenshotPaths =
          [GREYFailureScreenshotSaver saveFailureScreenshotsInDictionary:screenshotDict
                                                             toDirectory:screenshotDir];
      GREYLog(@"Screenshot Saved: %@ : %@", kGREYTestScreenshotAtFailure,
              screenshotPaths[kGREYTestScreenshotAtFailure]);
    }
  }
}

/**
 * Posts a notification with the specified @c notificationName using the default
 * NSNotificationCenter and with the @c userInfo containing the current test case.
 *
 * @param notificationName Name of the notification to be posted.
 */
- (void)grey_sendNotification:(NSString *)notificationName {
  NSDictionary<NSString *, id> *userInfo = @{kGREYXCTestCaseNotificationKey : self};
  [[NSNotificationCenter defaultCenter] postNotificationName:notificationName
                                                      object:self
                                                    userInfo:userInfo];
}

#pragma mark - Package Internal

- (void)grey_setStatus:(GREYXCTestCaseStatus)status {
  objc_setAssociatedObject(self, @selector(grey_status), @(status),
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/**
 * Calls the XCTest record methods for recording a failure in the execution of a test.
 *
 * @param filePath    Name of the file which contains the failure.
 * @param line        Line number in the @c filePath where the failure occurred.
 * @param description Full description of the failure. Utilized as compactDescription in iOS 14+.
 */
- (void)grey_recordFailure:(NSString *)filePath
                      line:(NSUInteger)line
               description:(NSString *)description {
  XCTSourceCodeLocation *location =
      [[XCTSourceCodeLocation alloc] initWithFilePath:filePath lineNumber:(NSInteger)line];
  XCTSourceCodeContext *context = [[XCTSourceCodeContext alloc] initWithLocation:location];
  XCTIssue *issue = [[XCTIssue alloc] initWithType:XCTIssueTypeUncaughtException
                                compactDescription:description
                               detailedDescription:nil
                                 sourceCodeContext:context
                                   associatedError:nil
                                       attachments:@[]];
  [self recordIssue:issue];
}

@end

static void CheckUnhandledHostApplicationCrashWithHandler(BOOL (^handler)(void)) {
  GREYFatalAssertWithMessage([NSThread isMainThread],
                             @"Application crash should be checked on main thread.");
  GREYTestApplicationDistantObject *testDistantObject =
      GREYTestApplicationDistantObject.sharedInstance;
  if (testDistantObject.hostApplicationStopped) {
    // testDistantObject.hostPort won't be 0 if testDistantObject.hostApplicationStopped is true.
    uint16_t currentHostPort = testDistantObject.hostPort;
    if (currentHostPort != gHostApplicationPortForLastCrash) {
      // Pre-update before invoking handler() to prevent infinite recursion on re-entrant checks.
      uint16_t previousHostPort = gHostApplicationPortForLastCrash;
      gHostApplicationPortForLastCrash = currentHostPort;
      if (!handler()) {
        gHostApplicationPortForLastCrash = previousHostPort;
      }
    }
  }
}
