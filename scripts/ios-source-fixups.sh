#!/bin/sh
# iOS cross-compile source fixups for the Node.js tree.
# Applied after clone, before configure. Accumulates targeted deltas for iOS-SDK
# mismatches in Node's bundled deps (cheaper + more version-robust than .patch files).
set -eux
SRC="${1:?usage: ios-source-fixups.sh <node-src-dir>}"
cd "$SRC"

# --- gyp make generator: drop GNU --start-group/--end-group ---
# For flavor=="ios" the make generator uses the Linux link template, which wraps the
# static libs in `-Wl,--start-group ... -Wl,--end-group`. Apple's ld64 (used for BOTH the
# macOS host tools and the iOS target on the runner) rejects those flags AND doesn't need
# them — it resolves archives with a global view, so circular deps are fine without a
# group. Strip them from every link template. This is far less invasive than remapping the
# flavor (which shifts obj.host lib paths and breaks the js2c host link).
python3 - "tools/gyp/pylib/gyp/generator/make.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
orig = s
s = s.replace(" -Wl,--start-group", "").replace(" -Wl,--end-group", "")
if s == orig:
    raise SystemExit("make.py --start-group strip matched nothing — Node layout changed?")
open(p, "w").write(s)
print("fixup: stripped -Wl,--start-group/--end-group from gyp make link templates")
PY

# --- Node crypto: macOS-only keychain CA reader ---
# src/crypto/crypto_context.cc guards its macOS system-keychain cert reader with
# `#ifdef __APPLE__`, but it uses SecTrustSettings* — a macOS-only Security API absent on
# iOS (where __APPLE__ is still defined). Narrow the guard to TARGET_OS_OSX so it's
# excluded on iOS. We don't need it: Node's bundled Mozilla roots handle TLS.
python3 - "src/crypto/crypto_context.cc" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
orig = s
if "TargetConditionals.h" not in s:
    s = "#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n" + s
s = s.replace("#ifdef __APPLE__", "#if defined(__APPLE__) && TARGET_OS_OSX")
if s == orig:
    raise SystemExit("crypto_context.cc fixup matched nothing — Node layout changed?")
open(f, "w").write(s)
print("fixup: crypto_context.cc macOS keychain code guarded with TARGET_OS_OSX")
PY

# --- link Darwin frameworks on iOS ---
# Frameworks are normally declared via xcode_settings.OTHER_LDFLAGS, which the gyp *make*
# generator only applies for flavor=="mac" — so flavor=="ios" links nothing. Abseil's tz
# lookup (via V8) needs CoreFoundation (_CFRelease/_CFTimeZone* etc.), and other deps want
# CoreServices/Security. Inject them as plain link_settings.libraries in target_defaults
# (honored by any flavor, applied to every linked target). All exist on the iOS SDK.
python3 - "common.gypi" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
anchor = "['OS==\"mac\"', {\n        'defines': ['_DARWIN_USE_64_BIT_INODE=1'],"
inject = ("['OS==\"ios\"', {\n"
          "        'link_settings': { 'libraries': [\n"
          "          '-framework CoreFoundation',\n"
          "          '-framework CoreServices',\n"
          "          '-framework Security',\n"
          "        ] },\n"
          "      }],\n"
          "      ") + anchor
if anchor not in s:
    raise SystemExit("common.gypi anchor not found — Node layout changed?")
if "OS==\"ios\"" not in s:
    s = s.replace(anchor, inject, 1)
open(f, "w").write(s)
print("fixup: common.gypi links CoreFoundation/CoreServices/Security on iOS")
PY

# --- V8: don't use MAP_JIT on iOS ---
# platform-posix.cc requests MAP_JIT pages for all Darwin. On the A9 MAP_JIT returns EINVAL
# (it's an A11+/APRR feature), so we exclude iOS and let V8 fall back to plain anonymous
# pages that our mprotect W^X mechanism (below) can flip. iOS-only.
python3 - "deps/v8/src/base/platform/platform-posix.cc" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
orig = s
s = s.replace(
    "#if V8_OS_DARWIN\n  // MAP_JIT is required to obtain writable and executable pages when the",
    "#if V8_OS_DARWIN && !defined(V8_OS_IOS)\n  // MAP_JIT is required to obtain writable and executable pages when the",
)
if s == orig:
    raise SystemExit("V8 MAP_JIT fixup matched nothing — V8 layout changed?")
open(f, "w").write(s)
print("fixup: V8 no longer uses MAP_JIT on iOS (falls back to plain pages + mprotect W^X)")
PY

# --- V8: full JIT on pre-APRR iOS (A9/A10) via mprotect W^X ---
# V8 only WRAPS its code-space writes (allocation, free-list, GC, patching) in
# "make-writable-first" scopes when V8_HAS_PTHREAD_JIT_WRITE_PROTECT is set — which
# build_config.h hard-codes OFF for real iOS devices (on only for macOS + iOS simulator).
# With it off, V8 assumes code memory is permanently RWX and writes unguarded; those writes
# then fault the instant a page is RX (observed on-device: EXC_BAD_ACCESS code=2, a WRITE
# fault, in FreeListManyCachedFastPathBase::Allocate during Sparkplug code allocation).
# Fix, 4 files:
#   (A) turn the macro ON for iOS device too -> activates ALL of V8's write wrapping
#       (the machinery is already correct for APRR Macs; it was just switched off).
#   (B/C) reroute the actual flip primitive from pthread_jit_write_protect_np (a no-op on
#       the A9) to mprotect over the registered code range.
#   (D) register that bounded code region, and skip the macOS-only RWX code-range setup on
#       iOS (iOS rejects RWX; committed code pages start RW).
# Run node --predictable so the process-wide mprotect flip has no W^X race with a
# background compiler thread.
python3 - <<'PY'
def patch(path, anchor, inject):
    s = open(path).read()
    if anchor not in s:
        raise SystemExit("anchor NOT found in " + path + " :: " + repr(anchor[:70]))
    open(path, "w").write(s.replace(anchor, inject, 1))

# (A) build_config.h: enable the pthread-JIT-write-protect macro on iOS device too.
patch("deps/v8/src/base/build_config.h",
'''#if defined(V8_HOST_ARCH_ARM64) && defined(V8_OS_MACOS)
#define V8_HAS_PTHREAD_JIT_WRITE_PROTECT 1''',
'''#if defined(V8_HOST_ARCH_ARM64) && \
    (defined(V8_OS_MACOS) || defined(V8_OS_IOS))
#define V8_HAS_PTHREAD_JIT_WRITE_PROTECT 1''')

# (B) platform.h: declare RegisterJitRange alongside SetJitWriteProtected.
patch("deps/v8/src/base/platform/platform.h",
'''#if V8_HAS_PTHREAD_JIT_WRITE_PROTECT
V8_BASE_EXPORT void SetJitWriteProtected(int enable);
#endif''',
'''#if V8_HAS_PTHREAD_JIT_WRITE_PROTECT
V8_BASE_EXPORT void SetJitWriteProtected(int enable);
#if defined(V8_OS_IOS)
V8_BASE_EXPORT void RegisterJitRange(void* base, size_t size);
#endif
#endif''')

# (C) platform-darwin.cc: on iOS the flip is done directly with mprotect (exactly
# what the on-device probe validated) over the registered range. The stock definition
# is guarded to NON-iOS; add the iOS one after its #endif.
patch("deps/v8/src/base/platform/platform-darwin.cc",
'''V8_BASE_EXPORT void SetJitWriteProtected(int enable) {
  pthread_jit_write_protect_np(enable);
}

#pragma clang diagnostic pop
#endif''',
'''V8_BASE_EXPORT void SetJitWriteProtected(int enable) {
  pthread_jit_write_protect_np(enable);
}

#pragma clang diagnostic pop
#endif
#if V8_HAS_PTHREAD_JIT_WRITE_PROTECT && defined(V8_OS_IOS)
// Real iOS arm64 (A9/A10) enforces W^X even for dynamic-codesigning processes:
// pthread_jit_write_protect_np is a no-op and an RWX request is silently
// downgraded to RW. So flip each registered code range RW<->RX via mprotect.
// There are SEVERAL such ranges: the JS code range (registered in code-range.cc)
// and every committed WASM code region (registered in wasm-code-manager.cc) --
// WASM has its own code space that the single JS range does not cover, so a
// one-range flip leaves WASM pages RW and their jump table faults on execute.
// Nesting is handled by RwxMemoryWriteScope, which calls this only at the
// outermost level. Run node --predictable --single-threaded so the process-wide
// flip has no W^X race with a background compiler thread.
namespace {
struct JitRange {
  void* base;
  size_t size;
};
constexpr int kMaxJitRanges = 256;
JitRange g_jit_ranges[kMaxJitRanges];
int g_jit_range_count = 0;
}  // namespace
V8_BASE_EXPORT void RegisterJitRange(void* base, size_t size) {
  if (base == nullptr || size == 0) return;
  for (int i = 0; i < g_jit_range_count; i++) {
    if (g_jit_ranges[i].base == base) {
      g_jit_ranges[i].size = size;
      return;
    }
  }
  if (g_jit_range_count < kMaxJitRanges) {
    g_jit_ranges[g_jit_range_count].base = base;
    g_jit_ranges[g_jit_range_count].size = size;
    g_jit_range_count++;
  }
}
V8_BASE_EXPORT void SetJitWriteProtected(int enable) {
  int prot = enable ? (PROT_READ | PROT_EXEC) : (PROT_READ | PROT_WRITE);
  for (int i = 0; i < g_jit_range_count; i++) {
    // Best-effort: a registered range can be unmapped during isolate/heap
    // teardown while still listed here, after which mprotect fails harmlessly
    // (observed on-device: a CHECK_EQ abort in Heap::TearDown *after* the script
    // ran fine). The flip is proven to succeed for live ranges during operation,
    // so on failure just drop the now-freed range instead of aborting.
    if (mprotect(g_jit_ranges[i].base, g_jit_ranges[i].size, prot) != 0) {
      g_jit_ranges[i] = g_jit_ranges[--g_jit_range_count];
      i--;
    }
  }
}
#endif''')

# (D0) code-range.cc: pull in platform.h so ::v8::base::RegisterJitRange is
# declared (allocation.h, already included, does not transitively provide it).
patch("deps/v8/src/heap/code-range.cc",
'''#include "src/utils/allocation.h"''',
'''#include "src/utils/allocation.h"
#include "src/base/platform/platform.h"''')

# (D) code-range.cc: Node 26 already skips the RWX pre-commit on iOS
# (#if !defined(V8_OS_WIN) && !defined(V8_OS_IOS)); register the bounded code
# region for the mprotect flip before InitReservation returns.
patch("deps/v8/src/heap/code-range.cc",
'''    if (!params.page_allocator->DiscardSystemPages(base, size)) return false;
  }
#endif  // !defined(V8_OS_WIN)

  return true;
}''',
'''    if (!params.page_allocator->DiscardSystemPages(base, size)) return false;
  }
#endif  // !defined(V8_OS_WIN)
#if defined(V8_OS_IOS)
  ::v8::base::RegisterJitRange(
      reinterpret_cast<void*>(page_allocator_->begin()),
      page_allocator_->size());
#endif

  return true;
}''')

# (E) wasm-code-manager.cc: WASM has its OWN code space, committed in
# WasmCodeManager::Commit via RecommitPages(kReadWriteExecute). On iOS that RWX
# request is silently downgraded to RW, so WASM code is never executable.
# Commit RW on iOS and register the region with the same mprotect W^X flip.
patch("deps/v8/src/wasm/wasm-code-manager.cc",
'''  bool success = GetPageAllocator()->RecommitPages(
      reinterpret_cast<void*>(region.begin()), region.size(),
      PageAllocator::kReadWriteExecute);''',
'''#if defined(V8_OS_IOS)
  bool success = GetPageAllocator()->RecommitPages(
      reinterpret_cast<void*>(region.begin()), region.size(),
      PageAllocator::kReadWrite);
  if (success) {
    ::v8::base::RegisterJitRange(reinterpret_cast<void*>(region.begin()),
                                 region.size());
  }
#else
  bool success = GetPageAllocator()->RecommitPages(
      reinterpret_cast<void*>(region.begin()), region.size(),
      PageAllocator::kReadWriteExecute);
#endif''')

# (F) backing-store.cc: iOS refuses V8's multi-GB WASM guard-region reservation
# (kFullGuardSize64 = 32GB / kFullGuardSize32 = 10GB), so WebAssembly.Memory can't
# allocate at all -> undici's llhttp throws "Cannot allocate Wasm memory" and fetch
# is dead (which breaks OpenClaw). Force guard regions OFF on iOS: the reservation
# then shrinks to the memory's byte capacity. Pair with --wasm-enforce-bounds-checks
# (explicit bounds checks in codegen) and --wasm-max-mem-pages=<cap> (so an unbounded
# memory reserves the cap, not 4GB).
patch("deps/v8/src/objects/backing-store.cc",
'''  bool has_guard_regions =
      trap_handler::IsTrapHandlerEnabled() &&
      (wasm_memory == WasmMemoryFlag::kWasmMemory32 ||
       (is_wasm_memory64 && v8_flags.wasm_memory64_trap_handling));''',
'''#if defined(V8_OS_IOS)
  // iOS refuses the multi-GB guard-region reservation; disable guard regions so a
  // WASM memory reserves only its byte capacity. Run with --wasm-enforce-bounds-checks
  // so codegen emits explicit bounds checks instead of relying on the (absent) guard.
  bool has_guard_regions = false;
#else
  bool has_guard_regions =
      trap_handler::IsTrapHandlerEnabled() &&
      (wasm_memory == WasmMemoryFlag::kWasmMemory32 ||
       (is_wasm_memory64 && v8_flags.wasm_memory64_trap_handling));
#endif''')

print("fixup: iOS full-JIT via mprotect W^X + WASM guard-region off (multi-range flip; JS+WASM code regions; backing-store; build_config/platform.h/platform-darwin/code-range/wasm-code-manager/backing-store)")
PY

# --- std::to_chars is iOS 16.3+ in libc++; deployment target is iOS 15 ---
# Node 26 uses it in src/json_utils.h and V8's profiler output-stream-writer.h.
# Replace with snprintf/to_string equivalents (valid on host tools too).
python3 - <<'PYEOF'
def patch(path, anchor, inject):
    s = open(path).read()
    if anchor not in s:
        raise SystemExit("anchor NOT found in " + path + " :: " + repr(anchor[:70]))
    open(path, "w").write(s.replace(anchor, inject, 1))

patch("src/json_utils.h",
"""#include <charconv>""",
"""#include <cstdio>""")

patch("src/json_utils.h",
"""      char buffer[128];
      std::to_chars_result result;
      if constexpr (std::is_floating_point_v<T>) {
        result = std::to_chars(buffer,
                               buffer + sizeof(buffer),
                               number,
                               std::chars_format::general,
                               6);
      } else {
        result = std::to_chars(buffer, buffer + sizeof(buffer), number);
      }
      string_out_->append(buffer, result.ptr);""",
"""      char buffer[128];
      if constexpr (std::is_floating_point_v<T>) {
        int len = std::snprintf(buffer, sizeof(buffer), "%.6g",
                                static_cast<double>(number));
        string_out_->append(buffer, buffer + len);
      } else {
        *string_out_ += std::to_string(number);
      }""")

patch("deps/v8/src/profiler/output-stream-writer.h",
"""  template <typename T>
  void AddNumber(T n) {
    std::to_chars_result result =
        std::to_chars(chunk_.begin() + chunk_pos_, chunk_.end(), n);
    if (V8_LIKELY(result.ec == std::errc{})) {
      chunk_pos_ = static_cast<int>(result.ptr - chunk_.begin());
      MaybeWriteChunk();
    } else {
      // Expected to be the only possible reason for `to_chars` to fail.
      CHECK(result.ec == std::errc::value_too_large);
      // Write the current chunk and try again if we haven't already.
      CHECK_WITH_MSG(chunk_pos_ > 0,
                     "Chunk size insufficient to serialize number");
      WriteChunk();
      AddNumber(n);
    }
  }""",
"""  template <typename T>
  void AddNumber(T n) {
    // std::to_chars is iOS 16.3+ in libc++; deployment target is iOS 15.
    std::string str = std::to_string(n);
    AddString(str.c_str());
  }""")
print("fixup: std::to_chars replaced for iOS 15 deployment target")
PYEOF

# --- c-ares ---
# Node's cares.gyp uses config/darwin for both mac and ios, but the iOS SDK does NOT
# ship <sys/random.h> (it has arc4random_buf instead). Undef the header macro so
# ares_rand.c falls back to arc4random_buf (HAVE_ARC4RANDOM_BUF is already defined).
if grep -q '#define HAVE_SYS_RANDOM_H 1' deps/cares/config/darwin/ares_config.h; then
  sed -i.bak 's|#define HAVE_SYS_RANDOM_H 1|/* undef HAVE_SYS_RANDOM_H (iOS SDK lacks it) */|' \
    deps/cares/config/darwin/ares_config.h
  echo "fixup: c-ares HAVE_SYS_RANDOM_H undef'd"
fi

echo "ios-source-fixups: done"
