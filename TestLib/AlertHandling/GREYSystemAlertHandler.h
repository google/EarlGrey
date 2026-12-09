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

#import <Foundation/Foundation.h>

#import "XCTestCase+GREYSystemAlertHandler.h"

NS_ASSUME_NONNULL_BEGIN

/**
 * Handles interacting with and dismissing iOS system alerts independently of XCTestCase.
 */
@interface GREYSystemAlertHandler : NSObject

/**
 * @return The shared singleton instance of @c GREYSystemAlertHandler.
 */
+ (instancetype)sharedHandler;

- (instancetype)init NS_UNAVAILABLE;

#if TARGET_OS_IOS
/**
 * @return An NSString denoting the text contained within the System Alert.
 *
 * @param[out] error Error that will be populated on failure if no System Alert shows up. The
 *                   return value will be @c NULL on error regardless if the error is passed in.
 */
- (nullable NSString *)systemAlertTextWithError:(NSError *_Nullable *_Nullable)error;

/**
 * @return The GREYSystemAlertType of the alert being displayed. Will wait for any springboard
 *         animations to completed before the alert is displayed.
 *
 * @throws NSInternalInconsistencyException if the alert doesn't appear.
 */
- (GREYSystemAlertType)systemAlertType;

/**
 * Similar to the default interruption handler provided by XCUITest. Will automatically accept
 * any System Alert that is brought up in the provided @c application by allowing it before
 * proceeding to the next statement.
 *
 * @param[out] error Error that will be populated on failure. If @c NULL, the test
 *                   failure will be reported.
 *
 * @return @c YES if the alert is dismissed correctly, @c NO otherwise.
 *
 * @throws GREYFrameworkException if the alert dismissal fails and @c error is @c NULL.
 */
- (BOOL)acceptSystemDialogWithError:(NSError *_Nullable *_Nullable)error NS_SWIFT_NOTHROW;

/**
 * Denies all System Alerts by clicking on the button with <b>"Don't Allow"</b> as its label.
 * In case the denial button is something else, please use the
 * @c tapSystemDialogButtonWithText:error: method.
 *
 * @param[out] error Error that will be populated on failure. If @c NULL, the test
 *                   failure will be reported.
 *
 * @return @c YES if the alert is dismissed correctly, @c NO otherwise.
 */
- (BOOL)denySystemDialogWithError:(NSError *_Nullable *_Nullable)error NS_SWIFT_NOTHROW;

/**
 * Taps on a System Alert Button based on the button's text.
 *
 * @param text       The text contained in the title of the system alert button to be tapped on.
 * @param[out] error Error that will be populated on failure. If @c NULL, the test
 *                   failure will be reported.
 *
 * @return @c YES if the alert is dismissed correctly, @c NO otherwise.
 *
 * @throws NSInternalInconsistencyException if the alert being dismissed is a background location
 *         alert after a location alert has already been handled.
 */
- (BOOL)tapSystemDialogButtonWithText:(NSString *)text
                                error:(NSError *_Nullable *_Nullable)error NS_SWIFT_NOTHROW;

/**
 * Types in a textfield in a System Alert.
 *
 * @param textToType      The text to be typed in the textfield.
 * @param placeholderText The text displayed in the textfield to be typed in.
 * @param[out] error      Error that will be populated on failure. If @c NULL, the test
 *                        failure will be reported.
 *
 * @return @c YES if the alert is dismissed correctly, @c NO otherwise.
 */
- (BOOL)typeSystemAlertText:(nullable NSString *)textToType
         forPlaceholderText:(nullable NSString *)placeholderText
                      error:(NSError *_Nullable *_Nullable)error NS_SWIFT_NOTHROW;

/**
 * @return Waits until an alert is visible or not based on the passed in BOOL value, or until
 *         a specified period has passed.
 *
 * @param visible BOOL specifying whether the API should check if an alert is visible or not.
 * @param seconds CFTimeInterval specifying the longest period in seconds to wait for. Please
 *                use "kSystemAlertVisibilityTimeout" for its default value, and only use a custom
 *                value shorter than "kSystemAlertVisibilityTimeout" when system alerts are very
 *                unlikely to appear in your tests.
 * @note Uses the same check as EarlGrey's grey_systemAlertViewShown.
 */
- (BOOL)waitForAlertVisibility:(BOOL)visible withTimeout:(CFTimeInterval)seconds;
#endif  // TARGET_OS_IOS

@end

NS_ASSUME_NONNULL_END
