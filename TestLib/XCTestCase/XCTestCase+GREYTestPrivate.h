//
// Copyright 2026 Google Inc.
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

#import <XCTest/XCTest.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * Private category on @c XCTestCase for internal EarlGrey test lifecycle helpers.
 */
@interface XCTestCase (GREYTestPrivate)

/**
 * Checks once per crash if the host application has crashed, marks the crash as handled even when
 * no crash handler is registered, and invokes the registered crash handler if one exists. Must be
 * called on the main thread.
 */
+ (void)grey_checkAndInvokeHostApplicationCrashHandler;

/**
 * @return The total number of issues recorded on @c XCTestCase instances on the current thread.
 */
+ (NSUInteger)grey_recordedIssueCount;

/**
 * Executes @c block while ensuring @c continueAfterFailure = @c NO does not abort execution inside
 * swizzled @c XCTestCase issue-recording methods on the current thread.
 */
+ (void)grey_performWithoutRecordIssueInterruption:(void (^)(void))block;

@end

NS_ASSUME_NONNULL_END
