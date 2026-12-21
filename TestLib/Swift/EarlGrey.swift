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

import Foundation
/// Task-local scope flags shared between `EarlGrey.swift` and `EarlGreySwiftTesting.swift`.
@_spi(EarlGreySwiftTesting)
@available(iOS 13, *)
public enum EarlGreySwiftTestingScope {
  /// Indicates that an outer `.earlGrey` trait scope already holds the process-wide execution lock.
  @TaskLocal public static var hasTraitLock: Bool = false

  /// Indicates that the current test case is running inside an active `.earlGrey` trait scope.
  @TaskLocal public static var isActive: Bool = false
}

/// Hook implemented by `EarlGreySwiftTesting` so `EarlGreySwiftWrapper` can report missing
/// `.earlGrey` traits without linking `Testing`.
@_spi(EarlGreySwiftTesting)
@objc public protocol GREYSwiftTestingTraitChecking {
  @objc static func warnIfMissingEarlGreyTrait(file: String, line: UInt)
}

private enum EarlGreySwiftTestingBridge {
  static let checker: GREYSwiftTestingTraitChecking.Type? =
    NSClassFromString("GREYSwiftTestingTraitChecker")
    as? GREYSwiftTestingTraitChecking.Type
}

private func warnIfMissingEarlGreyTrait(file: StaticString, line: UInt) {
  EarlGreySwiftTestingBridge.checker?.warnIfMissingEarlGreyTrait(
    file: "\(file)", line: line)
}

public func GREYAssert(
  _ expression: @autoclosure () -> Bool,
  _ reason: @autoclosure () -> String = "Assert on expression Failed",
  file: StaticString = #file,
  line: UInt = #line
) {
  GREYAssert(expression(), reason(), "Expected expression to be true", file: file, line: line)
}

public func GREYAssertTrue(
  _ expression: @autoclosure () -> Bool,
  _ reason: @autoclosure () -> String = "Expression is not true",
  file: StaticString = #file,
  line: UInt = #line
) {
  GREYAssert(
    expression(), reason(), "Expected the boolean expression to be true", file: file, line: line)
}

public func GREYAssertFalse(
  _ expression: @autoclosure () -> Bool,
  _ reason: @autoclosure () -> String = "Expression is not false",
  file: StaticString = #file,
  line: UInt = #line
) {
  GREYAssert(
    !expression(), reason(), "Expected the boolean expression to be false", file: file, line: line)
}

public func GREYAssertNotNil(
  _ expression: @autoclosure () -> Any?,
  _ reason: @autoclosure () -> String = "Expression is nil",
  file: StaticString = #file,
  line: UInt = #line
) {
  GREYAssert(
    expression() != nil, reason(), "Expected expression to be not nil", file: file, line: line)
}

public func GREYAssertNil(
  _ expression: @autoclosure () -> Any?,
  _ reason: @autoclosure () -> String = "Expression is not nil",
  file: StaticString = #file,
  line: UInt = #line
) {
  GREYAssert(expression() == nil, reason(), "Expected expression to be nil", file: file, line: line)
}

public func GREYAssertEqual<T: Equatable>(
  _ left: @autoclosure () -> T?,
  _ right: @autoclosure () -> T?,
  _ reason: @autoclosure () -> String = "Expression's compared values are not equal",
  file: StaticString = #file,
  line: UInt = #line
) {
  GREYAssert(
    left() == right(), reason(), "Expected left term to be equal to right term", file: file,
    line: line)
}

public func GREYAssertNotEqual<T: Equatable>(
  _ left: @autoclosure () -> T?,
  _ right: @autoclosure () -> T?,
  _ reason: @autoclosure () -> String = "Expression's compared values are equal",
  file: StaticString = #file,
  line: UInt = #line
) {
  GREYAssert(
    left() != right(),
    reason(),
    "Expected left term to not equal the right term", file: file, line: line)
}

public func GREYFail(
  _ reason: @autoclosure () -> String = "Generic EarlGrey exception thrown.",
  _ details: @autoclosure () -> String = "",
  file: StaticString = #file,
  line: UInt = #line
) {
  EarlGrey.handle(
    GREYFrameworkException(
      name: kGREYAssertionFailedException,
      reason: reason()),
    details: details(), file: file, line: line)
}

/// Waits for the application to idle on a background queue of the test to enable thread safe calls
/// on the main thread.
///
/// - Parameters:
///   - timeoutDescription: The description to be printed if the application doesn't idle.
public func GREYWaitForAppToIdle(
  _ timeoutDescription: @autoclosure () -> String =
    "EarlGrey timed out while waiting for the app to idle.",
  file: StaticString = #file,
  line: UInt = #line
) {
  _ = greyWaitForAppToIdle(timeoutDescription(), file: file, line: line)
}

private func greyWaitForAppToIdle(
  _ timeoutDescription: @autoclosure () -> String =
    "EarlGrey timed out while waiting for the app to idle.",
  file: StaticString,
  line: UInt
) -> Bool {
  warnIfMissingEarlGreyTrait(file: file, line: line)
  var error: NSError?
  GREYWaitForAppToIdleWithError(&error)
  if error == nil {
    return true
  }
  EarlGrey.handleWithoutTraitCheck(
    GREYFrameworkException(
      name: kGREYTimeoutException,
      reason: timeoutDescription()),
    details: error.debugDescription,
    file: file,
    line: line)
  return false
}

/// Waits for the application to idle within a timeout on a background queue of the test to enable
/// thread safe calls on the main thread.
///
/// - Parameters:
///   - timeout: The timeout within which the application must idle.
///   - timeoutDescription: The description to be printed if the application doesn't idle.
public func GREYWaitForAppToIdle(
  _ timeout: CFTimeInterval,
  _ timeoutDescription: @autoclosure () -> String =
    "EarlGrey timed out while waiting for the app to idle within timeout: \timeout.",
  file: StaticString = #file,
  line: UInt = #line
) {
  warnIfMissingEarlGreyTrait(file: file, line: line)
  var error: NSError?
  GREYWaitForAppToIdleWithTimeoutAndError(timeout, &error)
  if error == nil {
    return
  }
  EarlGrey.handleWithoutTraitCheck(
    GREYFrameworkException(
      name: kGREYTimeoutException,
      reason: timeoutDescription()),
    details: error.debugDescription,
    file: file,
    line: line)
}

/// Asynchronously waits for the application to idle on a background queue of the test without
/// spinning the caller's runloop.
///
/// - Throws: An error if the application fails to idle before the interaction timeout.
@available(iOS 13, *)
public func GREYWaitForAppToIdle(
  file: StaticString = #file,
  line: UInt = #line
) async throws {
  warnIfMissingEarlGreyTrait(file: file, line: line)
  try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
    GREYWaitForAppToIdleWithCompletionHandler { error in
      if let error = error {
        continuation.resume(throwing: error)
      } else {
        continuation.resume()
      }
    }
  }
}

/// Asynchronously waits for the application to idle within a timeout on a background queue of the
/// test without spinning the caller's runloop.
///
/// - Parameter timeout: The timeout within which the application must idle.
/// - Throws: An error if the application fails to idle before `timeout`.
@available(iOS 13, *)
public func GREYWaitForAppToIdle(
  _ timeout: CFTimeInterval,
  file: StaticString = #file,
  line: UInt = #line
) async throws {
  warnIfMissingEarlGreyTrait(file: file, line: line)
  try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
    GREYWaitForAppToIdleWithTimeoutAndCompletionHandler(timeout) { error in
      if let error = error {
        continuation.resume(throwing: error)
      } else {
        continuation.resume()
      }
    }
  }
}

private func GREYAssert(
  _ expression: @autoclosure () -> Bool,
  _ reason: @autoclosure () -> String = "Generic EarlGrey Assertion Failed.",
  _ details: @autoclosure () -> String,
  file: StaticString = #file,
  line: UInt = #line
) {
  guard greyWaitForAppToIdle(file: file, line: line) else {
    return
  }
  if !expression() {
    EarlGrey.handleWithoutTraitCheck(
      GREYFrameworkException(
        name: kGREYAssertionFailedException,
        reason: reason()),
      details: details(),
      file: file,
      line: line)
  }
}

/// Returns a proxy object that forwards class method calls to the remote class in the app process.
///
/// - Parameters:
///   - classVal: The target class. Although the target class does not need to be marked `@objc`, it
///     does need to inherit from `NSObject` or a subclass.
///
/// - Returns: A proxy object that is masquerading as the target class.
///
/// - Attention: EarlGrey only supports initializers, methods, and properties that are marked
///   `@objc dynamic`. Trying to call other types of methods will crash the test process.
public func GREYRemoteClassInApp<T: NSObject>(
  _ classVal: T.Type,
  file: StaticString = #file,
  line: UInt = #line
) -> T.Type {
  warnIfMissingEarlGreyTrait(file: file, line: line)
  let portNumber = GREYTestApplicationDistantObject.sharedInstance.hostPort
  let hostPort = EDOHostPort(port: portNumber, name: nil, deviceSerialNumber: nil)
  guard let remoteClass = remoteClassObject(of: classVal, on: hostPort) else {
    EarlGrey.handleWithoutTraitCheck(
      GREYFrameworkException(
        name: kGREYAssertionFailedException,
        reason: "Failed to fetch remote class \(classVal)"),
      details: "The class does not exist in the app",
      file: file,
      line: line)
    // In XCTest, handling the failure throws an ObjC exception and never returns. In Swift
    // Testing, `GREYSwiftTestingFailureHandler` records an `Issue` and returns, so halt here
    // instead of silently returning the local `classVal`.
    fatalError(
      "Failed to fetch remote class \(classVal): the class does not exist in the app",
      file: file,
      line: line)
  }
  return remoteClass
}

// Allows calling `EarlGreyImpl` methods that would typically rely on the `EarlGrey` macro in
// Objective-C.
public struct EarlGrey {
  private init() {}

  private static func invoked(file: StaticString, line: UInt) -> EarlGreyImpl {
    warnIfMissingEarlGreyTrait(file: file, line: line)
    return EarlGreyImpl.invoked(fromFile: file.description, lineNumber: line)
  }

  public static func selectElement(
    with matcher: GREYMatcher,
    file: StaticString = #file,
    line: UInt = #line
  ) -> GREYInteraction {
    return invoked(file: file, line: line).selectElement(with: matcher)
  }

  public static func rotateDevice(
    to orientation: UIDeviceOrientation,
    file: StaticString = #file,
    line: UInt = #line
  ) throws {
    return try invoked(file: file, line: line).rotateDevice(to: orientation)
  }

  /// Rotates the interface to `orientation`. Pre- and post-device-orientation idle waits are
  /// asynchronous, while the `XCUIDevice` orientation update, scene geometry polling, and
  /// post-rotation idle wait still spin the main run loop synchronously. Errors are thrown instead
  /// of invoking `GREYFailureHandler`.
  @available(iOS 13, *)
  @MainActor
  public static func rotateInterface(
    to orientation: UIInterfaceOrientation,
    file: StaticString = #file,
    line: UInt = #line
  ) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      invoked(file: file, line: line).rotateInterface(to: orientation) { error in
        if let error = error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      }
    }
  }

  public static func shakeDevice(
    file: StaticString = #file,
    line: UInt = #line
  ) throws {
    return try invoked(file: file, line: line).shakeDevice()
  }

  @available(iOS 13, *)
  public static func shakeDevice(
    file: StaticString = #file,
    line: UInt = #line
  ) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      invoked(file: file, line: line).shakeDevice { error in
        if let error = error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      }
    }
  }

  public static func handle(
    _ exception: GREYFrameworkException,
    details: String,
    file: StaticString = #file,
    line: UInt = #line
  ) {
    return invoked(file: file, line: line).handle(exception, details: details)
  }

  /// Handles an internal failure after the entry point has already checked for `.earlGrey`, so
  /// failing `GREYAssert*` / `GREYWaitForAppToIdle` / `GREYRemoteClassInApp` calls do not record a
  /// duplicate missing-trait `Issue`.
  internal static func handleWithoutTraitCheck(
    _ exception: GREYFrameworkException,
    details: String,
    file: StaticString,
    line: UInt
  ) {
    EarlGreyImpl.invoked(fromFile: file.description, lineNumber: line)
      .handle(exception, details: details)
  }

  public static func dismissKeyboard(
    file: StaticString = #file,
    line: UInt = #line
  ) throws {
    try invoked(file: file, line: line).dismissKeyboard()
  }

  @available(iOS 13, *)
  public static func dismissKeyboard(
    file: StaticString = #file,
    line: UInt = #line
  ) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      invoked(file: file, line: line).dismissKeyboard { error in
        if let error = error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      }
    }
  }

  public static func isKeyboardShown(
    file: StaticString = #file,
    line: UInt = #line
  ) throws -> Bool {
    return try invoked(file: file, line: line).isKeyboardShown()
  }

  @available(iOS 13, *)
  public static func isKeyboardShown(
    file: StaticString = #file,
    line: UInt = #line
  ) async throws -> Bool {
    return try await withCheckedThrowingContinuation { continuation in
      invoked(file: file, line: line).isKeyboardShown {
        isShown, error in
        if let error = error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume(returning: isShown)
        }
      }
    }
  }

  @available(iOS 11.0, *)
  public static func openDeepLinkURL(
    _ url: String,
    with application: XCUIApplication,
    file: StaticString = #file,
    line: UInt = #line
  ) throws {
    try invoked(file: file, line: line).openDeepLinkURL(url, with: application)
  }

  /// Opens a deeplink URL from Safari or falls back to in-app dispatch, throwing any failure
  /// instead of invoking `GREYFailureHandler`.
  ///
  /// Safari UI automation and target-app foreground activation run synchronously on the main thread
  /// before suspension; only in-app URL routing and app-idle waits execute asynchronously. This
  /// method can still block the main thread during those synchronous stages. On non-iOS platforms,
  /// it throws a `GREYError` with `kGREYDeeplinkErrorDomain` and
  /// `GREYDeeplinkTestErrorCode.actionFailedError`.
  ///
  /// - Parameters:
  ///   - url: The deeplink URL string to open.
  ///   - application: The `XCUIApplication` to use to trigger the deep link.
  @available(iOS 13, *)
  @MainActor
  public static func openDeepLinkURL(
    _ url: String,
    with application: XCUIApplication,
    file: StaticString = #file,
    line: UInt = #line
  ) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      invoked(file: file, line: line).openDeepLinkURL(url, with: application) { error in
        if let error = error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      }
    }
  }

  public static func setHostApplicationCrashHandler(
    _ handler: GREYHostApplicationCrashHandler?,
    file: StaticString = #file,
    line: UInt = #line
  ) {
    return invoked(file: file, line: line).setHostApplicationCrashHandler(handler)
  }
}

extension GREYInteraction {
  @discardableResult public func assert(_ matcher: @autoclosure () -> GREYMatcher) -> Self {
    return self.__assert(with: matcher())
  }

  @discardableResult public func assert(
    _ matcher: @autoclosure () -> GREYMatcher,
    error: NSErrorPointer
  ) -> Self {
    return self.__assert(with: matcher(), error: error)
  }

  /// Asynchronous version of `assert`.
  ///
  ///
  /// - Parameter assertion: The assertion to be evaluated.
  /// - Returns: The current GREYInteraction instance.
  @available(iOS 13, *)
  @discardableResult public func assert(_ assertion: GREYAssertion) async throws
    -> GREYInteraction
  {
    // Use `!` to invoke the optional __assert(_:) because the method always exists in test.
    return try await self.__assert!(assertion)
  }

  /// Asynchronous version of `assert`.
  ///
  ///
  /// - Parameter matcher: The matcher to be asserted.
  /// - Returns: The current GREYInteraction instance.
  @available(iOS 13, *)
  @discardableResult public func assert(_ matcher: @autoclosure () -> GREYMatcher) async throws
    -> GREYInteraction
  {
    // Use `!` to invoke the optional __assert(with:) because the method always exists in test.
    return try await self.__assert!(with: matcher())
  }

  @discardableResult public func perform(_ action: GREYAction) -> Self {
    return self.__perform(action)
  }

  @discardableResult public func perform(
    _ action: GREYAction,
    error: NSErrorPointer
  ) -> Self {
    return self.__perform(action, error: error)
  }

  /// Asynchronous version of `perform`.
  ///
  ///
  /// - Parameter action: The action to be performed.
  /// - Returns: The current GREYInteraction instance.
  @available(iOS 13, *)
  @discardableResult public func perform(_ action: GREYAction) async throws -> GREYInteraction {
    // Use `!` to invoke the optional __perform(_:) because the method always exists in test.
    return try await self.__perform!(action)
  }

  @discardableResult public func usingSearch(
    action: GREYAction,
    onElementWith matcher: GREYMatcher
  ) -> Self {
    return self.__usingSearch(action, onElementWith: matcher)
  }
}
