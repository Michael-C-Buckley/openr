# OpenR Nix Flake — Build & Packaging Notes

These notes document how the Nix flake builds OpenR's main package (the `openr`
binary) and, crucially, *why* each non-obvious build and dependency decision was
made. They correspond to the `facebook/openr` checkout at commit `c2968c9`
(2026-06-24).

The build lives in [flake.nix](../flake.nix), [nix/openr.nix](openr.nix) and
[nix/fb-overlay.nix](fb-overlay.nix); the pinned dependency sources are managed
by nvfetcher via [nix/nvfetcher.toml](nvfetcher.toml) (prefetched into
`nix/_sources/`).

```bash
nix build .#openr -L          # build the openr package
nix run  .#openr -- --help    # run it
```

OpenR is **Linux-only**: it pulls in netlink headers (`<linux/rtnetlink.h>`) and
`boost.fiber`, and upstream no-ops every non-Linux build. The flake therefore
offers only `x86_64-linux` and `aarch64-linux`.

## 1. Flake design

- `nixpkgs` is pinned via `flake.lock` (nixpkgs-unstable).
- Outputs: `packages.{x86_64-linux,aarch64-linux}.{openr,default}`, the six
  re-pinned Meta libraries (exposed for incremental, bottom-up debugging),
  `devShells`, `overlays.default`, `formatter`.
- nixpkgs is imported **with the Meta-stack pin overlay** applied
  (`import nixpkgs { overlays = [ (import ./nix/fb-overlay.nix) ]; }`), so
  `callPackage ./nix/openr.nix` automatically receives the pinned
  folly/fbthrift/fb303/fizz/wangle/mvfst.
- `src` is filtered with `lib.fileset` to only what CMake consumes:
  `CMakeLists.txt`, `FBGenCMakeBuildInfo.cmake`, `ThriftLibrary.cmake`,
  `build/`, `configerator/`, `openr/`. `configerator/` is **required** — CMake
  builds `routing_policy.thrift` / `vip_service_config.thrift` from it.
- The package itself (`nix/openr.nix`) is a normal `stdenv.mkDerivation` CMake
  build.

## 2. Dependency mapping

OpenR's CMake needs: boost (incl. fiber), folly, fbthrift (+ its `thrift1`
compiler), fb303, fizz, wangle, mvfst, fmt, gflags, glog, re2, libsodium, zstd,
snappy, xxhash, double-conversion, libevent, openssl, range-v3, gtest/gmock.

Several arrive transitively through nixpkgs propagation, so they are **not**
listed explicitly (doing so risks version conflicts):

- `folly` → propagates **boost, fmt**
- `fbthrift` → propagates **mvfst, xxhash**, and provides the `thrift1` compiler
- `fizz` → propagates **folly, libsodium, zlib**

The thrift codegen (`build/fbcode_builder/CMake/FBThriftCppLibrary.cmake`) uses
`FBTHRIFT_COMPILER` / `FBTHRIFT_INCLUDE_DIR` from `find_package(FBThrift)`, and
the generated libs link `mvfst::mvfst_server*` (resolved via fbthrift).

## 3. Build fixes in `nix/openr.nix`

These are independent of the dependency version pinning (§4) and are needed
regardless:

1. **`CMAKE_POLICY_VERSION_MINIMUM=3.5`** (cmakeFlags) — OpenR's
   `cmake_minimum_required(VERSION 3.2)` is rejected by modern CMake.
2. **Drop the Boost `system` component** (postPatch) — Boost.System is
   header-only now and nixpkgs ships no `boost_system` CMake config, so
   `find_package(Boost COMPONENTS system ...)` fails. Headers still arrive via
   `Boost::headers`; there is nothing to link.
3. **`CMAKE_CXX_STANDARD` 17 → 20** (postPatch) — the pinned fbthrift's
   `Thrift.h` `static_assert`s on `FOLLY_CPLUSPLUS >= 202002L`. OpenR hard-sets
   17 via a plain `set()`, which overrides any `-D` cache flag, so it must be
   patched in the source.
4. **Add `#include <gflags/gflags.h>` to `openr/common/OpenrProfiler.h`**
   (postPatch) — it uses the gflags `DECLARE_bool()` macro at file scope but
   relied on a transitive gflags include that the newer pinned folly no longer
   pulls in.
5. **RPATH + `nix run`**: `CMAKE_INSTALL_RPATH=$out/lib`,
   `CMAKE_INSTALL_RPATH_USE_LINK_PATH=ON`, and a postInstall that symlinks the
   installed `openr_bin` daemon to `openr` (in both `sbin` and `bin`) so
   `nix run` and `meta.mainProgram` resolve.

> The pinned fbthrift **defines and requires** the
> `@thrift.AllowUnsafeNonSealedKeyType` annotation, so — unlike against the
> older cached fbthrift — it must **not** be stripped from
> `openr/if/Types.thrift`.

## 4. Meta C++ stack: pinned to OpenR's commits

nixpkgs ships folly/fbthrift/fb303/fizz/wangle/mvfst as a mutually compatible
set, but the binary-cache snapshot (`2026.01.19.00`) lags this OpenR checkout by
~5 months. That skew breaks compilation against newer APIs.
[nix/fb-overlay.nix](fb-overlay.nix) fixes it by re-pinning all six libraries to
the exact commits OpenR depends on.

### Why match versions instead of patching the source

With the cached `2026.01.19.00` fbthrift, OpenR fails to compile:

```
openr/kvstore/KvStore-inl.h: 'apache::thrift::transport::THeader'
  has no member named 'setPreCompressedAlgorithm'
```

`setPreCompressedAlgorithm(CompressionAlgorithm::ZSTD)` marks an **already-
compressed** payload so the receiver decompresses without re-compressing. The
old fbthrift only has `setTransform` / `setDesiredCompressionConfig`, which would
**compress again** → over a Rocket channel there is no safe backport. The caller
(`preCompressed=true`) is production KvStore flooding, so patching it out would
silently corrupt peer sync at runtime. Matching versions is the only correct
fix. (An earlier thrift-IDL skew — the `AllowUnsafeNonSealedKeyType` annotation
— had the same root cause.)

### Pinned revisions

The commits are OpenR's own pins, recorded in
`build/deps/github_hashes/facebook/*-rev.txt` and
`build/deps/github_hashes/facebookincubator/fizz-rev.txt`. They are mirrored into
[nvfetcher.toml](nvfetcher.toml), and
[nvfetcher](https://github.com/berberman/nvfetcher) prefetches each commit into
`nix/_sources/generated.nix` (rev + sha256), so source hashes are never computed
or pasted by hand. After OpenR bumps a dependency, update the commit(s) and
regenerate from the repo root:

```bash
nix run nixpkgs#nvfetcher -- -c nix/nvfetcher.toml -o nix/_sources
```

| package  | GitHub repo            | rev                                        |
| -------- | ---------------------- | ------------------------------------------ |
| folly    | facebook/folly         | `f27ba1719135398dffae9a65c5a5a7c20aa39aeb` |
| fbthrift | facebook/fbthrift      | `49e102f6af2a18a76090ef4385eadf499cd8e73a` |
| fb303    | facebook/fb303         | `83f4175cc2fd45b36b87f4e73f794ee7e1a7612b` |
| wangle   | facebook/wangle        | `2d0ae45400a9480bc3405570479fdf501163549d` |
| mvfst    | facebook/mvfst         | `87d9a4056ad1d4222dba55d7bef6ab86f8629d5e` |
| fizz     | facebookincubator/fizz | `746435123bcfccd817f4214757d21184a2c72878` |

### How the overlay works

`overrideAttrs` only changes a derivation's attributes, so to rebuild each
library *against the other pinned libraries* the overlay must also use
`.override { ... }` to repoint its function arguments, then `.overrideAttrs` to
swap `src`/`version`. The inter-dependency wiring is:

- folly: no Meta deps
- fizz: ← folly
- wangle, mvfst: ← folly, fizz
- fbthrift: ← folly, fizz, wangle, mvfst
- fb303: ← folly, fbthrift, fizz, wangle

All six set `doCheck = false` — they are consumed purely as libraries, and this
avoids the heavy/flaky upstream test suites. Each `src` is taken from the
nvfetcher-generated `nix/_sources/generated.nix` (see *Pinned revisions* above);
the overlay only sets `version` and the recipe tweaks. When adjusting a pin,
verify each derivation's real `.override` argument names with
`nix edit nixpkgs#<pkg>`.

## 5. Patch/recipe drift resolved in the overlay

The Jan-2026 nixpkgs recipes carry patches that no longer apply to (or are no
longer needed by) the Jun-2026 sources. The overlay prunes them precisely:

- **All `glog-0.7.patch`es are obsolete** and were dropped: every Jun-2026
  source bundles `build/fbcode_builder/CMake/FindGlog.cmake`, which defines the
  `glog::glog` target (with `GLOG_USE_GLOG_EXPORT`) and sets `GLOG_LIBRARIES`,
  so `find_package(Glog)` works natively against nixpkgs glog 0.7.1.
- **folly**: keep only `install-test-certs.patch`; drop `char_traits.patch`
  (libcxx test-only), `folly-fix-glog-0.7.patch`, `memset-memcpy-aarch64.patch`
  (aarch64-only) and the ASAN `fetchpatch2` (already merged upstream).
- **fbthrift**: keep only `remove-cmake-install-rpath.patch`; drop the
  Darwin-only `scrub-build-directory` patch and the `.tcch`→`.tcc` `postPatch`
  (already fixed upstream, so `--replace-fail` would error).
- **mvfst**: add `openssl` to `buildInputs` (new
  `find_package(OpenSSL REQUIRED)`); drop the test-only `bin` output (empty when
  `BUILD_TESTS=off`) and the `install(TARGETS mvfst_test_utils)` `postPatch`.

## 6. Gotchas

- `xxhash` is the correct nixpkgs attr (`xxHash` is a deprecated alias).
- folly and fbthrift are heavy to compile; give the build plenty of cores/RAM.
