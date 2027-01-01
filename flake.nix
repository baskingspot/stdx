{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # imports and inputsFrom below mirror each other, including the
      # toolchain version.
      imports = with inputs.baskingspot.flakeModules; [
        base
        shed
        docs
        zig."0.17"
      ];

      perSystem =
        {
          pkgs,
          lib,
          config,
          ...
        }:
        let
          # perf for the benchmark passes: hardware counters on the hot paths.
          # valgrind for the ct memcheck lane: classify marks secret bytes
          # undefined, and memcheck reports a branch on one. Both are Linux
          # only; darwin has neither.
          project = lib.optionals pkgs.stdenv.hostPlatform.isLinux [
            pkgs.perf
            pkgs.valgrind
          ];
        in
        {
          devShells = {
            default = pkgs.mkShell {
              inputsFrom = [
                config.devShells.base
                config.devShells.shed
                config.devShells.docs
                config.devShells."zig-0-17"
              ];
              packages = project;
            };

            # The differential oracle for `Duration.parse` needs Go next to Zig.
            # It is a test-only tool, so it stays out of the default shell.
            oracle = pkgs.mkShell {
              inputsFrom = [ config.devShells."zig-0-17" ];
              packages = [ pkgs.go ];
            };

            # The shells the `shell` conformance oracle evaluates its output in.
            # Test-only, so they stay out of the default shell.
            shell-oracle = pkgs.mkShell {
              inputsFrom = [ config.devShells."zig-0-17" ];
              packages = [
                pkgs.bash
                pkgs.dash
                pkgs.fish
                pkgs.zsh
              ];
            };
          };
        };
    };
}
