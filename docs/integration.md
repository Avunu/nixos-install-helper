# Integrating a project with nixos-install-helper

`nixos-install-helper` turns a project's **module set** into a complete installer:
a derived JSON-Schema-driven [gum](https://github.com/charmbracelet/gum) menu, an
offline unattended ISO, a generic guided ISO, and a `nixos-anywhere` network
install — all from one `mkProject` call.

The configurable surface you expose is *whatever options your install modules
declare*. Declare none and you get a reliable no-prompt installer; declare
`router.*`/`microDesktop.*`/… and they become the menu automatically.

## 1. Add the input

```nix
inputs.nixos-install-helper.url = "github:Avunu/nixos-install-helper";
inputs.nixos-install-helper.inputs.nixpkgs.follows = "nixpkgs";
```

## 2. Call `mkProject` and re-export its outputs

```nix
outputs = inputs@{ self, nixpkgs, nixos-install-helper, ... }:
let
  system = "x86_64-linux";
  ih = nixos-install-helper.lib.mkProject {
    inherit nixpkgs system self;

    # Modules the installer lays down via disko.
    installModules = [ self.nixosModules.default ];

    # "local"  → seed /etc/nixos referencing `upstream`, ongoing nixos-rebuild.
    # "remote" → boot minimal, then autoUpgrade to `deployedConfiguration`.
    flakeStyle = "local";
    upstream   = "github:Owner/repo";

    # Optional: secret/key assets injected via --extra-files at install time.
    assets = [ {
      name = "agenix-key"; target = "/etc/agenix/key"; mode = "0400";
      required = true; source = { env = "agenix__key"; prompt = "paste"; };
    } ];

    # Optional: richer gum widgets for specific settings paths.
    hints = { "diskDevice" = "disk-device"; "wan.interface" = "net-iface"; };

    # Optional: FLAT per-root settings files (keyed by option root). Defaults to
    # installer/<root>-settings.json. Each file holds that root's option VALUES at
    # top level (no <root> wrapper) and is applied as `{ <root> = mkDefault … }`.
    settingsFiles.router = ./local/router-settings.json;

    # Optional: drop sub-paths (relative to each root) from the derived schema —
    # e.g. keep router.cockpit.* Nix-locked, out of the JSON/UI.
    schemaExclude = [ "cockpit" ];

    # Optional: set false to skip the guided (generic template) ISO entirely.
    guided = true;
  };
in
{
  nixosConfigurations = ih.nixosConfigurations;   # install, installTemplate
  packages.${system}  = ih.packages.${system};    # settingsSchema, settingsSchema-<root>, installerIso, guidedIso
  apps.${system}      = ih.apps.${system};         # configure, install, deploy
}
```

## Settings: flat per-root JSON

For each technician-facing option root, the framework reads a **flat** JSON file —
`installer/<root>-settings.json` by default, or the path you give in
`settingsFiles.<root>` — whose keys are that root's options directly (no `<root>`
wrapper), and applies it as `{ <root> = lib.mkDefault <flat> }`. `nix run .#configure`
writes these files; the derived per-root schema is exposed as the package
`settingsSchema-<root>` (a flat Draft-07 schema, minus any `schemaExclude` sub-paths)
— use it as the single source of truth for a Cockpit-style editor.

This scoping is a **security boundary**: because the local install seeds these same
flat files into `/etc/nixos/<root>-settings.json` and the synthesized flake applies
each **only** under its root, a live editor (e.g. Cockpit writing that file) can only
affect that root's typed options — never arbitrary system config.

### Upgrading settings across releases: `lib.settingsModules.<root>`

An installed machine keeps its settings file across upgrades, so it can still hold
a shape an older release wrote after an option was renamed or reshaped. Imported
as plain defaults, that fails the machine's next rebuild on an option that no
longer exists.

A project whose options change shape can export a loader per root from its flake:

```nix
# In the project's flake outputs:
lib.settingsModules.<root> = path: { lib, ... }: {
  <root> = lib.mkDefault (upgrade (builtins.fromJSON (builtins.readFile path)));
};
```

It takes the settings-file path and returns a NixOS module. The synthesized
`/etc/nixos/flake.nix` uses it for that root whenever the upstream exports one, and
falls back to plain `mkDefault` otherwise. The check happens when the machine
evaluates its flake, not when the ISO is built. So a machine installed before
the project added a loader starts using it on its next upgrade; the seeded
`flake.nix` itself is never rewritten.

The loader is upstream code, so the security boundary above is now its job: it
must apply the JSON only under its own root. nixos-router's
`lib/settings.nix` is a complete example. It upgrades old shapes, and has the
module rewrite the file on disk so the settings editor only ever sees the
current format.

## 3. Use it

A single entrypoint drives everything — collect settings (if the project has any),
then choose a deployment path:

```sh
nix run                       # from a checkout: launches the wizard (.#default)
nix run github:Owner/repo     # or straight from the published flake, no clone
nix run . -- root@<ip>        # pre-seed the network-install target
```

Individual steps are also exposed if you want them directly:

```sh
nix run .#configure           # gum questionnaire → installer/settings.json (no-op if no options)
nix run .#install             # choose: unattended ISO | guided ISO | network
nix run .#deploy -- root@<ip> # nixos-anywhere straight to a reachable target
```

For an unattended ISO that embeds an env-sourced secret, export it first and the
wizard builds `--impure` automatically:

```sh
export agenix__key="$(cat ~/.config/agenix/key)"
nix run        # → Unattended ISO
```

The tidy way to have it exported is [agenix-shell](https://github.com/aciceri/agenix-shell):
keep the key itself in the repo as an age file encrypted to the operators
(`secrets/key.age`), and source `agenix-shell.lib.installationScript` from the
devShell's `shellHook`. Entering the shell (direnv `use flake`) decrypts it into
`$agenix__key` — the name agenix-shell derives from a secret called `agenix-key`.

### Required assets

`required = true` means the machine must not be installed without the asset:

| Path | Missing required asset |
|------|------------------------|
| Unattended ISO (build) | impure build fails; pure build warns (it cannot read env) |
| Unattended ISO (boot) | stops before touching the disk (the offline VM test only warns) |
| Wizard → Unattended | refuses to build until the env var is exported |
| Guided ISO | asks until it is provided; no "skip" |
| Network install | prompts for it; declining aborts |

Optional assets keep the old behaviour: embedded or pushed when available, skipped
when not.

## What makes an option technician-facing?

The schema is derived from the **options your install modules declare**, filtered to:

- a top-level namespace **your project introduces** (auto-detected by declaration
  source; override with `optionRoots = [ "router" ]`). List **only** the roots you
  actually want asked about. In particular, if your module re-declares an upstream
  module's options and passes them through (`config.microDesktop.hostName =
  cfg.hostName; …`), list only *your* root (`optionRoots = [ "devWorkstation" ]`) —
  listing both (`[ "devWorkstation" "microDesktop" ]`) prompts every shared option
  twice and writes downstream values your passthrough then overrides. Name an
  upstream root only for options that root declares and you do **not** re-expose;
- options that are **not** `internal` / `visible = false` (use these to hide
  derived/`_internal` values);
- options of a **serializable** type. `package`, `functionTo`, etc. are dropped
  automatically and keep their Nix-side defaults — declare anything that should
  *not* be asked at install as one of these (or mark it `internal`).

A `types.strMatching` option carries its regex into the schema as an anchored
`pattern`, so a settings UI that validates against the schema rejects a bad value
on save instead of at the next build. Stick to syntax POSIX ERE and ECMAScript
share: a pattern with a bracket class such as `[[:alpha:]]` is left out.

## Flake styles & the value file

When the schema is non-empty, `configure` writes flat `installer/<root>-settings.json`
files; your install system reads them as defaults (the framework applies
`{ <root> = lib.mkDefault <flat>; }`). Keep these out of secrets — agenix keys and the
like flow through `assets`, never the settings JSON.

You do **not** need to commit the settings files. The wizard injects the `installer/`
directory into the unattended build by absolute path (`IH_SETTINGS_DIR`, building
`--impure`), so per-host identity stays local. (A flake only copies git-*tracked*
files into `self`; untracked files would otherwise be invisible to evaluation, and the
ISO would silently bake option defaults.) If you build `.#installerIso` directly
(bypassing the wizard), either commit the files or set `IH_SETTINGS_DIR=$PWD/installer`
and pass `--impure` yourself.

- **local** — the installer seeds `/etc/nixos` with a **synthesized minimal flake**
  (`flake.nix` + one flat `<root>-settings.json` per root + a placeholder
  `local.nix`), *not* a copy of your project. The flake pulls the module(s) from
  `upstream` (github) and applies each root's flat JSON **scoped under that root**:

  ```nix
  inputs.nixos-nano-desktop.url = "github:Owner/nixos-nano-desktop";   # = your `upstream`
  # nixosConfigurations."${host.config.networking.hostName}" = host;  (+ `default` alias)
  # specialArgs = { inherit inputs; };
  # modules = [ nixos-nano-desktop.nixosModules.<root>
  #             (nixos-nano-desktop.lib.settingsModules.<root> ./<root>-settings.json)
  #             # …or, without a project loader:
  #             # { <root> = mapAttrs mkDefault (fromJSON ./<root>-settings.json); }
  #           ] ++ lib.optional (builtins.pathExists ./local.nix) ./local.nix;
  ```

  The input is named after the **repo** in your `upstream` ref (`github:Owner/repo`
  and `git+https://host/a/repo.git` both → `repo`), so the seeded flake reads like
  one a human wrote and `nix flake metadata /etc/nixos` names what the machine
  actually tracks. A name that isn't a valid Nix identifier (leading digit, a dot)
  is sanitized, and `nixpkgs`/`self` fall back to the generic `project`.

  The imported module names are derived from your `optionRoots` (each root that the
  project also exports as `nixosModules.<root>`). Ongoing updates just track
  upstream: `nixos-rebuild switch --flake /etc/nixos` (bare — resolves by hostname).

  **Where nixpkgs comes from.** By default the seeded flake has its own
  `nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable"`, and the upstream input
  follows it. A `nix flake update` on the machine then moves nixpkgs to that
  branch's HEAD, independently of the rev your project locked. Pass
  `nixpkgsFromUpstream = true` to flip it:

  ```nix
  inputs.<repo>.url = "github:Owner/repo";
  inputs.nixpkgs.follows = "<repo>/nixpkgs";
  ```

  The machine then runs the nixpkgs your project's `flake.lock` pins, which is the
  one your CI built and tested. It is also the one you pushed to a binary cache,
  if you have one. Updating the upstream input is what moves it forward.

  **`local.nix`** is the machine's own escape hatch, seeded empty-but-annotated and
  never rewritten by an upgrade. The typed JSON settings can only carry that root's
  *serializable* options, so the most common customization of all — "install one
  more program" — has nowhere to go in JSON (a package is a Nix value, not a
  string). `local.nix` is a plain NixOS module merged on top, shipped with an
  `environment.systemPackages` block ready to fill in; the flake imports it under
  `pathExists`, so deleting it is also fine. Every flake input reaches it as
  `inputs` (via `specialArgs`), so a package from an added input needs no edit to
  the generated `flake.nix` beyond the input itself.

  For a normal local install the **baked system is already complete**, so there is
  **no first-boot rebuild** (agenix secrets activate at boot). Two cases do rebuild
  once on first boot against the seeded flake's `#default`:
  - **guided** — always, to apply the identity chosen on the box (via an
    `/etc/nixos/.first-boot-reconcile` marker the guided installer drops);
  - **staged local** — when you set `installHelper.reconcile = true`: bake a minimal
    `installModules` offline, let the synthesized flake import the full module, and
    the reconcile applies the full config (with live secrets) on first boot.
- **remote** — first boot pulls `deployedConfiguration` and switches once, then
  `system.autoUpgrade` keeps it current. This is the path for **staged
  module-separation** (install a minimal `installModules` offline, then switch to the
  full production config with live secrets/disks) — e.g. a client's server config, which sets
  `lifecycle = false` and owns the first-boot switch itself. No `settings.json`.

- **repo** — the project *is* one machine's configuration repository and
  installs itself; the installed machine then keeps switching to `repo`
  (`github:Owner/host-name`) as published. Nothing is seeded into `/etc/nixos`:
  the repository is the one place the machine changes. Set
  `installHelper.githubTokenFile` to a root-only file holding the read-only
  token for a private repo — the bare token, or a full
  `access-tokens = github.com=<token>` line. At activation it becomes a
  root-only `access-tokens` line under /run that nix.conf `!include`s (and git,
  as root, gets it through a credential helper), so the token never enters the
  store, and anything that is neither is refused with a warning instead of
  breaking every nix command. `lib.mkHost` builds a repo of this style. The lifecycle module runs
  `system.autoUpgrade` against `installHelper.repo.flakeRef` (with `--refresh`)
  unless `installHelper.repo.autoUpgrade = false` — set that when your project
  runs its own upgrade timer and point the timer at `flakeRef` instead
  (micro-desktop: `microDesktop.upgradeFlake`). No guided ISO by default. Settings
  are tracked files of the repo (`settingsFiles`), so the wizard does not collect
  them.

## Host repos: `lib.mkHost`

For a project whose machines each live in their own GitHub repository,
`lib.mkHost` wraps `mkProject` and supplies everything around it: the
bootstrap that creates such a repository, the template it starts from, the
machine's agenix identity, and the read-only GitHub token. The project
re-exports it with its own module filled in:

```nix
lib.mkHost = args: nixos-install-helper.lib.mkHost ({
  inherit nixpkgs;
  module = self.nixosModules.devHost;   # every machine imports it
  optionRoot = "devHost";               # settings: devHost-settings.json
  adminKeys = [ "ssh-ed25519 AAAA… admin" ];  # optional: every repo's secrets
  defaultOwner = "Owner";               # optional: suggested GitHub owner
  nixConfig = { … };                    # optional: written into new repos
  installer = { hints = …; };           # anything else for mkProject
} // args);
```

and calls it for its own installer:

```nix
template = self.lib.mkHost { inherit self; upstream = "github:Owner/project"; };
# packages / apps / nixosConfigurations / devShells / checks: from `template`
```

That is a local-style installer whose wizard, started in an empty directory,
offers to bootstrap a repository for the machine (`bootstrap` below, with
`scripts/bootstrap-host.sh` as the program). The repository it writes is
`templates/host-repo`, whose `flake.nix` is a single call back into the
project:

```nix
host = project.lib.mkHost {
  inherit self nixpkgs;
  repo = "github:Owner/host-name";
  modules = [ ./host.nix ];
};
```

A `repo` call is `flakeStyle = "repo"`: settings come from the tracked
`<optionRoot>-settings.json`, the machine tracks `github:Owner/host-name#default`
(`installHelper.repo.flakeRef`), and these files, written by the bootstrap, are
picked up by path:

| File | Encrypted to | On the machine |
|------|--------------|----------------|
| `secrets/key.age` — the machine's agenix identity, generated by the bootstrap | the operators only | written to `/etc/agenix/key` by every install path (the `agenix-key` asset, `ageFile` below) |
| `secrets/github-token.age` — `access-tokens = github.com=<token>` | the operators + the identity | `age.secrets.github-token` → `installHelper.githubTokenFile` |

The operators are the keys in the settings' `sshKeys` plus `adminKeys`, and at
least one whose private half is on the bootstrapping machine. The SSH host key
plays no part, so a reinstall onto a new disk decrypts the same secrets. The
repository's devShell decrypts the identity into `$agenix__key` with your SSH
key and carries `agenix` (ragenix), for editing `secrets/`. The template also
ships a dependabot config for flake inputs and an eval-only workflow that merges
dependabot's bumps once the configuration still evaluates — the machine never
updates a lock of its own.

The project's module must import agenix's NixOS module, and should import
`nixosModules.installHelper` and set the two options below itself (with
`installHelper.enable = mkDefault false`, so a local `/etc/nixos` install does
not start the lifecycle), so a local install gets the same identity:

- `installHelper.agenixKey` — a path (`lib.agenixKeyPath`): agenix decrypts
  with it (`age.identityPaths`), and its mode is kept root-only.
- `installHelper.githubTokenFile` — a runtime file holding a GitHub token (bare
  or as an `access-tokens` line): rendered into a root-only `access-tokens`
  file nix `!include`s, and offered to git (as root) by a credential helper.
  Independent of the flake style; `installHelper.repo.tokenFile` is its old name.

If the project runs its own upgrade timer, set `installHelper.repo.autoUpgrade =
false` and point the timer at `installHelper.repo.flakeRef` when
`installHelper.flakeStyle == "repo"`.

`mkProject`'s former `hostRepo` argument and `new-host` app (an SSH host key
minted per machine) are gone; passing `hostRepo` is an error pointing here.
Repositories they created keep working: they call `mkProject` with
`flakeStyle = "repo"` directly.

### Several machines in one repository

Give each machine a directory and call `mkHost` once per machine with
`hostDir`. Then merge the results:

```nix
mkHost = name: project.lib.mkHost {
  inherit self nixpkgs;
  repo = "github:Owner/hosts";
  hostDir = "hosts/${name}";      # hosts/<name>/<optionRoot>-settings.json, …/secrets/key.age
  modules = [ ./common.nix (./hosts + "/${name}/host.nix") ];
};
a = mkHost "alpha";
b = mkHost "beta";
# nixosConfigurations = b.nixosConfigurations // a.nixosConfigurations;
```

With `hostDir` set, a machine tracks `<repo>#<hostName>`
(`installHelper.repo.attr`), not `#default`. No `default` is emitted, so
alias one yourself if a machine already tracks it.
`secrets/github-token.age` stays at the root and is encrypted to every
machine's identity. Each call also returns `install`, `packages` and `apps`.
Take them from the machine you install from: the last one merged wins.

## Bootstrapping a repository: `bootstrap`

`lib.mkHost` passes one of these for you. `bootstrap` is the general hook: pass a program (a
derivation with a `mainProgram`) that writes the project's repository into the
**current directory**, and the wizard offers it whenever it is started
somewhere that is not a project yet:

```sh
mkdir my-host && cd my-host
nix run github:Owner/project
#   → settings questionnaire
#   → "Create a GitHub-managed repository here" | "Continue without one"
```

Choosing the repository runs the program, then `exec`s `nix run .` in the
result, so the ISO or network install is driven by the **repository's own**
wizard — with its own assets (an agenix key kept in the repo is decrypted via
`ageFile`), its own flake style and its tracked settings — not by the template
the app was built from. Choosing the other builds the template exactly as
before. `nix run github:Owner/project#bootstrap` runs the program on its own.

The program is not sandboxed from the app: it runs with `IH_SCHEMA`, `IH_HINTS`,
`IH_HAS_SETTINGS` (so it can call `"$IH_SCRIPTS/configure.sh"` when the wizard
has not), `IH_ROOTS`, `IH_PRIMARY_ROOT` and `IH_SCRIPTS`. Source
`"$IH_SCRIPTS/lib-repo.sh"` for the shared steps:

| Function | Does |
|----------|------|
| `repo_init_commit <dir> <message>` | `git init`, stage everything, `nix flake lock`, commit — in that order, because a flake in git sees only tracked files |
| `repo_publish <dir> <owner/name> [topic]` | offers `gh repo create --private --source . --push` (`IH_REPO_PUBLIC=1` for public); never fatal; declines under `IH_NONINTERACTIVE` |

The contract it must keep: leave a **committed** flake in the cwd, and exit 0.

nixos-dev-host is the reference: `lib.mkHost` passes a program that fills in
`templates/host-repo` (flake, settings, agenix key, read-only token) and
publishes it.

### Which flake the apps build

`wizard`, `install` and `deploy` build `.` when the working directory has a
`flake.nix`, otherwise the flake that shipped the app (`IH_FLAKE_DEFAULT`, as an
explicit `path:` reference), and `IH_FLAKE_REF` overrides both. With none of the
three they stop with a message instead of letting nix search upward for a
`flake.nix`. The ISO build itself (`lib-build.sh`) is the same for all of them:
untracked `installer/*-settings.json` and env-sourced assets make it `--impure`,
and a required asset with no value stops it before the build.

### `ageFile` asset sources

An asset may name `source.ageFile` (relative to the project root) alongside
`source.env`. When the variable is empty, the wizard, `install` and `deploy`
decrypt the file with the operator's SSH key and export it, so the rest of the
pipeline sees an ordinary env-sourced asset. Identities: `IH_AGE_IDENTITY`
(colon-separated), or the project's `ageIdentities` and then every `~/.ssh/id_*`
with an ed25519/RSA `.pub` beside it (see
[Plugin identities](#plugin-identities-for-agefile-assets-ageplugins-ageidentities)).

## Deployment paths

| Path            | Built from              | Offline | Per-host config | Secrets |
|-----------------|-------------------------|:-------:|:---------------:|---------|
| Unattended ISO  | `#installerIso`         | yes     | baked at build  | embedded on ISO |
| Guided ISO      | `#guidedIso`            | yes     | chosen on boot¹ | provided on boot |
| Network install | `#deploy` (nixos-anywhere) | no   | full            | `--extra-files` |

¹ Guided prompts are limited to identity/disk/network/secrets (closure-safe);
feature toggles are fixed in the baked template.

A network install seeds `/etc/nixos` (local style) with the same synthesized flake,
`local.nix` and per-root settings the ISOs do, so the machine can rebuild itself
afterwards. nixos-anywhere evaluates `--flake` purely, so when `installer/*-settings.json`
exist `deploy` builds the disko script and system itself (`--impure`, with
`IH_SETTINGS_DIR`) and passes them as `--store-paths` — the settings are never
silently dropped for a network install either.

### Leaving something off the guided ISO: `templateSettings`

A guided ISO carries the template's whole closure, and a full desktop closure
lands near GitHub's 2 GiB release-asset cap. `templateSettings` bakes a lighter
value into the template **and** seeds it into the installed machine's settings
file, so the system the ISO installs is the system the ISO carries and the
first-boot reconcile has nothing to fetch:

```nix
templateSettings.nanoDesktop.officeSuite = "none";
```

Root-keyed and flat, like `settingsFiles`; merged *under* the prompt answers, so
an answer always wins. The guided installer lists these in its confirmation
summary as "not on this media". The owner turns them back on later, online,
through whatever edits `<root>-settings.json` — the project's settings UI should
say that a network is needed, since this framework cannot know which values are
heavy.

## One machine of several: `hostAttr`, `diskName = null`, `questionnaire`

`mkProject` describes one install. A project with several machines (a cluster)
calls it once per machine, through a helper of its own that holds what they
share, and re-exports each call's `deploy` app under the machine's name:

```nix
installer = name:
  nixos-install-helper.lib.mkProject {
    inherit nixpkgs system self;
    installModules = [ (machineModule name) ];
    hostAttr = name;          # nixosConfigurations.<name>, which the flake exports
    diskName = null;          # the machine's disko config names every device
    questionnaire = false;    # nothing to ask: the flake describes the machine
    lifecycle = false;        # the machines have their own way of following a repository
    guided = false;
  };

apps.${system} = lib.mapAttrs' (name: _:
  lib.nameValuePair "install-${name}" (installer name).apps.${system}.deploy
) machines;
```

| Argument | Default | What it changes |
| --- | --- | --- |
| `hostAttr` | `"install"` | The `nixosConfigurations` attribute the unattended ISO and `deploy` install. `mkProject` also returns its own system under that name; a project that already builds `nixosConfigurations.<name>` exports that one instead, and it is what gets installed. |
| `diskName` | `"main"` | `null`: no `--disk` mapping. The disko config is complete (any number of disks, each device named), nothing is read from or written to `disk.<name>.device`, and only `deploy` is offered: the ISO packages and their checks are left out, and the wizard goes straight to the network install. |
| `questionnaire` | `true` | `false`: no settings schema is derived (the install modules' options are not evaluated for it), `configure` is not exported and the wizard asks nothing. |
| `lifecycle` | `true` | `false`: the framework's first-boot reconcile and auto-upgrade stay off. |

Each default is the behaviour before these existed.

## Plugin identities for `ageFile` assets: `agePlugins`, `ageIdentities`

An `ageFile` may be encrypted to a plugin recipient, a YubiKey's for one:

```nix
agePlugins = [ pkgs.age-plugin-yubikey ];
ageIdentities = [ "secrets/master/yubikey-1.pub" "secrets/master/yubikey-2.pub" ];
```

`agePlugins` go on the apps' `PATH`, where age looks for `age-plugin-<name>`.
`ageIdentities` are tried, in order, before the operator's SSH keys: paths
relative to the working tree or absolute. A YubiKey's identity file is the stub
`age-plugin-yubikey --identity` prints; it holds no key and is committed. The
plugin asks for the PIN and the touch on the terminal. `IH_AGE_IDENTITY` still
replaces the whole list.

## Pre-install hook: `preInstall`

Some things have to happen on the target before the system can even be built: a
key made on its TPM, whose public half the flake encrypts secrets to; disk
secrets that must be in the installer's memory when disko runs and nowhere
afterwards. `preInstall` is a program for that. With it, `deploy` runs
nixos-anywhere twice:

1. `nixos-anywhere --phases kexec`: the target boots the NixOS installer.
2. The hook, on the workstation, in the project's working tree.
3. `nixos-anywhere --phases disko,install,reboot`, which evaluates the flake
   only now.

The hook's environment:

| Variable | What it is |
| --- | --- |
| `IH_TARGET` | The SSH target, now the NixOS installer (root). |
| `IH_HOST_ATTR` | The flake attribute being installed. |
| `IH_EXTRA_FILES` | A directory copied onto the installed system (`--extra-files`). Write `$IH_EXTRA_FILES/var/lib/x/key` to install `/var/lib/x/key`. |
| `IH_DISK_KEYS` | A directory on a tmpfs (`$XDG_RUNTIME_DIR`, else `/dev/shm`). Each `$IH_DISK_KEYS/<absolute path>` is put at `<absolute path>` on the installer before partitioning (`--disk-encryption-keys`), for disko's `passwordFile` and hooks. It is not copied to the installed system, and is removed here when `deploy` ends. |

A hook that exits non-zero stops the install before anything is partitioned.
Whatever it adds to the working tree has to be `git add`ed to be part of the
build, like any other file of a flake.

`deploy` passes everything after the target to nixos-anywhere (`-i <key>`,
`--ssh-option`, `--kexec <tarball>`), so a hook that needs the same SSH options
takes them from whoever started `deploy`. Two variables are for such a caller:
`IH_ASSUME_YES=1` skips the "this WIPES its disks" question it has already
asked, and `IH_STORE_PATHS="<disko script> <toplevel>"` installs what is
already built instead of evaluating the flake.
