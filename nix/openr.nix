# Package derivation for OpenR (Open Routing).
#
# OpenR is built with CMake and links against Meta's C++ stack (folly,
# fbthrift, fb303, fizz, wangle, mvfst). nixpkgs ships these as a mutually
# compatible set, so we reuse them rather than rebuilding from getdeps.
#
# NOTE: OpenR is Linux-only. It pulls in Linux kernel headers (netlink,
# <linux/rtnetlink.h>, ...) and boost.fiber, and upstream marks every
# non-Linux build as a no-op. meta.platforms reflects that.
{
  lib,
  stdenv,
  cmake,
  ninja,
  pkg-config,

  # Meta C++ stack. Each of these propagates an ABI-matched set of transitive
  # dependencies, which is why a few "obvious" libraries are absent below:
  #   folly    -> boost, fmt
  #   fbthrift -> mvfst, xxhash   (also provides the `thrift1` compiler)
  #   fizz     -> folly, libsodium, zlib
  folly,
  fbthrift,
  fb303,
  fizz,
  wangle,
  mvfst,

  # Direct dependencies referenced by OpenR's CMakeLists that are not
  # propagated by the libraries above.
  gflags,
  glog,
  snappy,
  re2,
  range-v3,
  xxhash,
  double-conversion,
  libevent,
  libsodium,
  zstd,
  openssl,
  gtest,

  # Provided by the flake (filtered source tree + version string).
  src,
  version ? "0-unstable-2026-06-27",

  # Build metadata recorded in the binary's BuildInfo (printed by `openr` at
  # startup). `builtBy` defaults to the Nix interpreter + target architecture;
  # the flake supplies `buildRevision`/`buildTimeEpoch` from its own git
  # revision, since the build sandbox has no .git of its own.
  builtBy ? "Nix ${builtins.nixVersion} (${stdenv.hostPlatform.system})",
  buildRevision ? "unknown",
  buildTimeEpoch ? null,
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "openr";
  inherit version src;

  # Boost.System became header-only in modern Boost, so nixpkgs ships no
  # `boost_system` CMake config; find_package(Boost COMPONENTS system ...) then
  # fails. Drop the redundant component — its headers still arrive transitively
  # via Boost::headers, and there is no library to link.
  #
  # The pinned fbthrift/folly require C++20 (Thrift.h static_asserts on
  # FOLLY_CPLUSPLUS >= 202002L), but OpenR's CMakeLists still hard-sets the
  # standard to 17 via a plain set(), which overrides any -D cache flag. Bump it.
  postPatch = ''
    substituteInPlace CMakeLists.txt \
      --replace-fail "system thread context filesystem program_options regex" \
                     "thread context filesystem program_options regex" \
      --replace-fail "set(CMAKE_CXX_STANDARD 17)" \
                     "set(CMAKE_CXX_STANDARD 20)"

    # OpenrProfiler.h uses the gflags DECLARE_bool() macro at file scope but
    # relies on a transitive gflags include that the pinned (newer) folly no
    # longer pulls in, so it fails to compile with "expected constructor,
    # destructor, or type conversion". Include gflags explicitly.
    substituteInPlace openr/common/OpenrProfiler.h \
      --replace-fail "#include <re2/re2.h>" \
                     "#include <gflags/gflags.h>
#include <re2/re2.h>"

    # FBGenCMakeBuildInfo.cmake records "Build Revision" via `git rev-parse` in
    # the source tree, but the flake builds from a filtered checkout with no
    # .git, so it falls back to "unknown". Take the revision from the
    # $OPENR_BUILD_REVISION environment variable (exported in preConfigure).
    substituteInPlace FBGenCMakeBuildInfo.cmake \
      --replace-fail 'set(build_rev "unknown")' \
                     'set(build_rev "$ENV{OPENR_BUILD_REVISION}")'
  '';

  # Record build metadata in the binary's BuildInfo (printed by `openr` at
  # startup). FBGenCMakeBuildInfo.cmake reads these from the build environment:
  #   $USER                 -> "Built by"       (Nix interpreter + architecture)
  #   $SOURCE_DATE_EPOCH    -> "Built on"        (CMake string(TIMESTAMP) honors
  #                                               it; otherwise it is the 1980
  #                                               reproducible-build default)
  #   $OPENR_BUILD_REVISION -> "Build Revision"
  preConfigure =
    ''
      export USER=${lib.escapeShellArg builtBy}
      export OPENR_BUILD_REVISION=${lib.escapeShellArg buildRevision}
    ''
    + lib.optionalString (buildTimeEpoch != null) ''
      export SOURCE_DATE_EPOCH=${toString buildTimeEpoch}
    '';

  # `thrift1` (shipped by fbthrift) runs during the build to generate C++ from
  # the .thrift IDL files, so fbthrift is needed at build time as well.
  nativeBuildInputs = [
    cmake
    ninja
    pkg-config
    fbthrift
  ];

  buildInputs = [
    folly
    fbthrift
    fb303
    fizz
    wangle
    mvfst
    gflags
    glog
    snappy
    re2
    range-v3
    xxhash
    double-conversion
    libevent
    libsodium
    zstd
    openssl
    # A handful of openrlib sources live under tests/ and pull gmock/gtest
    # headers even in a non-test build; keep gtest available to be safe.
    gtest
  ];

  cmakeFlags = [
    (lib.cmakeBool "BUILD_TESTS" false)
    (lib.cmakeBool "ADD_ROOT_TESTS" false)
    (lib.cmakeBool "BUILD_TOOLS" true)
    (lib.cmakeBool "BUILD_SHARED_LIBS" true)
    (lib.cmakeBool "CMAKE_POSITION_INDEPENDENT_CODE" true)
    # OpenR's CMakeLists (and the bundled fbcode_builder modules) still declare
    # cmake_minimum_required(VERSION 3.2); modern CMake dropped <3.5 compat.
    (lib.cmakeFeature "CMAKE_POLICY_VERSION_MINIMUM" "3.5")
    # OpenR builds shared libraries (thrift libs + openrlib) that the binaries
    # load at runtime; make sure the install tree's $out/lib ends up on RPATH.
    (lib.cmakeBool "CMAKE_INSTALL_RPATH_USE_LINK_PATH" true)
    (lib.cmakeFeature "CMAKE_INSTALL_RPATH" "${placeholder "out"}/lib")
  ];

  # CMake installs the daemons into $out/sbin; a stdenv hook then mirrors them
  # into $out/bin. The main daemon is installed as `openr_bin`, so add a
  # conventionally named `openr` symlink beside it (same-directory relative
  # link, so it survives the sbin->bin mirroring) for `nix run` and
  # meta.mainProgram to resolve.
  postInstall = ''
    for d in "$out/sbin" "$out/bin"; do
      if [ -e "$d/openr_bin" ] && [ ! -e "$d/openr" ]; then
        ln -s openr_bin "$d/openr"
      fi
    done
  '';

  meta = {
    description = "Open Routing — Meta's Interior Gateway routing protocol and platform";
    homepage = "https://github.com/facebook/openr";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "openr";
  };
})
