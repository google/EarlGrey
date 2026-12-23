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

#if canImport(Testing) && compiler(>=6.1)
  import Foundation
  import Testing
  @available(iOS 13, *)
  internal func greySwiftTestingSourceLocation(file: String, line: UInt) -> SourceLocation? {
    let baseName = (file as NSString).lastPathComponent
    guard !file.isEmpty, file != kGREYUnknownFileName, !baseName.isEmpty,
      let validLine = Int(exactly: line), validLine > 0
    else {
      return Test.current?.sourceLocation
    }
    let fileID: String
    let components = file.split(separator: "/", omittingEmptySubsequences: false)
    if !file.hasPrefix("/"), components.count == 2,
      !components[0].isEmpty, !components[1].isEmpty
    {
      fileID = file
    } else {
      let moduleName = Test.current?.sourceLocation.moduleName ?? "EarlGrey"
      fileID = "\(moduleName)/\(baseName)"
    }
    return SourceLocation(
      fileID: fileID,
      filePath: file,
      line: validLine,
      column: 1
    )
  }

  @available(iOS 13, *)
  private func recordSwiftTestingIssue(_ comment: Comment, file: String, line: UInt) {
    if let location = greySwiftTestingSourceLocation(file: file, line: line) {
      Issue.record(comment, sourceLocation: location)
    } else {
      Issue.record(comment)
    }
  }

  @available(iOS 13, *)
  @objc(GREYSwiftTestingTraitChecker)
  internal final class GREYSwiftTestingTraitChecker: NSObject, GREYSwiftTestingTraitChecking {
    @objc static func warnIfMissingEarlGreyTrait(file: String, line: UInt) {
      if #available(iOS 16.0, tvOS 16.0, macOS 15.0, *) {
        guard Test.current != nil, !EarlGreySwiftTestingScope.isActive else {
          return
        }
        let message: Comment =
          "EarlGrey called inside Swift Testing without @Suite(.earlGrey) or @Test(.earlGrey); add .earlGrey to configure failure handling, host crash checks, and serialized execution."
        recordSwiftTestingIssue(message, file: file, line: line)
      }
    }

    @objc static func recordSynchronousCallIssue(api: String, file: String, line: UInt) -> Bool {
      guard #available(iOS 16.0, tvOS 16.0, macOS 15.0, *), Test.current != nil else {
        return false
      }
      let message = Comment(
        rawValue:
          "Synchronous EarlGrey \(api) cannot run inside Swift Testing: it spins the caller's run loop, which never finishes on the main actor and crashes off the main thread. Call the async equivalent with 'await' instead."
      )
      recordSwiftTestingIssue(message, file: file, line: line)
      return true
    }

    @objc static func isInSwiftTesting() -> Bool {
      guard #available(iOS 16.0, tvOS 16.0, macOS 15.0, *) else {
        return false
      }
      return Test.current != nil
    }

    @objc static func recordFailureIssueIfInSwiftTesting(
      _ exception: GREYFrameworkException,
      details: String,
      file: String,
      line: UInt
    ) -> Bool {
      guard #available(iOS 16.0, tvOS 16.0, macOS 15.0, *),
        Test.current != nil,
        !EarlGreySwiftTestingScope.isActive
      else {
        return false
      }
      let handler = GREYSwiftTestingFailureHandler()
      handler.setInvocationFile(file, andInvocationLine: line)
      handler.handle(exception, details: details)
      return true
    }

    @objc static func recordUncaughtExceptionIssueIfInSwiftTesting(
      _ caughtException: NSException,
      originalException: GREYFrameworkException,
      details: String,
      file: String,
      line: UInt
    ) -> Bool {
      guard #available(iOS 16.0, tvOS 16.0, macOS 15.0, *), Test.current != nil else {
        return false
      }
      var messageParts: [String] = []
      if let reason = originalException.reason, !reason.isEmpty {
        messageParts.append(reason)
      } else if !originalException.name.rawValue.isEmpty {
        messageParts.append(originalException.name.rawValue)
      }
      if !details.isEmpty {
        messageParts.append(details)
      }
      let caughtSummary = [caughtException.name.rawValue, caughtException.reason ?? ""]
        .filter { !$0.isEmpty }
        .joined(separator: ": ")
      if !caughtSummary.isEmpty {
        messageParts.append("Uncaught NSException: \(caughtSummary)")
      }
      let message =
        messageParts.isEmpty ? "EarlGrey assertion failed." : messageParts.joined(separator: "\n")
      recordSwiftTestingIssue(Comment(rawValue: message), file: file, line: line)
      return true
    }
  }

  /// A `GREYFailureHandler` that records EarlGrey failures as Swift Testing `Issue`s.
  @available(iOS 13, *)
  public final class GREYSwiftTestingFailureHandler: NSObject, GREYFailureHandler,
    @unchecked Sendable
  {
    private let lock = NSLock()
    private var fileName: String = ""
    private var lineNumber: UInt = 0
    private let defaultFailureHandler = GREYDefaultFailureHandler()

    public func setInvocationFile(_ fileName: String, andInvocationLine lineNumber: UInt) {
      lock.lock()
      defer { lock.unlock() }
      self.fileName = fileName
      self.lineNumber = lineNumber
    }

    public func handle(_ exception: GREYFrameworkException, details: String) {
      let (capturedFile, capturedLine): (String, UInt) = {
        lock.lock()
        defer { lock.unlock() }
        return (fileName, lineNumber)
      }()

      let formattedException = Self.exceptionForActiveHost(exception)
      let log = defaultFailureHandler.formattedLog(for: formattedException, details: details)
      recordSwiftTestingIssue(Comment(rawValue: log), file: capturedFile, line: capturedLine)
    }

    private static func exceptionForActiveHost(
      _ exception: GREYFrameworkException
    ) -> GREYFrameworkException {
      var userInfo = exception.userInfo ?? [:]
      let needsScreenshots = userInfo[kErrorDetailAppScreenshotsKey] == nil
      let needsHierarchy = userInfo[kErrorDetailAppUIHierarchyKey] == nil
      guard needsScreenshots || needsHierarchy else {
        return exception
      }
      // `GREYDefaultFailureHandler.formattedLog` calls the `GREYFailureScreenshotter` and
      // `GREYElementHierarchy` eDO stubs when these keys are missing, which wait on and assert
      // a launched `AppFramework` host
      // (`GREYTestApplicationDistantObject.sharedInstance.hostPort`).
      guard !GREYTestApplicationDistantObject.sharedInstance.hostActiveWithAppComponent else {
        return exception
      }
      if needsScreenshots {
        userInfo[kErrorDetailAppScreenshotsKey] = [:]
      }
      if needsHierarchy {
        userInfo[kErrorDetailAppUIHierarchyKey] = ""
      }
      return GREYFrameworkException(
        name: exception.name,
        reason: exception.reason,
        userInfo: userInfo
      )
    }
  }

  @available(iOS 13, *)
  private struct MainActorBox<Value>: @unchecked Sendable {
    let value: Value
  }

  @available(iOS 13, *)
  internal final class AsyncExecutionLock: @unchecked Sendable {
    static let shared = AsyncExecutionLock()

    private let stateLock = NSLock()
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var hasWaiters: Bool {
      stateLock.lock()
      defer { stateLock.unlock() }
      return !waiters.isEmpty
    }

    func lock() async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        stateLock.lock()
        if !isLocked {
          isLocked = true
          stateLock.unlock()
          continuation.resume()
        } else {
          waiters.append(continuation)
          stateLock.unlock()
        }
      }
    }

    func unlock() {
      stateLock.lock()
      if !waiters.isEmpty {
        let next = waiters.removeFirst()
        stateLock.unlock()
        next.resume()
      } else {
        isLocked = false
        stateLock.unlock()
      }
    }
  }

  /// A Swift Testing trait that configures EarlGrey for Swift Testing UI tests.
  ///
  /// Apply `@Suite(.earlGrey)` or `@Test(.earlGrey)` to:
  /// - Serialize EarlGrey test execution across suites and tests (required because EarlGrey shares
  ///   a single host app, eDO channel, and failure-handler slot).
  /// - Set `GREYTestApplicationDistantObject.sharedInstance.dispatchPolicy` to `.background`
  ///   process-wide without restoring it on exit.
  /// - Install `GREYSwiftTestingFailureHandler` so EarlGrey failures are recorded as Swift Testing
  ///   `Issue`s and return without throwing.
  /// - Check for unhandled host-application crashes before and after each test.
  @available(iOS 13, *)
  public struct EarlGreyTrait: SuiteTrait, TestTrait, TestScoping {
    public var isRecursive: Bool { true }

    public func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
      self
    }

    public func provideScope(
      for test: Test,
      testCase: Test.Case?,
      performing function: @Sendable () async throws -> Void
    ) async throws {
      if test.isSuite || testCase == nil {
        if EarlGreySwiftTestingScope.hasTraitLock {
          try await ParallelizationTrait.serialized.provideScope(
            for: test, testCase: testCase, performing: function)
        } else {
          await AsyncExecutionLock.shared.lock()
          defer { AsyncExecutionLock.shared.unlock() }
          try await EarlGreySwiftTestingScope.$hasTraitLock.withValue(true) {
            try await ParallelizationTrait.serialized.provideScope(
              for: test, testCase: testCase, performing: function)
          }
        }
        return
      }

      let previousHandler = await MainActor.run { () -> MainActorBox<Any?> in
        let dict = Thread.main.threadDictionary
        let existing = dict[GREYFailureHandlerKey]
        dict[GREYFailureHandlerKey] = GREYSwiftTestingFailureHandler()
        if GREYTestApplicationDistantObject.sharedInstance.dispatchPolicy != .background {
          EarlGreyImpl.invoked(fromFile: kGREYUnknownFileName, lineNumber: 0)
            .setRemoteExecutionDispatchPolicy(.background)
        }
        return MainActorBox(value: existing)
      }

      @MainActor
      func restoreHandler() {
        XCTestCase.grey_checkAndInvokeHostApplicationCrashHandler()
        let dict = Thread.main.threadDictionary
        if let previousHandler = previousHandler.value {
          dict[GREYFailureHandlerKey] = previousHandler
        } else {
          dict.removeObject(forKey: GREYFailureHandlerKey)
        }
      }

      try await EarlGreySwiftTestingScope.$isActive.withValue(true) {
        await MainActor.run {
          XCTestCase.grey_checkAndInvokeHostApplicationCrashHandler()
        }
        do {
          try await function()
        } catch {
          await restoreHandler()
          throw error
        }
        await restoreHandler()
      }
    }
  }

  @available(iOS 13, *)
  extension Trait where Self == EarlGreyTrait {
    /// Configures EarlGrey failure handling, host crash checks, and serialized execution for Swift
    /// Testing suites and tests.
    public static var earlGrey: Self { Self() }
  }
#endif
