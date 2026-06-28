{
  description = "OpenR (Open Routing) — Meta's Interior Gateway routing protocol and platform";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;

      # OpenR is Linux-only (netlink + boost.fiber)
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      # The Meta C++ stack (folly, fbthrift, fb303, fizz, wangle, mvfst) lives in
      # nixpkgs, but the binary-cache snapshot lags this OpenR checkout by months.
      # nix/fb-overlay.nix re-pins those six libraries to the exact commits OpenR
      # depends on (build/deps/github_hashes/) so every API matches.
      forAllSystems =
        f:
        lib.genAttrs systems (
          system:
          f (
            import nixpkgs {
              inherit system;
              overlays = [ (import ./nix/fb-overlay.nix) ];
            }
          )
        );

      # Version follows nixpkgs' "<base>-unstable-<date>" convention, with the date
      # taken from the flake's last commit so it tracks the built revision.
      version =
        let
          d = self.lastModifiedDate;
        in
        "0-unstable-${lib.substring 0 4 d}-${lib.substring 4 2 d}-${lib.substring 6 2 d}";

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

      # Build metadata baked into the openr binary (see nix/openr.nix) sourced
      # from the flake's own git revision so it stays reproducible: shortRev and
      # lastModified come from the committed tree.
      # Falls back gracefully when the working tree is dirty.
      buildRevision = self.shortRev or self.dirtyShortRev or "unknown";
      buildTimeEpoch = self.lastModified or null;
    in
    {
      # Overlay so downstream flakes can `pkgs.openr` after applying it.
      overlays.default = final: _prev: {
        openr = final.callPackage ./nix/openr.nix {
          inherit
            src
            version
            buildRevision
            buildTimeEpoch
            ;
        };
      };

      packages = forAllSystems (pkgs: rec {
        openr = pkgs.callPackage ./nix/openr.nix {
          inherit
            src
            version
            buildRevision
            buildTimeEpoch
            ;
        };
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
          packages = with pkgs; [
            cmake
            ninja
            clang-tools
          ];
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt-rfc-style);
    };
}
