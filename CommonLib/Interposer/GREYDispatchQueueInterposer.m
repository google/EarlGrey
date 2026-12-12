//
// Copyright 2020 Google LLC.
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

#import "GREYDispatchQueueInterposer.h"

#import <Block.h>
#import <TargetConditionals.h>
#import <execinfo.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>

#import "stdatomic.h"  // IWYU pragma: keep
#import "GREYConfigKey.h"
#import "GREYConfiguration.h"
#import "GREYInterposer.h"

// The dispatch_* replacements in this file are interposed into every image of the process, so they
// can be called with any lock held. That includes dyld's loader lock, which dyld holds while it
// runs _dyld_register_func_for_add_image callbacks, and some system frameworks call dispatch_async
// from those callbacks. libobjc's map_images holds the Objective-C runtime lock while it calls into
// dyld. So these functions must never take the runtime lock. They can't send Objective-C messages,
// which take the lock on a method cache miss, and they can't retain or release Objective-C objects
// such as dispatch queues and blocks, whose custom retain and release are Objective-C messages too.
// Otherwise the process can deadlock: one thread holds the dyld lock and waits for the runtime
// lock, while another holds the runtime lock and waits for the dyld lock. This has been seen when
// XCTest loads its automation support library while the accessibility image monitor registers its
// dyld callback during app launch.
//
// For that reason:
//   * Queue and block parameters are __unsafe_unretained, so that ARC never retains them.
//   * Tracked queues are found with dispatch_queue_get_specific (or, for global queues, a fixed
//     table of raw pointers) instead of an NSMapTable.
//   * Tracking state is a reference-counted C struct, and the work to run is wrapped in a malloc'd
//     C struct that is run with the dispatch_*_f functions, instead of an Objective-C block.
//   * On physical iOS devices (!TARGET_OS_SIMULATOR), calls originating from system and developer
//     frameworks (dyld shared cache, /System, /usr, /Developer, /Library/Developer,
//     /Library/Apple, /Applications, and /private/preboot images) are forwarded directly without
//     tracking using a lock-free table of app __TEXT ranges. This matches fishhook's historical
//     device scope and avoids stalls on OS-internal timers (such as accessibility bundles and
//     BrowserEngineKit) while preserving existing simulator synchronization behavior.
// Objective-C is only used when a queue starts being tracked, from the GREYDispatchQueueInterposer
// class, and when dispatch_after(_f) targets a tracked queue (to read the max trackable delay).

// Calls to libdispatch originating inside Interposer.dylib bind directly to uninstrumented
// libdispatch.dylib (DYLD_INTERPOSE does not interpose its own image), bypassing TSAN's GCD
// interceptors. Explicit TSAN release/acquire annotations establish the happens-before edges for
// queue-specific state and tracked dispatch calls regardless of dylib interposition order.
#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define GREY_TSAN_ENABLED 1
#endif
#endif

#if defined(GREY_TSAN_ENABLED)
#include <sanitizer/tsan_interface.h>
#define GREY_TSAN_ACQUIRE(addr) __tsan_acquire((void *)(addr))
#define GREY_TSAN_RELEASE(addr) __tsan_release((void *)(addr))
#else
#define GREY_TSAN_ACQUIRE(addr) ((void)0)
#define GREY_TSAN_RELEASE(addr) ((void)0)
#endif

/**
 * The tracking state of an interposed dispatch queue: the number of tracked calls that are still
 * pending on it. It is reference counted. The queue holds one reference (for global queues, the
 * reference is never released), each GREYDispatchQueueInterposer for the queue holds one, and each
 * pending tracked call holds one until its work has run.
 */
typedef struct {
  atomic_int pendingCalls;
  atomic_int referenceCount;
} GREYQueueTrackingState;

/** The key under which a GREYQueueTrackingState is attached to a non-global queue. */
static const void *const kGREYQueueTrackingStateKey = &kGREYQueueTrackingStateKey;

/**
 * The maximum number of global queues that can be tracked. Global queues don't support
 * dispatch_queue_set_specific, so their tracking state is kept in a fixed table instead. There are
 * fewer global queues than this (one per QoS class, with and without overcommit).
 */
#define GREY_MAX_TRACKED_GLOBAL_QUEUES 32

/** Raw pointers to the tracked global queues. Entries are only ever appended, never removed. */
static _Atomic(void *) gTrackedGlobalQueues[GREY_MAX_TRACKED_GLOBAL_QUEUES];

/** The tracking states of the queues in @c gTrackedGlobalQueues, at the same indexes. */
static _Atomic(GREYQueueTrackingState *) gTrackedGlobalQueueStates[GREY_MAX_TRACKED_GLOBAL_QUEUES];

/** The number of entries in @c gTrackedGlobalQueues that are fully published. */
static atomic_int gTrackedGlobalQueueCount;

/**
 * A reference to the GREYConfiguration class to use when checking the delay for dispatch_after(_f).
 */
static id gConfiguration;

#pragma mark - Caller image filtering

#ifndef MH_DYLIB_IN_CACHE
#define MH_DYLIB_IN_CACHE 0x80000000u
#endif

#if defined(__has_feature)
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#define GREY_STRIP_FUNCTION_PTR(ptr) \
  ((uintptr_t)ptrauth_strip((void *)(ptr), ptrauth_key_function_pointer))
#else
#define GREY_STRIP_FUNCTION_PTR(ptr) ((uintptr_t)(ptr))
#endif
#else
#define GREY_STRIP_FUNCTION_PTR(ptr) ((uintptr_t)(ptr))
#endif

/**
 * Maximum number of non-system Mach-O image __TEXT ranges recorded for caller filtering. If
 * exceeded, caller filtering fails open and tracks all callers rather than dropping app work.
 */
#define GREY_MAX_APP_IMAGE_RANGES 256

/** Maximum number of Swift dispatch trampoline images (e.g., libswiftDispatch.dylib). */
#define GREY_MAX_TRAMPOLINE_IMAGE_RANGES 8

/** Maximum number of sanitizer runtime images (e.g., libclang_rt.asan/tsan). */
#define GREY_MAX_SANITIZER_IMAGE_RANGES 8

/** Half-open [start, end) virtual address range of an image's __TEXT segment. */
typedef struct {
  uintptr_t start;
  uintptr_t end;
} GREYImageTextRange;

#if !TARGET_OS_SIMULATOR
#define GREY_FILTER_SYSTEM_CALLERS_DEFAULT true
#else
#define GREY_FILTER_SYSTEM_CALLERS_DEFAULT false
#endif

/**
 * Whether system/developer framework callers are skipped. Enabled by default on physical iOS
 * devices (matching fishhook's device scope) and disabled by default on iOS simulators (preserving
 * existing simulator synchronization behavior); tests can toggle this via
 * +grey_setFilterSystemCallersForTesting:.
 */
static atomic_bool gFilterSystemCallers = GREY_FILTER_SYSTEM_CALLERS_DEFAULT;

/**
 * Append-only table of __TEXT ranges for non-system images (app executable, embedded frameworks,
 * and test bundles). Entries are written by RegisterLoadedImage and published with a release store
 * to gAppImageTextRangeCount.
 */
static GREYImageTextRange gAppImageTextRanges[GREY_MAX_APP_IMAGE_RANGES];
static atomic_int gAppImageTextRangeCount;
static atomic_bool gAppImageTextRangesOverflowed;
static atomic_bool gAppImageTextRangesInitialized;
static atomic_flag gAppImageRangesWriteLock = ATOMIC_FLAG_INIT;

/** __TEXT range of the image containing this interposer (excluded from app ranges). */
static _Atomic(uintptr_t) gSelfImageTextStart;
static _Atomic(uintptr_t) gSelfImageTextEnd;

/**
 * Append-only table of __TEXT ranges for Swift runtime trampoline dylibs (libswiftDispatch.dylib
 * and libswift_Concurrency.dylib) that sit between the real caller and libdispatch. When a
 * dispatch_* call returns into one of these images, ShouldTrackDispatch unwinds past this
 * interposer and trampoline frames to inspect the true direct caller.
 */
static GREYImageTextRange gTrampolineImageRanges[GREY_MAX_TRAMPOLINE_IMAGE_RANGES];
static atomic_int gTrampolineImageRangeCount;

/**
 * Append-only table of __TEXT ranges for sanitizer runtime dylibs (libclang_rt.*). Sanitizer
 * dispatch interceptors (such as ASan's wrap_dispatch_after and TSan's dispatch_callback_wrap) run
 * ahead of Interposer.dylib and replace the caller's block/work pointer with their own wrapper,
 * hiding both the original work pointer and any tail-called app stack frame. Calls returning into
 * these runtimes fail open so tracked app work is never dropped under sanitizers.
 */
static GREYImageTextRange gSanitizerImageRanges[GREY_MAX_SANITIZER_IMAGE_RANGES];
static atomic_int gSanitizerImageRangeCount;

/** @return @c YES if C string @c str starts with string literal @c prefix. */
#define GREY_HAS_PREFIX(str, prefix) (strncmp((str), (prefix), sizeof(prefix) - 1) == 0)

/** @return @c YES if @c path is a sanitizer runtime dylib (libclang_rt.*). */
static BOOL IsSanitizerRuntimeDylibPath(const char *path) {
  if (!path) {
    return NO;
  }
  return strstr(path, "/libclang_rt.") != NULL || GREY_HAS_PREFIX(path, "libclang_rt.");
}

/** @return @c YES if @c path ends with @c suffix. */
static BOOL PathHasSuffix(const char *path, const char *suffix, size_t suffixLen) {
  const size_t pathLen = strlen(path);
  return pathLen >= suffixLen && strcmp(path + pathLen - suffixLen, suffix) == 0;
}

/**
 * @return @c YES if @c path is a Swift dispatch/concurrency trampoline dylib
 *         (libswiftDispatch.dylib or libswift_Concurrency.dylib).
 */
static BOOL IsSwiftTrampolineDylibPath(const char *path) {
  if (!path) {
    return NO;
  }
  static const char kSwiftDispatchSuffix[] = "/libswiftDispatch.dylib";
  static const char kSwiftConcurrencySuffix[] = "/libswift_Concurrency.dylib";
  return PathHasSuffix(path, kSwiftDispatchSuffix, sizeof(kSwiftDispatchSuffix) - 1) ||
         PathHasSuffix(path, kSwiftConcurrencySuffix, sizeof(kSwiftConcurrencySuffix) - 1);
}

/** @return @c YES if @c path is a system or developer image outside the app/test bundle. */
static BOOL IsSystemImagePath(const char *path) {
  if (!path) {
    return NO;
  }
  return GREY_HAS_PREFIX(path, "/System/") || GREY_HAS_PREFIX(path, "/usr/") ||
         GREY_HAS_PREFIX(path, "/Developer/") || GREY_HAS_PREFIX(path, "/Library/Developer/") ||
         GREY_HAS_PREFIX(path, "/Library/Apple/") || GREY_HAS_PREFIX(path, "/Applications/") ||
         GREY_HAS_PREFIX(path, "/private/preboot/");
}

/**
 * @return @c YES if an @c LC_ID_DYLIB @c path is a non-cache @rpath Xcode/XCTest/Swift-Testing or
 *         diagnostics dylib injected into test hosts.
 */
static BOOL IsDeveloperTestingDylibPath(const char *path) {
  if (!path || !GREY_HAS_PREFIX(path, "@rpath/")) {
    return NO;
  }
  const char *rel = path + sizeof("@rpath/") - 1;
  return GREY_HAS_PREFIX(rel, "XCTest.framework/") ||
         GREY_HAS_PREFIX(rel, "XCTestCore.framework/") ||
         GREY_HAS_PREFIX(rel, "XCTestSupport.framework/") ||
         GREY_HAS_PREFIX(rel, "XCTAutomationSupport.framework/") ||
         GREY_HAS_PREFIX(rel, "XCUIAutomation.framework/") ||
         GREY_HAS_PREFIX(rel, "Testing.framework/") || GREY_HAS_PREFIX(rel, "_Testing_") ||
         GREY_HAS_PREFIX(rel, "libXCTest") || GREY_HAS_PREFIX(rel, "lib_Testing") ||
         GREY_HAS_PREFIX(rel, "libMainThreadChecker") ||
         GREY_HAS_PREFIX(rel, "libViewDebuggerSupport") ||
         GREY_HAS_PREFIX(rel, "AppIntentsTesting.framework/") ||
         GREY_HAS_PREFIX(rel, "Evaluations.framework/") || GREY_HAS_PREFIX(rel, "Developer/");
}

/**
 * @return @c YES if an @c LC_LOAD_DYLIB dependency @c path is an Apple private accessibility
 *         framework linked by system @c .axbundle plugins (which are on-disk @c MH_BUNDLE images
 *         without @c MH_DYLIB_IN_CACHE or @c LC_ID_DYLIB).
 */
static BOOL IsPrivateAccessibilityDependencyPath(const char *path) {
  if (!path) {
    return NO;
  }
  return GREY_HAS_PREFIX(path, "/System/Library/PrivateFrameworks/AX") ||
         GREY_HAS_PREFIX(path, "/System/Library/PrivateFrameworks/Accessibility") ||
         GREY_HAS_PREFIX(path, "/System/Library/PrivateFrameworks/UIAccessibility") ||
         strcmp(path, "/usr/lib/libAccessibility.dylib") == 0;
}

/** @return The NUL-terminated dylib path from a @c dylib_command, or @c NULL if malformed. */
static const char *DylibCommandName(const struct load_command *cmd) {
  if (cmd->cmdsize < sizeof(struct dylib_command)) {
    return NULL;
  }
  const struct dylib_command *dylibCmd = (const struct dylib_command *)cmd;
  if (dylibCmd->dylib.name.offset >= cmd->cmdsize) {
    return NULL;
  }
  const char *name = (const char *)cmd + dylibCmd->dylib.name.offset;
  const size_t maxLen = cmd->cmdsize - dylibCmd->dylib.name.offset;
  return memchr(name, '\0', maxLen) != NULL ? name : NULL;
}

/** Appends a Swift dispatch trampoline image's __TEXT range under the table write lock. */
static void RecordTrampolineImageRange(uintptr_t textStart, uintptr_t textEnd) {
  while (atomic_flag_test_and_set_explicit(&gAppImageRangesWriteLock, memory_order_acquire)) {
  }
  int index = atomic_load_explicit(&gTrampolineImageRangeCount, memory_order_relaxed);
  if (index < GREY_MAX_TRAMPOLINE_IMAGE_RANGES) {
    gTrampolineImageRanges[index].start = textStart;
    gTrampolineImageRanges[index].end = textEnd;
    atomic_store_explicit(&gTrampolineImageRangeCount, index + 1, memory_order_release);
  } else {
    atomic_store_explicit(&gAppImageTextRangesOverflowed, true, memory_order_release);
  }
  atomic_flag_clear_explicit(&gAppImageRangesWriteLock, memory_order_release);
}

/** Appends a sanitizer runtime image's __TEXT range under the table write lock. */
static void RecordSanitizerImageRange(uintptr_t textStart, uintptr_t textEnd) {
  while (atomic_flag_test_and_set_explicit(&gAppImageRangesWriteLock, memory_order_acquire)) {
  }
  int index = atomic_load_explicit(&gSanitizerImageRangeCount, memory_order_relaxed);
  if (index < GREY_MAX_SANITIZER_IMAGE_RANGES) {
    gSanitizerImageRanges[index].start = textStart;
    gSanitizerImageRanges[index].end = textEnd;
    atomic_store_explicit(&gSanitizerImageRangeCount, index + 1, memory_order_release);
  } else {
    atomic_store_explicit(&gAppImageTextRangesOverflowed, true, memory_order_release);
  }
  atomic_flag_clear_explicit(&gAppImageRangesWriteLock, memory_order_release);
}

/**
 * dyld add-image callback that records __TEXT ranges for non-system images, this interposer image,
 * and dispatch trampoline runtimes. Must remain pure C, inspect only immutable Mach-O load
 * commands, and never re-enter dyld (e.g., via dladdr) or touch the Objective-C runtime.
 */
static void RegisterLoadedImage(const struct mach_header *mh, intptr_t slide) {
  if (!mh || mh->magic != MH_MAGIC_64) {
    return;
  }

  const struct mach_header_64 *mh64 = (const struct mach_header_64 *)mh;
  uintptr_t textStart = 0;
  uintptr_t textEnd = 0;
  const char *dylibName = NULL;
  BOOL linksPrivateAccessibilityFramework = NO;
  const uint8_t *ptr = (const uint8_t *)(mh64 + 1);
  const uint8_t *cmdsEnd = ptr + mh64->sizeofcmds;
  for (uint32_t i = 0; i < mh64->ncmds; i++) {
    const size_t remaining = (size_t)(cmdsEnd - ptr);
    if (remaining < sizeof(struct load_command)) {
      break;
    }
    const struct load_command *cmd = (const struct load_command *)ptr;
    if (cmd->cmdsize < sizeof(struct load_command) || cmd->cmdsize > remaining) {
      break;
    }
    if (cmd->cmd == LC_SEGMENT_64 && cmd->cmdsize >= sizeof(struct segment_command_64)) {
      const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
      if (strncmp(seg->segname, SEG_TEXT, sizeof(seg->segname)) == 0 && seg->vmsize > 0) {
        textStart = (uintptr_t)seg->vmaddr + (uintptr_t)slide;
        textEnd = textStart + (uintptr_t)seg->vmsize;
      }
    } else if (cmd->cmd == LC_ID_DYLIB) {
      dylibName = DylibCommandName(cmd);
    } else if (mh->filetype == MH_BUNDLE && !linksPrivateAccessibilityFramework &&
               (cmd->cmd == LC_LOAD_DYLIB || cmd->cmd == LC_LOAD_WEAK_DYLIB)) {
      if (IsPrivateAccessibilityDependencyPath(DylibCommandName(cmd))) {
        linksPrivateAccessibilityFramework = YES;
      }
    }
    ptr += cmd->cmdsize;
  }

  if (textStart == 0 || textEnd <= textStart) {
    return;
  }

  // Record this interposer's own image separately so it is never treated as an app caller and can
  // be skipped during trampoline stack unwinding.
  const uintptr_t selfAddr = GREY_STRIP_FUNCTION_PTR(&RegisterLoadedImage);
  if (selfAddr >= textStart && selfAddr < textEnd) {
    atomic_store_explicit(&gSelfImageTextEnd, textEnd, memory_order_relaxed);
    atomic_store_explicit(&gSelfImageTextStart, textStart, memory_order_release);
    return;
  }

  if (IsSanitizerRuntimeDylibPath(dylibName)) {
    RecordSanitizerImageRange(textStart, textEnd);
    return;
  }

  if (IsSwiftTrampolineDylibPath(dylibName)) {
    RecordTrampolineImageRange(textStart, textEnd);
    return;
  }

  if ((mh->flags & MH_DYLIB_IN_CACHE) != 0 || IsSystemImagePath(dylibName) ||
      IsDeveloperTestingDylibPath(dylibName) ||
      (mh->filetype == MH_BUNDLE && linksPrivateAccessibilityFramework)) {
    return;
  }

  while (atomic_flag_test_and_set_explicit(&gAppImageRangesWriteLock, memory_order_acquire)) {
  }
  int index = atomic_load_explicit(&gAppImageTextRangeCount, memory_order_relaxed);
  if (index < GREY_MAX_APP_IMAGE_RANGES) {
    gAppImageTextRanges[index].start = textStart;
    gAppImageTextRanges[index].end = textEnd;
    atomic_store_explicit(&gAppImageTextRangeCount, index + 1, memory_order_release);
  } else {
    atomic_store_explicit(&gAppImageTextRangesOverflowed, true, memory_order_release);
  }
  atomic_flag_clear_explicit(&gAppImageRangesWriteLock, memory_order_release);
}

static void EnsureAppImageTextRangesInitialized(void) {
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    _dyld_register_func_for_add_image(RegisterLoadedImage);
    atomic_store_explicit(&gAppImageTextRangesInitialized, true, memory_order_release);
  });
}

#if !TARGET_OS_SIMULATOR
__attribute__((constructor)) static void InitAppImageTextRanges(void) {
  EnsureAppImageTextRangesInitialized();
}
#endif

/** @return @c YES if @c addr falls within a recorded non-system image's __TEXT segment. */
static BOOL IsAddressInAppImage(uintptr_t addr) {
  int count = atomic_load_explicit(&gAppImageTextRangeCount, memory_order_acquire);
  for (int i = 0; i < count; i++) {
    if (addr >= gAppImageTextRanges[i].start && addr < gAppImageTextRanges[i].end) {
      return YES;
    }
  }
  return NO;
}

/** @return @c YES if @c addr falls within a recorded Swift dispatch trampoline image. */
static BOOL IsAddressInTrampolineImage(uintptr_t addr) {
  int count = atomic_load_explicit(&gTrampolineImageRangeCount, memory_order_acquire);
  for (int i = 0; i < count; i++) {
    if (addr >= gTrampolineImageRanges[i].start && addr < gTrampolineImageRanges[i].end) {
      return YES;
    }
  }
  return NO;
}

/** @return @c YES if @c addr falls within a recorded sanitizer runtime image. */
static BOOL IsAddressInSanitizerImage(uintptr_t addr) {
  int count = atomic_load_explicit(&gSanitizerImageRangeCount, memory_order_acquire);
  for (int i = 0; i < count; i++) {
    if (addr >= gSanitizerImageRanges[i].start && addr < gSanitizerImageRanges[i].end) {
      return YES;
    }
  }
  return NO;
}

/** @return @c YES if @c addr falls within this interposer's own image. */
static BOOL IsAddressInSelfImage(uintptr_t addr) {
  uintptr_t start = atomic_load_explicit(&gSelfImageTextStart, memory_order_acquire);
  uintptr_t end = atomic_load_explicit(&gSelfImageTextEnd, memory_order_relaxed);
  return start != 0 && addr >= start && addr < end;
}

/**
 * Prefix of Clang's Block ABI layout (https://clang.llvm.org/docs/Block-ABI-Apple.html). Used to
 * read a block's @c invoke pointer without sending Objective-C messages or taking locks, so
 * tail-called app dispatches (where @c __builtin_return_address(0) points into CoreFoundation or
 * libdispatch) are still attributed to the app image.
 */
typedef struct {
  void *isa;
  int32_t flags;
  int32_t reserved;
  void *invoke;
} GREYBlockLayout;

/** @return The stripped address of function pointer @c ptr, or 0 if @c ptr is @c NULL. */
static uintptr_t FunctionPointerAddress(const void *ptr) {
  return ptr ? GREY_STRIP_FUNCTION_PTR(ptr) : 0;
}

/** @return The stripped @c invoke address of @c block, or 0 if @c block is @c nil. */
static uintptr_t BlockInvokeAddress(__unsafe_unretained dispatch_block_t block) {
  if (!block) {
    return 0;
  }
  const GREYBlockLayout *layout = (const GREYBlockLayout *)(__bridge const void *)block;
  return FunctionPointerAddress(layout->invoke);
}

/**
 * @return @c YES if a dispatch_* call returning to @c returnAddress or executing @c workAddress
 *         originates from an app or test image (including tail-called app dispatches, calls
 *         trampolining through libswiftDispatch or libswift_Concurrency, and sanitizer-wrapped
 *         calls which fail open).
 */
static BOOL ShouldTrackDispatch(void *returnAddress, uintptr_t workAddress) {
  if (!atomic_load_explicit(&gAppImageTextRangesInitialized, memory_order_acquire) ||
      atomic_load_explicit(&gAppImageTextRangesOverflowed, memory_order_acquire)) {
    return YES;
  }
  uintptr_t callerAddr = GREY_STRIP_FUNCTION_PTR(returnAddress);
  if (IsAddressInAppImage(callerAddr) || (workAddress != 0 && IsAddressInAppImage(workAddress)) ||
      IsAddressInSanitizerImage(callerAddr)) {
    return YES;
  }
  if (IsAddressInTrampolineImage(callerAddr)) {
    void *frames[16];
    int frameCount = backtrace(frames, 16);
    for (int i = 1; i < frameCount; i++) {
      uintptr_t frameAddr = GREY_STRIP_FUNCTION_PTR(frames[i]);
      if (IsAddressInSelfImage(frameAddr) || IsAddressInTrampolineImage(frameAddr)) {
        continue;
      }
      // Inspect only the first real caller frame above any interposer/trampoline frames so a
      // system framework invoked by app code (e.g., Foundation or BrowserEngineKit) is not
      // misclassified as an app dispatch.
      return IsAddressInAppImage(frameAddr);
    }
    // Fail open if the unwind buffer filled exclusively with interposer/trampoline frames.
    if (frameCount == (int)(sizeof(frames) / sizeof(frames[0]))) {
      return YES;
    }
  }
  return NO;
}

static GREYQueueTrackingState *RetainTrackingState(GREYQueueTrackingState *state) {
  atomic_fetch_add_explicit(&state->referenceCount, 1, memory_order_relaxed);
  return state;
}

/** Releases a GREYQueueTrackingState. Also used as the queue-specific destructor. */
static void ReleaseTrackingState(void *context) {
  GREYQueueTrackingState *state = (GREYQueueTrackingState *)context;
  GREY_TSAN_ACQUIRE(state);
  if (atomic_fetch_sub_explicit(&state->referenceCount, 1, memory_order_acq_rel) == 1) {
    free(state);
  }
}

/**
 * @return The tracking state of @c queue, or @c NULL if the queue is not tracked. This never takes
 *         the Objective-C runtime lock or touches an Objective-C object. The returned state stays
 *         valid at least as long as the caller keeps @c queue alive.
 */
static GREYQueueTrackingState *TrackingStateForQueue(__unsafe_unretained dispatch_queue_t queue) {
  GREYQueueTrackingState *state =
      (GREYQueueTrackingState *)dispatch_queue_get_specific(queue, kGREYQueueTrackingStateKey);
  if (state) {
    GREY_TSAN_ACQUIRE(state);
    return state;
  }
  int globalCount = atomic_load_explicit(&gTrackedGlobalQueueCount, memory_order_acquire);
  void *rawQueue = (__bridge void *)queue;
  for (int i = 0; i < globalCount; i++) {
    if (atomic_load_explicit(&gTrackedGlobalQueues[i], memory_order_relaxed) == rawQueue) {
      state = atomic_load_explicit(&gTrackedGlobalQueueStates[i], memory_order_relaxed);
      break;
    }
  }
  return state;
}

/** @return @c YES if @c queue is a global (root) queue, which doesn't support queue specifics. */
static BOOL IsGlobalQueue(dispatch_queue_t queue) {
  static const char kGlobalQueueLabelPrefix[] = "com.apple.root.";
  const char *label = dispatch_queue_get_label(queue);
  return label && strncmp(label, kGlobalQueueLabelPrefix, sizeof(kGlobalQueueLabelPrefix) - 1) == 0;
}

/**
 * Starts tracking @c queue if it isn't tracked yet. Must be called with the lock that serializes
 * GREYDispatchQueueInterposer creation held.
 *
 * @return The tracking state of @c queue, or @c NULL if it can't be tracked.
 */
static GREYQueueTrackingState *StartTrackingQueue(dispatch_queue_t queue) {
  GREYQueueTrackingState *state = TrackingStateForQueue(queue);
  if (state) {
    return state;
  }
  if (!IsGlobalQueue(queue)) {
    state = (GREYQueueTrackingState *)calloc(1, sizeof(GREYQueueTrackingState));
    // The queue's reference is released by the queue-specific destructor when the queue is
    // destroyed.
    atomic_store_explicit(&state->referenceCount, 1, memory_order_relaxed);
    // Publish the calloc write (including pendingCalls) and referenceCount initialization to
    // TrackingStateForQueue and ReleaseTrackingState on other threads; TSAN models calloc as a
    // plain write and does not intercept dispatch_queue_set_specific (whereas global queues below
    // are published by the memory_order_release store to gTrackedGlobalQueueCount).
    GREY_TSAN_RELEASE(state);
    dispatch_queue_set_specific(queue, kGREYQueueTrackingStateKey, state, ReleaseTrackingState);
    return state;
  }
  int index = atomic_load_explicit(&gTrackedGlobalQueueCount, memory_order_relaxed);
  if (index < GREY_MAX_TRACKED_GLOBAL_QUEUES) {
    state = (GREYQueueTrackingState *)calloc(1, sizeof(GREYQueueTrackingState));
    // The table's reference is never released, because global queues are never destroyed.
    atomic_store_explicit(&state->referenceCount, 1, memory_order_relaxed);
    atomic_store_explicit(&gTrackedGlobalQueueStates[index], state, memory_order_relaxed);
    atomic_store_explicit(&gTrackedGlobalQueues[index], (__bridge void *)queue,
                          memory_order_relaxed);
    atomic_store_explicit(&gTrackedGlobalQueueCount, index + 1, memory_order_release);
  } else {
    NSLog(@"EarlGrey can't track more than %d global dispatch queues. Not tracking %s.",
          GREY_MAX_TRACKED_GLOBAL_QUEUES, dispatch_queue_get_label(queue));
  }
  return state;
}

/**
 * @return @c YES if a dispatch_after(_f) call that runs at @c when is within the max trackable
 *         delay from the global EarlGrey configuration.
 *
 * @note This sends Objective-C messages, so it must only be called for tracked queues.
 */
static BOOL IsTrackableDispatchAfterTime(dispatch_time_t when) {
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    gConfiguration = [NSClassFromString(@"GREYConfiguration") sharedConfiguration];
  });
  CFTimeInterval maxDelay =
      [gConfiguration doubleValueForConfigKey:kGREYConfigKeyDispatchAfterMaxTrackableDelay];
  return dispatch_time(DISPATCH_TIME_NOW, (int64_t)(maxDelay * NSEC_PER_SEC)) >= when;
}

#pragma mark - Tracked calls

/** The work of a tracked dispatch call: either a block or a function and its context. */
typedef struct {
  GREYQueueTrackingState *state;
  /** A raw pointer to the block to run, or @c NULL to run @c work with @c context instead. */
  void *block;
  dispatch_function_t work;
  void *context;
} GREYTrackedCall;

/** Counts a call as pending on @c state, until EndTrackedCall is called with the same state. */
static GREYQueueTrackingState *BeginTrackedCall(GREYQueueTrackingState *state) {
  atomic_fetch_add(&state->pendingCalls, 1);
  return RetainTrackingState(state);
}

static void EndTrackedCall(GREYQueueTrackingState *state) {
  atomic_fetch_sub(&state->pendingCalls, 1);
  ReleaseTrackingState(state);
}

/** Runs the work of @c call and ends its tracking. Doesn't free @c call or its block. */
static void RunTrackedCallWork(GREYTrackedCall *call) {
  if (call->block) {
    // This runs on the target queue, not in the caller of dispatch_*, so Objective-C is fine here.
    __unsafe_unretained dispatch_block_t block = (__bridge dispatch_block_t)call->block;
    block();
  } else {
    call->work(call->context);
  }
  EndTrackedCall(call->state);
}

/** A dispatch_function_t that runs a GREYTrackedCall created by NewAsyncTracked*Call. */
static void RunAsyncTrackedCall(void *context) {
  GREYTrackedCall *call = (GREYTrackedCall *)context;
  GREY_TSAN_ACQUIRE(call);
  RunTrackedCallWork(call);
  if (call->block) {
    _Block_release(call->block);
  }
  free(call);
}

/** A dispatch_function_t that runs a GREYTrackedCall on the caller's stack (for dispatch_sync). */
static void RunSyncTrackedCall(void *context) {
  GREYTrackedCall *call = (GREYTrackedCall *)context;
  GREY_TSAN_ACQUIRE(call);
  RunTrackedCallWork(call);
  GREY_TSAN_RELEASE(call);
}

/**
 * @return A heap-allocated GREYTrackedCall that runs @c block, to be run and freed by
 *         RunAsyncTrackedCall. The block is copied with _Block_copy, which is plain C.
 */
static GREYTrackedCall *NewAsyncTrackedBlockCall(GREYQueueTrackingState *state,
                                                 __unsafe_unretained dispatch_block_t block) {
  GREYTrackedCall *call = (GREYTrackedCall *)calloc(1, sizeof(GREYTrackedCall));
  call->state = BeginTrackedCall(state);
  call->block = _Block_copy((__bridge const void *)block);
  GREY_TSAN_RELEASE(call);
  return call;
}

/**
 * @return A heap-allocated GREYTrackedCall that runs @c work with @c context, to be run and freed
 *         by RunAsyncTrackedCall.
 */
static GREYTrackedCall *NewAsyncTrackedFunctionCall(GREYQueueTrackingState *state,
                                                    dispatch_function_t work, void *context) {
  GREYTrackedCall *call = (GREYTrackedCall *)calloc(1, sizeof(GREYTrackedCall));
  call->state = BeginTrackedCall(state);
  call->work = work;
  call->context = context;
  GREY_TSAN_RELEASE(call);
  return call;
}

#pragma mark - Interposed dispatch functions

__unused static void DispatchAfter(dispatch_time_t when, __unsafe_unretained dispatch_queue_t queue,
                                   __unsafe_unretained dispatch_block_t block) {
  GREYQueueTrackingState *state = TrackingStateForQueue(queue);
  if (state &&
      (!atomic_load_explicit(&gFilterSystemCallers, memory_order_acquire) ||
       ShouldTrackDispatch(__builtin_return_address(0), BlockInvokeAddress(block))) &&
      IsTrackableDispatchAfterTime(when)) {
    dispatch_after_f(when, queue, NewAsyncTrackedBlockCall(state, block), RunAsyncTrackedCall);
  } else {
    dispatch_after(when, queue, block);
  }
}

__unused static void DispatchAsync(__unsafe_unretained dispatch_queue_t queue,
                                   __unsafe_unretained dispatch_block_t block) {
  GREYQueueTrackingState *state = TrackingStateForQueue(queue);
  if (state && (!atomic_load_explicit(&gFilterSystemCallers, memory_order_acquire) ||
                ShouldTrackDispatch(__builtin_return_address(0), BlockInvokeAddress(block)))) {
    dispatch_async_f(queue, NewAsyncTrackedBlockCall(state, block), RunAsyncTrackedCall);
  } else {
    dispatch_async(queue, block);
  }
}

__unused static void DispatchSync(__unsafe_unretained dispatch_queue_t queue,
                                  __unsafe_unretained dispatch_block_t block) {
  GREYQueueTrackingState *state = TrackingStateForQueue(queue);
  if (state && (!atomic_load_explicit(&gFilterSystemCallers, memory_order_acquire) ||
                ShouldTrackDispatch(__builtin_return_address(0), BlockInvokeAddress(block)))) {
    // dispatch_sync doesn't return until the block has run, so it doesn't need to be copied.
    GREYTrackedCall call = {
        .state = BeginTrackedCall(state),
        .block = (__bridge void *)block,
    };
    // TSAN retains sync metadata on the stack address `&call` after this frame returns; subsequent
    // reuse of that stack slot can only inherit benign happens-before edges (false negatives, never
    // false positives).
    GREY_TSAN_RELEASE(&call);
    dispatch_sync_f(queue, &call, RunSyncTrackedCall);
    GREY_TSAN_ACQUIRE(&call);
  } else {
    dispatch_sync(queue, block);
  }
}

__unused static void DispatchAfterF(dispatch_time_t when,
                                    __unsafe_unretained dispatch_queue_t queue, void *context,
                                    dispatch_function_t work) {
  GREYQueueTrackingState *state = TrackingStateForQueue(queue);
  if (state &&
      (!atomic_load_explicit(&gFilterSystemCallers, memory_order_acquire) ||
       ShouldTrackDispatch(__builtin_return_address(0),
                           FunctionPointerAddress((const void *)work))) &&
      IsTrackableDispatchAfterTime(when)) {
    dispatch_after_f(when, queue, NewAsyncTrackedFunctionCall(state, work, context),
                     RunAsyncTrackedCall);
  } else {
    dispatch_after_f(when, queue, context, work);
  }
}

__unused static void DispatchAsyncF(__unsafe_unretained dispatch_queue_t queue, void *context,
                                    dispatch_function_t work) {
  GREYQueueTrackingState *state = TrackingStateForQueue(queue);
  if (state && (!atomic_load_explicit(&gFilterSystemCallers, memory_order_acquire) ||
                ShouldTrackDispatch(__builtin_return_address(0),
                                    FunctionPointerAddress((const void *)work)))) {
    dispatch_async_f(queue, NewAsyncTrackedFunctionCall(state, work, context), RunAsyncTrackedCall);
  } else {
    dispatch_async_f(queue, context, work);
  }
}

__unused static void DispatchSyncF(__unsafe_unretained dispatch_queue_t queue, void *context,
                                   dispatch_function_t work) {
  GREYQueueTrackingState *state = TrackingStateForQueue(queue);
  if (state && (!atomic_load_explicit(&gFilterSystemCallers, memory_order_acquire) ||
                ShouldTrackDispatch(__builtin_return_address(0),
                                    FunctionPointerAddress((const void *)work)))) {
    GREYTrackedCall call = {
        .state = BeginTrackedCall(state),
        .work = work,
        .context = context,
    };
    // TSAN retains sync metadata on the stack address `&call` after this frame returns; subsequent
    // reuse of that stack slot can only inherit benign happens-before edges (false negatives, never
    // false positives).
    GREY_TSAN_RELEASE(&call);
    dispatch_sync_f(queue, &call, RunSyncTrackedCall);
    GREY_TSAN_ACQUIRE(&call);
  } else {
    dispatch_sync_f(queue, context, work);
  }
}

/** Statically interpose the symbols for dispatch queues. Must be done like this inside a dylib. */
DYLD_INTERPOSE(DispatchAfter, dispatch_after);
DYLD_INTERPOSE(DispatchAsync, dispatch_async);
DYLD_INTERPOSE(DispatchSync, dispatch_sync);
DYLD_INTERPOSE(DispatchAfterF, dispatch_after_f);
DYLD_INTERPOSE(DispatchAsyncF, dispatch_async_f);
DYLD_INTERPOSE(DispatchSyncF, dispatch_sync_f);

#pragma mark - GREYDispatchQueueInterposer

@interface GREYDispatchQueueInterposer ()
/**
 * @return An initialized GREYDispatchQueueInterposer for the specific queue.
 *
 * @param queue The dispatch queue to be interposed. Cannot be nil. A weak reference is kept for
 *              this queue.
 * @param state The tracking state of @c queue. The interposer takes a reference to it.
 */
- (instancetype)initWithDispatchQueue:(nonnull dispatch_queue_t)queue
                        trackingState:(GREYQueueTrackingState *)state;
@end

@implementation GREYDispatchQueueInterposer {
  __weak dispatch_queue_t _interposedQueue;
  GREYQueueTrackingState *_trackingState;
}

+ (instancetype)interposeDispatchQueue:(dispatch_queue_t)queue {
  // Used to return the same GREYDispatchQueueInterposer for a queue while it is alive. Both entries
  // are weakly held. This is only used here, never from the interposed dispatch functions.
  static NSMapTable *interposers;
  static dispatch_once_t token = 0;
  dispatch_once(&token, ^{
    interposers = [NSMapTable weakToWeakObjectsMapTable];
  });
  @synchronized(interposers) {
    GREYDispatchQueueInterposer *interposer = [interposers objectForKey:queue];
    if (!interposer) {
      GREYQueueTrackingState *state = StartTrackingQueue(queue);
      if (!state) {
        // The queue can't be tracked. Callers expect a non-nil interposer (a nil one would never
        // report idle), so give it a tracking state that isn't attached to the queue. It always
        // reports idle, and it is freed when the interposer releases its reference.
        state = (GREYQueueTrackingState *)calloc(1, sizeof(GREYQueueTrackingState));
      }
      interposer = [[GREYDispatchQueueInterposer alloc] initWithDispatchQueue:queue
                                                                trackingState:state];
      [interposers setObject:interposer forKey:queue];
    }
    return interposer;
  }
}

- (instancetype)initWithDispatchQueue:(dispatch_queue_t)queue
                        trackingState:(GREYQueueTrackingState *)state {
  self = [super init];
  if (self) {
    _interposedQueue = queue;
    _trackingState = RetainTrackingState(state);
  }
  return self;
}

- (void)dealloc {
  ReleaseTrackingState(_trackingState);
}

- (NSString *)description {
  return [NSString stringWithFormat:@"Calls are still being tracked (unfulfilled) on the dispatch"
                                    @"queue: %@.\n"
                                    @"dispatch_sync, dispatch_sync_f, dispatch_async, "
                                    @"dispatch_async_f, dispatch_after, dispatch_after_f",
                                    _interposedQueue];
}

- (BOOL)isIdleNow {
  return atomic_load(&_trackingState->pendingCalls) == 0;
}

- (BOOL)isTrackingALiveQueue {
  return _interposedQueue != nil;
}

+ (BOOL)grey_shouldTrackCallerAddress:(uintptr_t)callerAddress workAddress:(uintptr_t)workAddress {
  EnsureAppImageTextRangesInitialized();
  return ShouldTrackDispatch((void *)GREY_STRIP_FUNCTION_PTR(callerAddress),
                             workAddress ? GREY_STRIP_FUNCTION_PTR((const void *)workAddress) : 0);
}

+ (BOOL)grey_shouldTrackCallerAddress:(uintptr_t)callerAddress block:(dispatch_block_t)block {
  EnsureAppImageTextRangesInitialized();
  return ShouldTrackDispatch((void *)GREY_STRIP_FUNCTION_PTR(callerAddress),
                             BlockInvokeAddress(block));
}

+ (BOOL)grey_filterSystemCallersForTesting {
  return atomic_load_explicit(&gFilterSystemCallers, memory_order_acquire);
}

+ (void)grey_setFilterSystemCallersForTesting:(BOOL)enabled {
  if (enabled) {
    EnsureAppImageTextRangesInitialized();
  }
  atomic_store_explicit(&gFilterSystemCallers, (bool)enabled, memory_order_release);
}

@end
