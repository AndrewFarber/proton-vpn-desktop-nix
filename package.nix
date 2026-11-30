# Repackages Proton VPN's official Linux .debs (from Proton's signed apt
# repository) for Nix: the GTK app plus the Proton Python libraries it runs on.
# Third-party Python modules come from nixpkgs; the native parts (abi3 Python
# extensions and the protun / kill switch helpers) are patched with
# autoPatchelfHook.
# Versions and checksums live in sources.json, bumped by .github/workflows/update.yml.
{
  lib,
  stdenv,
  fetchurl,
  dpkg,
  python3Packages,
  autoPatchelfHook,
  gobject-introspection,
  wrapGAppsHook4,

  gtk4,
  libmnl,
  libnftnl,
  libnotify,
  librsvg,
  libsecret,
  networkmanager,
}:

let
  sources = lib.importJSON ./sources.json;

  # Unlisted systems fall back to an arbitrary entry so `name`, `version` and
  # `meta` still evaluate; `meta.platforms` then rejects the package with
  # Nix's usual unsupported-platform error instead of a hard `throw`.
  source = sources.${stdenv.hostPlatform.system} or sources.x86_64-linux;

  debs = lib.mapAttrsToList (
    _: deb:
    fetchurl {
      inherit (deb) url;
      hash = "sha256:${deb.sha256}";
    }
  ) source.debs;

  # What Debian's Depends: pull in for the five packages, mapped to nixpkgs.
  dependencies = with python3Packages; [
    # proton-vpn-gtk-app
    dbus-python
    distro
    packaging
    pycairo
    pygobject3
    requests
    # python3-proton-vpn-api-core
    cryptography
    dbus-fast
    fido2
    jinja2
    pynacl
    sentry-sdk
    # python3-proton-core
    aiohttp
    bcrypt
    pyopenssl
    python-gnupg
    pyxdg
    # python3-proton-keyring-linux
    keyring
    secretstorage
  ];
in
python3Packages.buildPythonApplication {
  pname = "proton-vpn-desktop";
  inherit (source) version;
  pyproject = false;

  srcs = debs;
  # unpackPhase iterates srcs as a bash array; newer nixpkgs default to this
  # for Python packages, older ones (via the overlay or `follows`) may not.
  __structuredAttrs = true;

  nativeBuildInputs = [
    dpkg
    autoPatchelfHook
    gobject-introspection
    wrapGAppsHook4
  ];

  buildInputs = [
    # GObject typelibs the app loads: Gtk 4.0, NM 1.0, Notify 0.7, Secret 1.
    gtk4
    libnotify
    libsecret
    networkmanager
    # SVG icons through gdk-pixbuf.
    librsvg
    # Linked by the native helpers.
    libmnl
    libnftnl
    (lib.getLib stdenv.cc.cc)
  ];

  inherit dependencies;

  unpackPhase = ''
    runHook preUnpack
    mkdir root
    for deb in "''${srcs[@]}"; do
      dpkg-deb --fsys-tarfile "$deb" | tar -x --no-same-permissions --no-same-owner -C root
    done
    sourceRoot=root
    runHook postUnpack
  '';

  dontBuild = true;
  dontWrapGApps = true;

  installPhase = ''
    runHook preInstall

    site=$out/${python3Packages.python.sitePackages}
    mkdir -p "$site"
    cp -r usr/lib/python3/dist-packages/. "$site/"

    # Debian's easy_install script; replaced by a plain entry point that
    # wrapPythonPrograms then wraps with the dependencies.
    mkdir -p $out/bin
    cat >$out/bin/protonvpn-app <<EOF
    #!${python3Packages.python.interpreter}
    import sys
    from proton.vpn.app.gtk.__main__ import main
    sys.exit(main())
    EOF
    chmod +x $out/bin/protonvpn-app

    # Kept as shipped: the Python wrapper restores argv[0], so the X11
    # WM_CLASS stays "protonvpn-app" (StartupWMClass), and the Wayland app id
    # "proton.vpn.app.gtk" matches the file name.
    install -Dm644 usr/share/applications/proton.vpn.app.gtk.desktop -t $out/share/applications
    install -Dm644 usr/share/icons/hicolor/scalable/apps/proton-vpn-logo.svg \
      -t $out/share/icons/hicolor/scalable/apps

    # System integration from python3-proton-vpn-api-core, with /usr paths
    # pointing into the store. Only active through the NixOS module.
    install -Dm755 usr/libexec/nm-protun-service usr/libexec/proton-vpn-kill-switch-service \
      -t $out/libexec
    install -Dm644 usr/lib/NetworkManager/VPN/nm-protun.name -t $out/lib/NetworkManager/VPN
    install -Dm644 usr/share/dbus-1/system.d/*.conf -t $out/share/dbus-1/system.d
    install -Dm644 usr/share/dbus-1/system-services/*.service -t $out/share/dbus-1/system-services
    install -Dm644 lib/systemd/system/*.service -t $out/lib/systemd/system
    install -Dm644 usr/share/polkit-1/actions/*.policy -t $out/share/polkit-1/actions
    substituteInPlace \
      $out/lib/NetworkManager/VPN/nm-protun.name \
      $out/share/dbus-1/system-services/*.service \
      $out/lib/systemd/system/*.service \
      $out/share/polkit-1/actions/*.policy \
      --replace-quiet /usr/libexec/ $out/libexec/

    for f in usr/share/doc/*/copyright; do
      install -Dm644 "$f" $out/share/licenses/proton-vpn-desktop/"$(basename "$(dirname "$f")")"
    done

    runHook postInstall
  '';

  # For pythonImportsCheck: importing the app sets up its config, cache and
  # runtime dirs.
  postInstall = ''
    export HOME=$(mktemp -d) XDG_RUNTIME_DIR=$(mktemp -d)
  '';

  preFixup = ''
    makeWrapperArgs+=("''${gappsWrapperArgs[@]}")
  '';

  # Run through pkexec as root by the app when another user owns the kill
  # switch. Upstream's `python3 -I` ignores PYTHONPATH, so the search path is
  # baked in. Written after wrapPythonPrograms so it isn't wrapped.
  postFixup = ''
    site=$out/${python3Packages.python.sitePackages}
    cat >$out/libexec/proton-vpn-disable-kill-switch <<EOF
    #!/bin/sh
    exec ${python3Packages.python.interpreter} -I -c 'import runpy, sys; sys.path[:0] = sys.argv.pop(1).split(":"); runpy.run_module("proton.vpn.killswitch.disable", run_name="__main__", alter_sys=True)' \
      "$site:${python3Packages.makePythonPath dependencies}" "\$@"
    EOF
    chmod +x $out/libexec/proton-vpn-disable-kill-switch
  '';

  pythonImportsCheck = [
    "proton.vpn.app.gtk.controller"
    "proton.vpn.backend.firewall_kill_switch"
    "proton.vpn.backend.networkmanager.protocol.openvpn"
    "proton.vpn.backend.networkmanager.protocol.wireguard"
    "proton.vpn.killswitch.disable"
    "proton.vpn.local_agent"
    "proton.vpn.platform"
    "proton.keyring_linux.secretservice"
  ];

  # Registered through networking.networkmanager.plugins (see module.nix).
  passthru.networkManagerPlugin = "VPN/nm-protun.name";

  meta = {
    description = "Proton VPN GTK client, from Proton's official Linux .debs";
    homepage = "https://protonvpn.com";
    downloadPage = "https://protonvpn.com/support/official-linux-vpn-debian";
    changelog = "https://github.com/ProtonVPN/proton-vpn-gtk-app/blob/v${source.version}/CHANGELOG.md";
    # Source headers: "version 3 of the License, or (at your option) any later version".
    license = lib.licenses.gpl3Plus;
    # Python sources plus prebuilt native extensions and helpers.
    sourceProvenance = with lib.sourceTypes; [
      fromSource
      binaryNativeCode
    ];
    platforms = lib.attrNames sources;
    mainProgram = "protonvpn-app";
  };
}
