{
  description = "OpenR (Open Routing) — Meta's Interior Gateway routing protocol and platform";

  inputs = {
    # The Meta C++ stack (folly, fbthrift, fb303, fizz, wangle, mvfst) lives in
    # nixpkgs, but the binary-cache snapshot lags this OpenR checkout by months.
    # nix/fb-overlay.nix re-pins those six libraries to the exact commits OpenR
    # depends on (build/deps/github_hashes/) so every API matches.
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;

      # OpenR is Linux-only (netlink + boost.fiber), so only Linux systems are
      # offered. On an Apple Silicon Mac with a Lima/Determinate Linux builder,
      # build the aarch64-linux output; it is offloaded to the builder.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      # Import nixpkgs with the Meta-stack pin overlay applied, so callPackage
      # automatically wires the re-pinned folly/fbthrift/fb303/fizz/wangle/mvfst
      # into the OpenR build.
      forAllSystems =
        f:
        lib.genAttrs systems (
          system:
          f (import nixpkgs {
            inherit system;
            overlays = [ (import ./nix/fb-overlay.nix) ];
          })
        );

      # Derive a version string from the git revision when available.
      version = "0-unstable-2026-06-24";

      # Keep the build source minimal and stable: only the files the CMake
      # build actually consumes. This avoids needless rebuilds when the flake
      # or unrelated files change, and excludes the .git tree entirely.
      src = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          ./CMakeLists.txt
          ./FBGenCMakeBuildInfo.cmake
          ./ThriftLibrary.cmake
          ./build
          ./configerator
          ./openr
        ];
      };
    in
    {
      # Overlay so downstream flakes can `pkgs.openr` after applying it.
      overlays.default = final: _prev: {
        openr = final.callPackage ./nix/openr.nix { inherit src version; };
      };

      packages = forAllSystems (pkgs: rec {
        openr = pkgs.callPackage ./nix/openr.nix { inherit src version; };
        default = openr;

        # Expose the re-pinned Meta libraries so they can be built and debugged
        # incrementally (bottom-up) while iterating on the overlay.
        inherit (pkgs)
          folly
          fizz
          wangle
          mvfst
          fbthrift
          fb303
          ;
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          inputsFrom = [ self.packages.${pkgs.stdenv.hostPlatform.system}.openr ];
          packages = [
            pkgs.cmake
            pkgs.ninja
            pkgs.clang-tools
          ];
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt-rfc-style);
    };
}
