# This repository's checks. The installer's own VM tests are the ones mkProject gives
# every project; here they install tests/machine.nix.
{
  self,
  nixpkgs,
  system,
  testProject,
}:
let
  pkgs = nixpkgs.legacyPackages.${system};

  # A project's own installer, as nixos-dev-workstation calls it: what bootstraps a
  # host repository.
  host = self.lib.mkHost {
    inherit self nixpkgs system;
    module.imports = [
      self.inputs.disko.nixosModules.disko
      ./machine.nix
      # Stands in for agenix, which lib.mkHost expects its project to import.
      { options.age = nixpkgs.lib.mkOption { type = nixpkgs.lib.types.anything; }; }
    ];
    optionRoot = "testMachine";
    upstream = "github:Avunu/nixos-install-helper";
  };
in
testProject.checks.${system}
// {
  lint =
    pkgs.runCommand "lint"
      {
        nativeBuildInputs = [
          pkgs.actionlint
          pkgs.nixfmt
          pkgs.shellcheck
        ];
      }
      ''
        cd ${self}
        # The template is Nix only once its placeholders are filled in; the
        # bootstrap-host check formats the result.
        find . -name '*.nix' -not -path './templates/*' -print0 | xargs -0 nixfmt --check
        shellcheck --shell=bash --severity=warning scripts/*.sh tests/*.sh
        actionlint -config-file .github/actionlint.yaml .github/workflows/*.yml
        touch $out
      '';

  # Evaluates both examples whole.
  examples = pkgs.runCommand "examples" { nativeBuildInputs = [ pkgs.jq ]; } ''
    jq -e '
      .minimal.settingsSchema.properties.demo.properties.hostName.pattern != null
      and .["cluster-node"].hostName == "node1"
      and .["cluster-node"].checks == []
    ' ${pkgs.writeText "examples.json" (builtins.toJSON self.examples.${system})} >/dev/null
    touch $out
  '';

  configure = pkgs.runCommand "configure" {
    nativeBuildInputs = [
      pkgs.jq
      pkgs.util-linux
    ];
  } "bash ${./configure.sh} ${self}/scripts && touch $out";

  bootstrap-host =
    pkgs.runCommand "bootstrap-host"
      {
        nativeBuildInputs = [
          pkgs.age
          pkgs.git
          pkgs.jq
          pkgs.nixfmt
          pkgs.openssh
        ];
      }
      "bash ${./bootstrap-host.sh} ${self}/scripts ${
        host.apps.${system}.bootstrap.program
      } && touch $out";

  dev-shell = self.devShells.${system}.default;
}
