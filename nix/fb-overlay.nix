# Overlay: pin Meta's C++ stack to the exact commits OpenR depends on.
#
# nixpkgs ships folly/fbthrift/fb303/fizz/wangle/mvfst as a mutually compatible
# set, but at a snapshot (2026.01.19.00) ~5 months older than this OpenR
# checkout. That skew breaks compilation against newer fbthrift/folly APIs
# (e.g. THeader::setPreCompressedAlgorithm). To make every API match, we swap
# each library's `src` to the revision pinned in build/deps/github_hashes/ and
# rewire the inter-library dependencies so each one builds against the others'
# pinned versions.
#
# Revisions are the source of truth in:
#   build/deps/github_hashes/facebook/{folly,fbthrift,fb303,wangle,mvfst}-rev.txt
#   build/deps/github_hashes/facebookincubator/fizz-rev.txt
#
# We keep the nixpkgs build recipes (outputs, cmakeFlags, install-path fixes)
# and only replace src/version, disable the heavy/flaky upstream test suites
# (we only need the libraries to build, not to self-test), and prune patches
# that no longer apply to the newer sources.
final: prev:
let
  inherit (prev) lib;

  pin =
    { owner, repo, rev, hash }:
    prev.fetchFromGitHub { inherit owner repo rev hash; };

  # Keep only the nixpkgs patches whose basename ends in one of `suffixes`.
  # The Jan-2026 nixpkgs recipes carry patches that no longer apply to (or are
  # no longer needed by) the Jun-2026 sources; this prunes them precisely.
  keepPatches =
    suffixes:
    builtins.filter (p: lib.any (s: lib.hasSuffix s (baseNameOf (toString p))) suffixes);

  # Descriptive version for all pins; the date matches the OpenR checkout.
  v = "0-unstable-2026-06-24-openr-pin";

  follySrc = pin {
    owner = "facebook";
    repo = "folly";
    rev = "f27ba1719135398dffae9a65c5a5a7c20aa39aeb";
    hash = "sha256-Apnao0ii5laqKXjjuiySbEXXCXzmkOfxwt081uCmRyc=";
  };
  fbthriftSrc = pin {
    owner = "facebook";
    repo = "fbthrift";
    rev = "49e102f6af2a18a76090ef4385eadf499cd8e73a";
    hash = "sha256-3I91a6FXtdZGNmx8hofB96Rzw5D0/600yGdL3N8ZgzM=";
  };
  fb303Src = pin {
    owner = "facebook";
    repo = "fb303";
    rev = "83f4175cc2fd45b36b87f4e73f794ee7e1a7612b";
    hash = "sha256-K8eNUaiwtCVUMMmxwLI8tkvfLM/J2seQdxBh8ifx9j4=";
  };
  wangleSrc = pin {
    owner = "facebook";
    repo = "wangle";
    rev = "2d0ae45400a9480bc3405570479fdf501163549d";
    hash = "sha256-HVtsXIotR5Zsus4gzDG6nkonYOw6D9JWQnNhT/GqCEg=";
  };
  mvfstSrc = pin {
    owner = "facebook";
    repo = "mvfst";
    rev = "87d9a4056ad1d4222dba55d7bef6ab86f8629d5e";
    hash = "sha256-2y+8d8OgVZJakY6vsTImEZB+kjfM6WCMMXzCKaPaToc=";
  };
  fizzSrc = pin {
    owner = "facebookincubator";
    repo = "fizz";
    rev = "746435123bcfccd817f4214757d21184a2c72878";
    hash = "sha256-7UfubtBvRQIOV7en+LqalZJ5sBEqcfRMAFdBA3kC83U=";
  };
in
{
  folly = prev.folly.overrideAttrs (o: {
    version = v;
    src = follySrc;
    doCheck = false;
    # The Jun-2026 folly already handles glog 0.7 (its bundled
    # CMake/FindGlog.cmake defines the glog::glog target with
    # GLOG_USE_GLOG_EXPORT), already contains the ASAN-detection fix, and
    # rewrote the libcxx test file and aarch64 CMake the other nixpkgs patches
    # targeted. Only install-test-certs still applies and is still wanted
    # (folly_test_util is built+installed unconditionally, so its certs must
    # not dangle into the build dir).
    patches = keepPatches [ "install-test-certs.patch" ] o.patches;
  });

  fizz =
    (prev.fizz.override { inherit (final) folly; }).overrideAttrs (o: {
      version = v;
      src = fizzSrc;
      doCheck = false;
      # glog-0.7.patch is obsolete: the bundled FindGlog.cmake defines
      # glog::glog and sets GLOG_LIBRARIES, which this source already uses.
      patches = [ ];
    });

  mvfst =
    (prev.mvfst.override { inherit (final) folly fizz; }).overrideAttrs (o: {
      version = v;
      src = mvfstSrc;
      doCheck = false;
      patches = [ ];
      # nixpkgs appends `install(TARGETS mvfst_test_utils)` for the tperf test
      # binary; that target only exists when BUILD_TESTS is on, which it is not
      # here (doCheck = false). Drop the test-only wiring.
      postPatch = "";
      # This source adds `find_package(OpenSSL REQUIRED)` (CMakeLists.txt), which
      # the older nixpkgs recipe did not need. OpenSSL is not propagated by
      # folly/fizz, so add it explicitly.
      buildInputs = o.buildInputs ++ [ final.openssl ];
      # The `bin` output only holds the tperf/echo example binaries, which are
      # built under BUILD_TESTS; with tests off that output is empty and Nix
      # errors on the missing path. mvfst is consumed purely as a library here.
      outputs = [
        "out"
        "dev"
      ];
    });

  wangle =
    (prev.wangle.override { inherit (final) folly fizz; }).overrideAttrs (o: {
      version = v;
      src = wangleSrc;
      doCheck = false;
      patches = [ ];
    });

  fbthrift =
    (prev.fbthrift.override { inherit (final) folly fizz wangle mvfst; }).overrideAttrs (o: {
      version = v;
      src = fbthriftSrc;
      doCheck = false;
      # Drop glog-0.7.patch (obsolete, see above) and the Darwin-only
      # scrub-build-directory patch (no-op on Linux, and it no longer applies).
      # Keep remove-cmake-install-rpath.patch, which still strips the bad
      # CMAKE_INSTALL_RPATH concatenation.
      patches = keepPatches [ "remove-cmake-install-rpath.patch" ] o.patches;
      # The `.tcch` -> `.tcc` typo this postPatch fixed is already fixed
      # upstream in this source, so --replace-fail would error. Drop it.
      postPatch = "";
    });

  fb303 =
    (prev.fb303.override { inherit (final) folly fbthrift fizz wangle; }).overrideAttrs (o: {
      version = v;
      src = fb303Src;
      doCheck = false;
      patches = [ ];
    });
}
