{
  description = "nixos-install-helper — schema-driven, offline-capable NixOS installer framework";

  # ── Inputs ───────────────────────────────────────────────────────────────────
  # nixpkgs:        package set + NixOS module system (unstable for current kernel
  #                 / installer media).
  # disko:          declarative partitioning; provides `disko` + `disko-install`,
  #                 the engine for both local and nixos-anywhere installs.
  # nixos-anywhere: SSH/kexec network installs for the "network" deployment path.
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-anywhere = {
      url = "github:nix-community/nixos-anywhere";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.nixos-stable.follows = "nixpkgs";
      inputs.disko.follows = "disko";
    };
    # Its console module, for the installer ISO. As source: a flake input would
    # bring its own inputs into every consumer's lock and onto every ISO.
    nixos-common = {
      url = "github:Avunu/nixos-common/release";
      flake = false;
    };
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      disko,
      nixos-anywhere,
      nixos-common,
    }:
    let
      lib = nixpkgs.lib;
      # The small machine this repository's own checks install (tests/).
      testProject = import ./tests/project.nix { inherit self nixpkgs disko; };
      forAllSystems = lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
      ];
    in
    {
      # ── Public library ───────────────────────────────────────────────────────
      # The framework surface. A consuming flake calls `lib.mkProject {...}`; the
      # lower-level helpers are exposed for advanced/standalone use and tests.
      lib = {
        # The one entrypoint most projects use.
        mkProject = import ./lib/mk-project.nix {
          inherit lib disko;
          nixosCommon = nixos-common;
          frameworkSelf = self;
          nixosAnywhere = nixos-anywhere;
        };

        # mkProject for machines that each live in their own GitHub repository:
        # a project re-exports it with its module filled in, its installer
        # bootstraps those repositories, and each repository's flake calls it.
        mkHost = import ./lib/mk-host.nix {
          inherit lib;
          inherit (self.lib) mkProject;
          frameworkSelf = self;
        };

        # Where lib.mkHost installs a machine's agenix identity.
        agenixKeyPath = import ./lib/agenix-key-path.nix;

        # Evaluated-options → Draft-07 JSON Schema (attrset).
        optionsToJsonSchema = a: import ./lib/options-to-schema.nix ({ inherit lib; } // a);

        # Offline install closure collector (flakeOutPaths + closureInfo).
        offlineClosure = a: import ./lib/offline-closure.nix ({ inherit lib; } // a);

        # Boot a real installer ISO in a network-less VM and install from it.
        # `mkProject` already wires this up as `checks.<system>.offline-install-*`;
        # exposed here for a project that wants a second firmware/disk combination.
        mkOfflineInstallTest =
          a:
          import ./lib/mk-offline-install-test.nix (
            {
              inherit lib nixpkgs;
            }
            // a
          );

        # Build an installer-ISO nixosSystem directly.
        mkInstallerIso =
          a:
          import ./lib/mk-installer-iso.nix (
            {
              inherit lib nixpkgs disko;
              nixosCommon = nixos-common;
            }
            // a
          );
      };

      # ── NixOS module ─────────────────────────────────────────────────────────
      # Imported automatically by mkProject into every install system; consumers
      # may also import it directly for the lifecycle options.
      nixosModules.installHelper = ./modules/install-helper.nix;
      nixosModules.default = self.nixosModules.installHelper;

      # ── Dev shell & formatter ────────────────────────────────────────────────
      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.nixfmt-rfc-style
              pkgs.gum
              pkgs.jq
              pkgs.check-jsonschema
              pkgs.shellcheck
            ];
          };
        }
      );

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt-rfc-style);

      # ── Example consumer (also a smoke-test for evaluation) ──────────────────
      # `nix eval .#examples.<system>.minimal.settingsSchema` exercises the whole
      # mkProject path on a tiny options-bearing module.
      examples = forAllSystems (
        system:
        import ./examples/minimal { inherit self nixpkgs system; }
        // import ./examples/cluster-node { inherit self nixpkgs system; }
      );

      # ── Checks (.github/workflows/ci.yml builds each as its own job) ─────────
      checks.x86_64-linux = import ./tests {
        inherit self nixpkgs testProject;
        system = "x86_64-linux";
      };

      # What the test ISOs install. An installer evaluates its own flake on the
      # target, so the machine has to be an output of this one.
      nixosConfigurations = testProject.nixosConfigurations;

      # nixos-common's CI scripts, at the revision flake.lock pins.
      packages.x86_64-linux.ci-tools =
        nixpkgs.legacyPackages.x86_64-linux.runCommand "ci-tools" { }
          "cp -r ${nixos-common}/tools/ci $out";
    };
}
