# nixos-install-helper

> [!IMPORTANT]
> **This repository has moved into [nixos-common](https://github.com/Avunu/nixos-common) and is archived.**
> The installer is developed there, under [`installer/`](https://github.com/Avunu/nixos-common/tree/main/installer),
> with its guide in [docs/installer.md](https://github.com/Avunu/nixos-common/blob/main/docs/installer.md).
>
> To move, change the input. `lib.mkProject`, `lib.mkHost`, `lib.agenixKeyPath`,
> `nixosModules.installHelper` and the `installHelper.*` options kept their names.
>
> ```nix
> inputs.nixos-common.url = "github:Avunu/nixos-common/release";
> inputs.nixos-common.inputs.nixpkgs.follows = "nixpkgs";
> ```
>
> What is here still works, but gets no more changes, security fixes to its inputs included.

A schema-driven, offline-capable installer framework for NixOS flakes. One
`mkProject` call turns a project's own NixOS options into a full installer:

- a `gum` questionnaire generated from your modules' options
- an **unattended** ISO that installs a specific, pre-baked host offline
- a **guided** ISO that installs a generic template and asks a technician for
  identity/disk/secrets on the box
- a **network** install via `nixos-anywhere`

Both ISOs embed the entire install closure (including flake inputs), so they
install with no network access. See [`lib/mk-offline-install-test.nix`](lib/mk-offline-install-test.nix)
for the VM test that proves a given ISO's closure is actually complete.

## Usage

Add the input:

```nix
inputs.nixos-install-helper.url = "github:Avunu/nixos-install-helper";
inputs.nixos-install-helper.inputs.nixpkgs.follows = "nixpkgs";
```

Call `mkProject` with your install modules and re-export its outputs:

```nix
outputs = inputs@{ self, nixpkgs, nixos-install-helper, ... }:
let
  system = "x86_64-linux";
  ih = nixos-install-helper.lib.mkProject {
    inherit nixpkgs system self;
    installModules = [ self.nixosModules.default ];
    flakeStyle = "local";
    upstream = "github:Owner/repo";
  };
in
{
  nixosConfigurations = ih.nixosConfigurations;
  packages.${system} = ih.packages.${system};
  apps.${system} = ih.apps.${system};
};
```

Then:

```sh
nix run                    # wizard: configure, then choose unattended/guided/network
nix run .#configure        # gum questionnaire → installer/settings.json
nix run .#install          # build/flash an ISO, or install now
nix run .#deploy -- root@<ip>   # nixos-anywhere straight to a reachable target
```

A project whose machines each live in their own repository can build on
**`lib.mkHost`** instead: its installer, started in an empty directory,
bootstraps a private **host repo** for the machine — a generated agenix
identity, a read-only GitHub token, the installer's answers — and the machine
installs from that repo and keeps switching to whatever it publishes (see
[`docs/integration.md`](docs/integration.md#host-repos-libmkhost)).

A project can also pass `bootstrap = <program>`: started in an empty directory,
the wizard then offers to create the project's repository there first and
continues from that repository's own `nix run` (see
[`docs/integration.md`](docs/integration.md#bootstrapping-a-repository-bootstrap)).

A project with several machines calls `mkProject` once per machine
(`hostAttr`, `diskName = null`, `questionnaire = false`), can keep its install
secrets encrypted to YubiKeys (`agePlugins`, `ageIdentities`), and can run a
program on the workstation between the kexec and the partitioning
(`preInstall`): see
[One machine of several](docs/integration.md#one-machine-of-several-hostattr-diskname--null-questionnaire)
and [Pre-install hook](docs/integration.md#pre-install-hook-preinstall).

For the full option reference — settings files, secret assets, gum hints,
schema exclusions, guided vs. unattended tradeoffs — see
[`docs/integration.md`](docs/integration.md).

## Development

```sh
nix develop        # nixfmt, gum, jq, check-jsonschema, shellcheck
nix build .#checks.x86_64-linux.configure    # one check; tests/default.nix lists them
```

CI builds every check on a self-hosted runner with KVM. `offline-install-unattended`
and `offline-install-guided` boot a real installer ISO without a network and install
the small machine in `tests/machine.nix` from it.

`examples/minimal` is a tiny consumer used to smoke-test `mkProject`'s schema
path without building a full ISO.
