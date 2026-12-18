//
// Copyright 2018 Google Inc.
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

import XCTest
/// An extension of XCTestCase to set up the test host.
extension XCTestCase {
  /// A variable to point to the GREYHostApplicationDistantObject since casts in Swift fail on
  /// proxy types. Hence we have to perform an unsafeBitCast.
  fileprivate var host: SwiftTestsHost {
    return unsafeBitCast(
      GREYHostApplicationDistantObject.sharedInstance,
      to: SwiftTestsHost.self)
  }
}

// Singleton to launch the app only once.
class Application: NSObject {
  static let sharedApplication = {
    return Application()
  }()
  override init() {
    XCUIApplication().launch()
  }
}

class SwiftTests: XCTestCase {
  private var shouldRestorePortrait = false

  override func setUp() {
    super.setUp()
    EarlGrey.setHostApplicationCrashHandler {
      XCUIApplication().launch()
    }
    _ = Application.sharedApplication
  }

  override func tearDown() {
    if shouldRestorePortrait {
      shouldRestorePortrait = false
      try? EarlGrey.rotateDevice(to: .portrait)
    }
    GREYConfiguration.shared.reset()
    host.resetNavigationStack()
    super.tearDown()
  }

  func testOpeningView() {
    openTestView(named: "Basic Views")
    EarlGrey.selectElement(with: grey_text("Tab 2"))
      .assert(grey_sufficientlyVisible())
  }

  func testRotation() {
    XCTAssertNoThrow(try EarlGrey.rotateDevice(to: .landscapeLeft))
    XCTAssertNoThrow(try EarlGrey.rotateDevice(to: .portrait))
  }

  func testRotationAsync() async throws {
    shouldRestorePortrait = true
    try await EarlGrey.rotateInterface(to: .landscapeLeft)
    XCTAssertEqual(GREYRemoteClassInApp(UIDevice.self).current.orientation, .landscapeRight)
    try await EarlGrey.rotateInterface(to: .portrait)
    XCTAssertEqual(GREYRemoteClassInApp(UIDevice.self).current.orientation, .portrait)
  }

  func testRotationAsyncError() async throws {
    do {
      try await EarlGrey.rotateInterface(to: .unknown)
      XCTFail("Expected rotateInterface(to:) to throw for unknown orientation")
    } catch let error as NSError {
      XCTAssertFalse(error.isProxy())
      XCTAssertTrue(error is GREYError)
      XCTAssertEqual(error.domain, kGREYSyntheticEventInjectionErrorDomain)
      XCTAssertEqual(
        error.code, GREYSyntheticEventInjectionErrorCode.orientationChangeFailedErrorCode.rawValue)
    }
  }

  func testTyping() {
    openTestView(named: "Basic Views")
    EarlGrey.selectElement(with: grey_text("Tab 2"))
      .perform(grey_tap())
    let matcher: GREYMatcher! = grey_accessibilityID("foo")
    let action: GREYAction! = grey_typeText("Sample Swift Test")
    let assertionMatcher = grey_text("Sample Swift Test")
    EarlGrey.selectElement(with: matcher)
      .perform(action)
      .assert(assertionMatcher)
  }

  /// Verifies that EarlGrey interactions run in async test.
  func testTypingAsync() async throws {
    try await openTestView(named: "Basic Views")
    try await EarlGrey.selectElement(with: grey_text("Tab 2")).perform(grey_tap())
    let matcher: GREYMatcher! = grey_accessibilityID("foo")
    let action: GREYAction! = grey_typeText("Sample Swift Test")
    let assertionMatcher = grey_text("Sample Swift Test")
    try await EarlGrey.selectElement(with: matcher).perform(action).assert(assertionMatcher)
  }

  /// Verifies that GREYInteraction.assert(_:) with a GREYAssertion runs in an async test.
  func testAssertWithAssertionAsync() async throws {
    var asserted = false
    let assertion = try XCTUnwrap(
      GREYAssertionBlock(name: "AsyncAssertion") { element, _ in
        asserted = true
        return element != nil
      })
    try await EarlGrey.selectElement(with: GREYKeyWindow()).assert(assertion)
    XCTAssertTrue(asserted)
  }

  /// Verifies that GREYInteraction.assert(_:) with a failing GREYAssertion throws in an async test.
  func testAssertWithAssertionAsyncError() async throws {
    let assertion = try XCTUnwrap(
      GREYAssertionBlock(name: "FailingAsyncAssertion") { _, _ in
        return false
      })
    do {
      try await EarlGrey.selectElement(with: GREYKeyWindow()).assert(assertion)
      XCTFail("Expected assert(_:) to throw when assertion fails")
    } catch let error as NSError {
      XCTAssertEqual(error.domain, kGREYInteractionErrorDomain)
    }
  }

  func testFastTyping() {
    openTestView(named: "Typing Views")
    #if swift(>=4.2)
      let beginEditingRecorder = host.makeTextFieldNotificationRecorder(
        for: UITextField.textDidBeginEditingNotification)
      let didChangeRecorder = host.makeTextFieldNotificationRecorder(
        for: UITextField.textDidChangeNotification)
      let didEndEditingRecorder = host.makeTextFieldNotificationRecorder(
        for: UITextField.textDidEndEditingNotification)
    #else
      let beginEditingRecorder = host.makeTextFieldNotificationRecorder(
        for: .UITextFieldTextDidBeginEditing)
      let didChangeRecorder = host.makeTextFieldNotificationRecorder(
        for: .UITextFieldTextDidChange)
      let didEndEditingRecorder = host.makeTextFieldNotificationRecorder(
        for: .UITextFieldTextDidEndEditing)
    #endif
    let editingDidBeginRecorderAction =
      host.makeTextFieldEditingEventRecorder(for: .editingDidBegin)
    let editingChangedRecorderAction =
      host.makeTextFieldEditingEventRecorder(for: .editingChanged)
    let editingDidEndOnExitRecorderAction =
      host.makeTextFieldEditingEventRecorder(for: .editingDidEndOnExit)
    let editingDidEndRecorderAction =
      host.makeTextFieldEditingEventRecorder(for: .editingDidEnd)
    EarlGrey.selectElement(with: grey_accessibilityID("TypingTextField"))
      .perform(editingDidBeginRecorderAction)
      .perform(editingChangedRecorderAction)
      .perform(editingDidEndOnExitRecorderAction)
      .perform(editingDidEndRecorderAction)
      .perform(grey_replaceText("Sample Swift Test"))
      .assert(grey_text("Sample Swift Test"))
    GREYAssertTrue(
      beginEditingRecorder.wasNotificationReceived,
      "Text field begin editing notification was not received.")
    GREYAssertTrue(
      didChangeRecorder.wasNotificationReceived,
      "Text field did change notification was not received.")
    GREYAssertTrue(
      didEndEditingRecorder.wasNotificationReceived,
      "Text field did end editing notification was not received.")
    GREYAssertTrue(
      editingDidBeginRecorderAction.wasEventReceived,
      "Text field did begin editing event was not received.")
    GREYAssertTrue(
      editingChangedRecorderAction.wasEventReceived,
      "Text field editing changed event was not received.")
    GREYAssertTrue(
      editingDidEndOnExitRecorderAction.wasEventReceived,
      "Text field editing did end on exit event was not received.")
    GREYAssertTrue(
      editingDidEndRecorderAction.wasEventReceived,
      "Text field editing did end event was not received.")
  }

  func testTypingWithDeletion() {
    openTestView(named: "Typing Views")
    EarlGrey.selectElement(with: grey_accessibilityID("TypingTextField"))
      .perform(grey_typeText("Fooo\u{8}B\u{8}Bar"))
      .assert(grey_text("FooBar"))
  }

  func testButtonPressWithGREYAllOf() {
    openTestView(named: "Basic Views")
    EarlGrey.selectElement(with: grey_text("Tab 2")).perform(grey_tap())
    let matcher = grey_allOf([grey_text("Long Press"), grey_sufficientlyVisible()])
    EarlGrey.selectElement(with: matcher).perform(grey_longPressWithDuration(1.1))
      .assert(grey_notVisible())
  }

  func testPossibleOpeningViews() {
    openTestView(named: "Alert Views")
    let matcher = grey_anyOf([
      grey_text("FooText"),
      grey_text("Simple Alert"),
      grey_buttonTitle("BarTitle"),
    ])
    EarlGrey.selectElement(with: matcher).perform(grey_tap())
    EarlGrey.selectElement(with: grey_text("Flee"))
      .assert(grey_sufficientlyVisible())
      .perform(grey_tap())
  }

  func testSwiftCustomMatcher() {
    // Verify description in custom matcher isn't nil.
    // unexpectedly found nil while unwrapping an Optional value
    EarlGrey.selectElement(
      with: grey_allOf([
        host.makeFirstElementMatcher(),
        grey_text("FooText"),
      ])
    ).assert(grey_nil())
  }

  func testInteractionWithALabelWithParentHidden() {
    openTestView(named: "Basic Views")
    let checkHiddenAction = host.makeCheckHiddenAction()
    EarlGrey.selectElement(with: grey_text("Tab 2")).perform(grey_tap())
    EarlGrey.selectElement(with: GREYAccessibilityLabel("tab2Container"))
      .perform(checkHiddenAction).assert(grey_sufficientlyVisible())
    var error: NSError?
    EarlGrey.selectElement(with: grey_text("Non Existent Element"))
      .perform(grey_tap(), error: &error)
    if let errorVal = error {
      GREYAssertEqual(errorVal.domain, kGREYInteractionErrorDomain, "Element Not Found Error")
    }
  }

  func testChangingDatePickerToAFutureDate() {
    openTestView(named: "Picker Views")
    // Have an arbitrary date created
    let dateFormatter = DateFormatter()
    dateFormatter.dateStyle = .medium
    let date = Date(timeIntervalSinceReferenceDate: 118800)
    dateFormatter.locale = Locale(identifier: "en_US")
    EarlGrey.selectElement(with: grey_text("Date")).perform(grey_tap())
    EarlGrey.selectElement(with: grey_accessibilityID("DatePickerId"))
      .perform(grey_setDate(date))
    EarlGrey.selectElement(with: grey_accessibilityID("DatePickerId"))
      .assert(grey_datePickerValue(date))
  }

  func testStepperActionWithCondition() {
    openTestView(named: "Basic Views")
    var stepperValue = 51.0
    // Without the parameter using the value of the wait action, a warning should be seen.
    _ = GREYCondition(name: "conditionWithAction") {
      stepperValue += 1
      EarlGrey.selectElement(with: grey_kindOfClass(UIStepper.self))
        .perform(grey_setStepperValue(stepperValue))
      return stepperValue == 55
    }.wait(withTimeout: 15.0)
    EarlGrey.selectElement(with: grey_kindOfClass(UIStepper.self))
      .assert(grey_stepperValue(55))
  }

  func testSystemAlertTappingAPI() {
    EarlGrey.selectElement(with: grey_text("Basic Views"))
      .perform(grey_tap())
    var denyError: NSError?
    XCTAssertFalse(grey_denySystemDialogWithError(&denyError))
    XCTAssertNotNil(denyError)

    var acceptError: NSError?
    XCTAssertFalse(grey_acceptSystemDialogWithError(&acceptError))
    XCTAssertNotNil(acceptError)

    var typingError: NSError?
    XCTAssertFalse(
      grey_typeSystemAlertText(
        "foo",
        forPlaceholderText: "bar",
        error: &typingError))
    XCTAssertNotNil(acceptError)
  }

  func testFetchRemoteObjCClass() {
    let remoteView = GREYRemoteClassInApp(UIView.self).init()
    XCTAssertTrue(remoteView.description.contains("UIView"))
    XCTAssertEqual(String(describing: type(of: remoteView)), "EDOObject")
  }

  func testFetchRemoteSwiftClass() {
    let remoteClass = GREYRemoteClassInApp(EarlGreyCompatibleSwiftClass.self)
    var result = remoteClass.myClassMethod(returnValue: 1)
    XCTAssertEqual(result, 1)

    let remoteInstance = remoteClass.init(instanceMethodReturnValue: 2)
    result = remoteInstance.myInstanceMethod()
    XCTAssertEqual(result, 2)

    XCTAssertTrue(remoteInstance.description.contains("EarlGreyCompatibleSwiftClass"))
    XCTAssertEqual(String(describing: type(of: remoteInstance)), "EDOObject")
  }

  func testConfigurationChangeWithOngoingAnimation() {
    EarlGrey.selectElement(with: grey_text("Network Test"))
      .perform(grey_tap())
    EarlGrey.selectElement(with: grey_text("Infinite Request"))
      .perform(grey_tap())
    GREYConfiguration.shared.setValue(
      NSNumber(value: GREYAppState.pendingNetworkRequest.rawValue),
      forConfigKey: GREYConfigKey.ignoreAppStates)
    EarlGrey.selectElement(with: GREYKeyWindow())
      .assert(grey_notNil())
  }

  func testShake() throws {
    openTestView(named: "Rotated Views")
    try EarlGrey.shakeDevice()
    EarlGrey.selectElement(with: grey_accessibilityID("lastTapped"))
      .assert(grey_text("Device Was Shaken"))
  }

  func testShakeAsync() async throws {
    try await openTestView(named: "Rotated Views")
    try await EarlGrey.shakeDevice()
    try await EarlGrey.selectElement(with: grey_accessibilityID("lastTapped"))
      .assert(grey_text("Device Was Shaken"))
  }

  func testShakeAsyncTimeout() async throws {
    try await openTestView(named: "Network Test")
    GREYConfiguration.shared.setValue(
      NSNumber(value: GREYAppState.pendingNetworkRequest.rawValue),
      forConfigKey: GREYConfigKey.ignoreAppStates)
    try await EarlGrey.selectElement(with: grey_text("Infinite Request")).perform(grey_tap())
    GREYConfiguration.shared.setValue(0, forConfigKey: GREYConfigKey.ignoreAppStates)
    GREYConfiguration.shared.setValue(0.1, forConfigKey: GREYConfigKey.interactionTimeoutDuration)
    do {
      try await EarlGrey.shakeDevice()
      XCTFail("Expected shakeDevice() to throw on timeout")
    } catch let error as NSError {
      XCTAssertFalse(error.isProxy())
      XCTAssertTrue(error is GREYError)
      XCTAssertEqual(error.domain, kGREYUIThreadExecutorErrorDomain)
      XCTAssertEqual(error.code, GREYUIThreadExecutorErrorCode.timeoutErrorCode.rawValue)
    }
  }

  func testDismissKeyboard() throws {
    openTestView(named: "Typing Views")
    EarlGrey.selectElement(with: grey_accessibilityID("TypingTextField"))
      .perform(grey_tap())
    // Ensure the keyboard button for the character e is visible.
    EarlGrey.selectElement(with: GREYAccessibilityLabel("E"))
      .assert(grey_sufficientlyVisible())
    EarlGrey.selectElement(with: grey_accessibilityID("TypingTextField"))
      .perform(grey_typeText("Foo Bar"))

    try EarlGrey.dismissKeyboard()

    EarlGrey.selectElement(with: GREYAccessibilityLabel("E"))
      .assert(grey_notVisible())
    EarlGrey.selectElement(with: grey_accessibilityID("TypingTextField"))
      .assert(grey_text("Foo Bar"))
  }

  func testDismissKeyboardAsync() async throws {
    try await openTestView(named: "Typing Views")
    try await EarlGrey.selectElement(with: grey_accessibilityID("TypingTextField"))
      .perform(grey_tap())
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("E"))
      .assert(grey_sufficientlyVisible())
    try await EarlGrey.selectElement(with: grey_accessibilityID("TypingTextField"))
      .perform(grey_typeText("Foo Bar"))
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("e"))
      .assert(grey_sufficientlyVisible())

    try await EarlGrey.dismissKeyboard()

    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("e"))
      .assert(grey_notVisible())
    let isShown = try await EarlGrey.isKeyboardShown()
    XCTAssertFalse(isShown)
    try await EarlGrey.selectElement(with: grey_accessibilityID("TypingTextField"))
      .assert(grey_text("Foo Bar"))
  }

  func testDismissKeyboardAsyncError() async throws {
    try await openTestView(named: "Typing Views")
    do {
      try await EarlGrey.dismissKeyboard()
      XCTFail("Expected dismissKeyboard() to throw when keyboard is not shown")
    } catch let error as NSError {
      XCTAssertFalse(error.isProxy())
      XCTAssertTrue(error is GREYError)
      XCTAssertEqual(error.domain, kGREYKeyboardDismissalErrorDomain)
      XCTAssertEqual(error.code, GREYKeyboardDismissalErrorCode.failedErrorCode.rawValue)
      XCTAssertTrue(error.localizedDescription.contains("Failed to dismiss keyboard:"))
    }
  }

  func testIsKeyboardShownAsync() async throws {
    try await openTestView(named: "Typing Views")
    let shownBeforeTap = try await EarlGrey.isKeyboardShown()
    XCTAssertFalse(shownBeforeTap)

    try await EarlGrey.selectElement(with: grey_accessibilityID("TypingTextField"))
      .perform(grey_tap())
    let shownAfterTap = try await EarlGrey.isKeyboardShown()
    XCTAssertTrue(shownAfterTap)

    try await EarlGrey.dismissKeyboard()
    let shownAfterDismiss = try await EarlGrey.isKeyboardShown()
    XCTAssertFalse(shownAfterDismiss)
  }

  func testIsKeyboardShownAsyncTimeout() async throws {
    try await openTestView(named: "Network Test")
    GREYConfiguration.shared.setValue(
      NSNumber(value: GREYAppState.pendingNetworkRequest.rawValue),
      forConfigKey: GREYConfigKey.ignoreAppStates)
    try await EarlGrey.selectElement(with: grey_text("Infinite Request")).perform(grey_tap())
    GREYConfiguration.shared.setValue(0, forConfigKey: GREYConfigKey.ignoreAppStates)
    GREYConfiguration.shared.setValue(0.1, forConfigKey: GREYConfigKey.interactionTimeoutDuration)
    do {
      _ = try await EarlGrey.isKeyboardShown()
      XCTFail("Expected isKeyboardShown() to throw on timeout")
    } catch let error as NSError {
      XCTAssertFalse(error.isProxy())
      XCTAssertTrue(error is GREYError)
      XCTAssertEqual(error.domain, kGREYInteractionErrorDomain)
      XCTAssertEqual(error.code, GREYInteractionErrorCode.greyInteractionTimeoutErrorCode.rawValue)
    }
  }

  func testFulfillExpectationInCallback() throws {
    let expectation = self.expectation(description: "Test Expectation")
    let callback = {
      expectation.fulfill()
    }
    host.invoke(remoteClosure: callback, delay: 1)
    self.waitForExpectations(timeout: 2)
  }

  /// Verifies the wait for the app to idle.
  func testWaitingForTheAppToIdle() {
    openTestView(named: "Animations")
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    GREYWaitForAppToIdle()
    GREYConfiguration.shared.setValue(false, forConfigKey: GREYConfigKey.synchronizationEnabled)
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Paused"))
  }

  /// Verifies the wait for the app to idle within a timeout.
  func testWaitingForTheAppToIdleWithATimeout() {
    openTestView(named: "Animations")
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    GREYWaitForAppToIdle(3)
    GREYConfiguration.shared.setValue(false, forConfigKey: GREYConfigKey.synchronizationEnabled)
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Paused"))
  }

  func testWaitingForTheAppToIdleWithCompletionHandler() {
    openTestView(named: "Animations")
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    let expectation = self.expectation(description: "Wait for app to idle")
    GREYWaitForAppToIdleWithCompletionHandler { error in
      XCTAssertTrue(Thread.isMainThread)
      XCTAssertNil(error)
      expectation.fulfill()
    }
    self.waitForExpectations(timeout: 5)
    GREYConfiguration.shared.setValue(false, forConfigKey: GREYConfigKey.synchronizationEnabled)
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Paused"))
  }

  func testWaitingForTheAppToIdleWithCompletionHandlerTimeout() {
    openTestView(named: "Animations")
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    GREYConfiguration.shared.setValue(
      0.5, forConfigKey: GREYConfigKey.interactionTimeoutDuration)
    let expectation = self.expectation(description: "Wait for app to idle timeout")
    GREYWaitForAppToIdleWithCompletionHandler { error in
      XCTAssertTrue(Thread.isMainThread)
      XCTAssertTrue(error is GREYError)
      let nsError = error as NSError?
      XCTAssertNotNil(nsError)
      XCTAssertEqual(nsError?.domain, kGREYUIThreadExecutorErrorDomain)
      XCTAssertEqual(
        nsError?.code, GREYUIThreadExecutorErrorCode.timeoutErrorCode.rawValue)
      expectation.fulfill()
    }
    self.waitForExpectations(timeout: 5)
  }

  func testWaitingForTheAppToIdleWithTimeoutAndCompletionHandler() {
    openTestView(named: "Animations")
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    let expectation = self.expectation(description: "Wait for app to idle with timeout")
    GREYWaitForAppToIdleWithTimeoutAndCompletionHandler(3) { error in
      XCTAssertTrue(Thread.isMainThread)
      XCTAssertNil(error)
      expectation.fulfill()
    }
    self.waitForExpectations(timeout: 5)
    GREYConfiguration.shared.setValue(false, forConfigKey: GREYConfigKey.synchronizationEnabled)
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Paused"))
  }

  func testWaitingForTheAppToIdleWithTimeoutAndCompletionHandlerTimeout() {
    openTestView(named: "Animations")
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    let expectation = self.expectation(description: "Wait for app to idle with timeout error")
    GREYWaitForAppToIdleWithTimeoutAndCompletionHandler(0.5) { error in
      XCTAssertTrue(Thread.isMainThread)
      XCTAssertTrue(error is GREYError)
      let nsError = error as NSError?
      XCTAssertNotNil(nsError)
      XCTAssertEqual(nsError?.domain, kGREYUIThreadExecutorErrorDomain)
      XCTAssertEqual(
        nsError?.code, GREYUIThreadExecutorErrorCode.timeoutErrorCode.rawValue)
      expectation.fulfill()
    }
    self.waitForExpectations(timeout: 5)
  }

  func testWaitingForTheAppToIdleWithTimeoutAndCompletionHandlerException() {
    let expectation = self.expectation(description: "Wait for app to idle exception")
    GREYWaitForAppToIdleWithTimeoutAndCompletionHandler(-1) { error in
      XCTAssertTrue(Thread.isMainThread)
      XCTAssertTrue(error is GREYError)
      let nsError = error as NSError?
      XCTAssertNotNil(nsError)
      XCTAssertEqual(nsError?.domain, kGREYGenericErrorDomain)
      XCTAssertEqual(nsError?.code, kGREYGenericErrorCode)
      expectation.fulfill()
    }
    self.waitForExpectations(timeout: 5)
  }

  func testWaitingForTheAppToIdleAsync() async throws {
    try await openTestView(named: "Animations")
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    try await GREYWaitForAppToIdle()
    GREYConfiguration.shared.setValue(false, forConfigKey: GREYConfigKey.synchronizationEnabled)
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Paused"))
  }

  func testWaitingForTheAppToIdleAsyncTimeout() async throws {
    try await openTestView(named: "Animations")
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    GREYConfiguration.shared.setValue(
      0.5, forConfigKey: GREYConfigKey.interactionTimeoutDuration)
    do {
      try await GREYWaitForAppToIdle()
      XCTFail("Expected GREYWaitForAppToIdle() to throw on timeout.")
    } catch {
      XCTAssertTrue(error is GREYError)
      let nsError = error as NSError
      XCTAssertEqual(nsError.domain, kGREYUIThreadExecutorErrorDomain)
      XCTAssertEqual(
        nsError.code, GREYUIThreadExecutorErrorCode.timeoutErrorCode.rawValue)
    }
  }

  func testWaitingForTheAppToIdleWithTimeoutAsync() async throws {
    try await openTestView(named: "Animations")
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    try await GREYWaitForAppToIdle(3)
    GREYConfiguration.shared.setValue(false, forConfigKey: GREYConfigKey.synchronizationEnabled)
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Paused"))
  }

  func testWaitingForTheAppToIdleWithTimeoutAsyncTimeout() async throws {
    try await openTestView(named: "Animations")
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationStatus"))
      .assert(grey_text("Stopped"))
    try await EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl"))
      .perform(grey_tap())
    do {
      try await GREYWaitForAppToIdle(0.5)
      XCTFail("Expected GREYWaitForAppToIdle(_:) to throw on timeout.")
    } catch {
      XCTAssertTrue(error is GREYError)
      let nsError = error as NSError
      XCTAssertEqual(nsError.domain, kGREYUIThreadExecutorErrorDomain)
      XCTAssertEqual(
        nsError.code, GREYUIThreadExecutorErrorCode.timeoutErrorCode.rawValue)
    }
  }

  /// Verifies snapshot of views are taken and EDORemoteVariable correctly holds the result.
  func testTakeSnapshot() {
    openTestView(named: "Animations")
    let image: EDORemoteVariable<UIImage> = EDORemoteVariable()
    EarlGrey.selectElement(with: GREYAccessibilityLabel("AnimationControl")).perform(
      grey_snapshot(image))
    XCTAssertNotNil(image.object, "No Screenshot taken from the app side.")
  }

  func openTestView(named name: String) {
    var error: NSError?
    EarlGrey.selectElement(with: GREYAccessibilityLabel(name))
      .perform(grey_tap(), error: &error)
    if error == nil {
      return
    }
    EarlGrey.selectElement(with: grey_kindOfClass(UITableView.self))
      .perform(grey_scrollToContentEdgeWithStartPoint(GREYContentEdge.top, 0.5, 0.5))
    let nameMatcher = grey_allOf([
      GREYAccessibilityLabel(name),
      grey_interactable(),
    ])
    EarlGrey.selectElement(with: nameMatcher)
      .usingSearch(
        action: grey_scrollInDirection(GREYDirection.down, 200),
        onElementWith: grey_kindOfClass(UITableView.self)
      )
      .perform(grey_tap())
  }

  func openTestView(named name: String) async throws {
    var shouldSearch = false
    do {
      try await EarlGrey.selectElement(with: GREYAccessibilityLabel(name)).perform(grey_tap())
    } catch {
      shouldSearch = true
    }

    if shouldSearch {
      try await EarlGrey.selectElement(with: grey_kindOfClass(UITableView.self)).perform(
        grey_scrollToContentEdgeWithStartPoint(GREYContentEdge.top, 0.5, 0.5))
      let nameMatcher = grey_allOf([
        GREYAccessibilityLabel(name),
        grey_interactable(),
      ])
      try await EarlGrey.selectElement(with: nameMatcher).usingSearch(
        action: grey_scrollInDirection(GREYDirection.down, 200),
        onElementWith: grey_kindOfClass(UITableView.self)
      ).perform(grey_tap())
    }
  }
}
