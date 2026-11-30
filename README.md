# proton-vpn-desktop-nix

[![build](https://github.com/AndrewFarber/proton-vpn-desktop-nix/actions/workflows/build.yml/badge.svg)](https://github.com/AndrewFarber/proton-vpn-desktop-nix/actions/workflows/build.yml)

Nix flake that packages the Proton VPN desktop app (the GTK client) for Linux
from Proton's official `.deb` packages. The packages are downloaded from
Proton's signed apt repository at build time. This repo contains no
redistributed binaries.

Supports `x86_64-linux` and `aarch64-linux`. The app and its libraries are
GPL-3.0-or-later ([source](https://github.com/ProtonVPN/proton-vpn-gtk-app)), but this
package uses Proton's prebuilt packages.

> [!NOTE]
> This is an unofficial community packaging, not affiliated with or endorsed
> by Proton AG.

## Try it

```sh
nix run github:AndrewFarber/proton-vpn-desktop-nix
```

The app connects through NetworkManager, so `nix run` alone only works on a
system that already runs NetworkManager with the OpenVPN plugin. On NixOS,
use the module below.

## Use in a NixOS flake

```nix
inputs.proton-vpn-desktop.url = "github:AndrewFarber/proton-vpn-desktop-nix";

# in the NixOS configuration
imports = [ inputs.proton-vpn-desktop.nixosModules.default ];
programs.proton-vpn-desktop.enable = true;
```

The module builds the package against the system's own nixpkgs, so the app
shares GTK, Python and `libnm` with the NetworkManager daemon it talks to.
It installs the app and sets up what a Debian install gets from its packages:

- NetworkManager (`networking.networkmanager.enable`, as a default) with the
  OpenVPN plugin, and the `protun` VPN plugin from Proton's packages.
  WireGuard is built into NetworkManager.
- The D-Bus policies and the D-Bus-activated, root-run firewall kill switch
  service (`me.proton.vpn.kill_switch`).
- The polkit action that lets an admin turn off another user's kill switch.
- The `proton-vpn-kill-switch-boot.service` unit (disabled, see
  [Known limitations](#known-limitations)).

Without the module (Home Manager, or a plain package list) you get the app
only:

```nix
home.packages = [ inputs.proton-vpn-desktop.packages.${pkgs.stdenv.hostPlatform.system}.default ];
# or
nixpkgs.overlays = [ inputs.proton-vpn-desktop.overlays.default ];  # -> pkgs.proton-vpn-desktop
```

`packages` is built against this flake's locked nixpkgs (`nixos-unstable`)
unless you set `inputs.proton-vpn-desktop.inputs.nixpkgs.follows = "nixpkgs"`;
the overlay always uses yours.

### Without NetworkManager

The app needs NetworkManager. Every connection type it offers (OpenVPN,
WireGuard, protun) is created as a NetworkManager connection, and the kill
switch is built on NetworkManager too. Without the daemon, the app starts and
you can sign in, but it can't connect. It logs "NetworkManager daemon is not
found" for each protocol. So the module fails evaluation if
`networking.networkmanager.enable = false`.

If your system uses systemd-networkd, iwd or plain `networking.interfaces`
instead, there are two options:

- Run NetworkManager alongside it and keep your other interfaces out of its
  hands with `networking.networkmanager.unmanaged`.
- Skip this app and use Proton's WireGuard or OpenVPN config files (download
  them from your Proton account) with `networking.wg-quick.interfaces` or
  `services.openvpn.servers`. You don't get server switching, the kill switch
  or the other app features.

### How this differs from nixpkgs' `proton-vpn`

nixpkgs already has `proton-vpn` (formerly `protonvpn-gui`). It builds the app
and Proton's Python libraries from their GitHub sources, including the Rust
parts. This flake takes Proton's own `.deb` packages instead, so it runs the
exact Proton libraries and native components Proton ships and tests, and
follows Proton's apt repository daily rather than the nixpkgs update cadence.
Third-party Python modules (`aiohttp`, `cryptography`, `dbus-fast`, ...) come
from nixpkgs in both. Both install the `protonvpn-app` command, so install
only one of them.

## How it works

Proton publishes the Linux app as several apt packages in
<https://repo.protonvpn.com/debian>, signed with Proton's repository key. This
flake uses five of them:

| Package | Contents |
| --- | --- |
| `proton-vpn-gtk-app` | the GTK 4 app (Python) |
| `python3-proton-vpn-api-core` | VPN backends, kill switch and session (Python, plus a native `abi3` extension and the `protun` / kill switch helpers) |
| `python3-proton-vpn-local-agent` | local agent client (native `abi3` extension) |
| `python3-proton-core` | Proton API client (Python) |
| `python3-proton-keyring-linux` | Secret Service keyring backend (Python) |

1. [`sources.json`](sources.json) pins each `.deb` per system by URL and
   SHA-256, and [`package.nix`](package.nix) fetches them with `fetchurl`.
2. `package.nix` unpacks the `.deb`s into one Python `site-packages`, adds the
   third-party Python modules from nixpkgs, and patches the native parts with
   `autoPatchelfHook` (they only need `libgcc`, `libmnl` and `libnftnl`). The
   extensions are built for Python's stable ABI (`abi3`), so they load in
   nixpkgs' Python, whatever its minor version. The app is wrapped with the
   GObject typelibs it uses (GTK 4, libnm, libnotify, libsecret).
3. The `/usr/libexec` paths in Proton's NetworkManager, D-Bus, systemd and
   polkit files are pointed at the store, and [`module.nix`](module.nix)
   registers them.

## Updates

`.github/workflows/update.yml` runs daily:

1. `.github/update-sources.sh` downloads `InRelease` and checks its signature
   with the pinned key in [`keys/`](keys). Only the signed content is used
   from then on. It checks the `Packages` indexes against the SHA-256s listed
   there. For each architecture it takes the newest app, then for each
   library the newest version that fits the `Depends:` version ranges in both
   directions. For example, the app requires
   `python3-proton-vpn-api-core (>= 6.1.3~), (<< 7.0.0~)`, so an `api-core`
   7.0 published ahead of the app is skipped until an app that accepts it
   arrives. For a new version it downloads the `.deb`, checks it against the
   SHA-256 from the index, and checks the package name, version and
   architecture in the `.deb`'s control file. It refuses a version older than
   the one pinned, a pinned version whose checksum changed, a repository
   snapshot older than the pinned one (`InRelease` has no expiry), file names
   outside the repository's layout, and a newest app whose libraries aren't
   published yet (the app is never stepped back to an older release).
2. If anything changed, the package is built (`build.yml`) for both
   architectures.
3. Only if the build passes, the new `sources.json` is committed to `main`.
   If `main` moved while the run was building, the commit is skipped (that
   combination was never built), and the next run starts over. The workflow
   only runs from `main`.

`.github/workflows/update-lock.yml` does the same weekly with
`nix flake update nixpkgs` for `flake.lock`, so the nixpkgs libraries and
Python modules the app uses get security fixes.

To update locally instead: `just update` (Proton VPN) or `just update-lock`
(nixpkgs), then `just build`.

The workflows run with read-only tokens. Only the final commit jobs get
`contents: write`, and every action is pinned to a commit SHA (Dependabot
proposes bumps). Those commit jobs push straight to `main`, so branch
protection on `main` must allow `github-actions[bot]` to push.

## Development

```sh
git clone https://github.com/AndrewFarber/proton-vpn-desktop-nix
cd proton-vpn-desktop-nix
direnv allow   # or: nix develop
```

The dev shell provides `just`, the lint tools, and `curl`/`gpg`/`jq`/`dpkg`
for the update script. The repo ships an `.envrc` (`use flake`), so with
[direnv](https://direnv.net) and nix-direnv the shell loads automatically on
`cd`. Without direnv, enter it with `nix develop` or prefix commands with
`nix develop -c` (e.g. `nix develop -c just update`).

`just` lists the recipes: `lint`, `fmt`, `check`, `build`, `run`, `update`,
`update-lock`.

## Known limitations

- **The repository key expires on 2027-03-03.** The pinned key
  (`84B0 D349 2C76 C9C6 F587 3C18 EDA3 E226 3034 9F1C`, "Proton Technologies
  AG", taken from Proton's `protonvpn-stable-release` package) must be
  refreshed in `keys/` when Proton extends or rotates it; until then the
  update script fails closed. Pinned packages keep building, since Nix only
  checks their SHA-256.
- **Python version.** Proton tests against the Python versions of Debian,
  Ubuntu and Fedora; this package runs on nixpkgs' default `python3` (3.14 at
  the time of writing), which can be newer.
- **Permanent kill switch.** The app turns it on by enabling
  `proton-vpn-kill-switch-boot.service` with `systemctl enable`, which NixOS
  doesn't allow. To keep it across reboots, enable the unit declaratively
  (`systemd.services.proton-vpn-kill-switch-boot.wantedBy = [ "multi-user.target" ];`).
- **Split tunneling isn't included.** It needs Proton's `proton-vpn-daemon`
  (a root service using eBPF via `bcc`), which this flake doesn't package.
  The app logs "Split tunneling backend not found" and runs without it.
- **Early access (beta) channel.** The app switches to it by editing apt/dnf
  sources through `pkexec`; that option isn't shown on NixOS. Beta builds
  aren't tracked here.
- In-app updates don't apply. Update via this flake.

## License

The packaging code in this repository (Nix expressions, scripts and
workflows) is released under the [MIT License](LICENSE). It does not cover
Proton VPN itself, which is © Proton AG, licensed under GPL-3.0-or-later, and
downloaded from Proton at build time.
