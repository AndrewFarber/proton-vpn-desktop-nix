# NixOS module: installs the app and the system-level pieces a Debian install
# of Proton VPN gets from its packages, which a user profile can't provide.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.programs.proton-vpn-desktop;
in
{
  options.programs.proton-vpn-desktop = {
    enable = lib.mkEnableOption "the Proton VPN desktop app";

    package = lib.mkOption {
      type = lib.types.package;
      # Built against the system's nixpkgs, so the app shares GTK, Python and
      # libnm with the NetworkManager daemon it talks to.
      default = pkgs.callPackage ./package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage \"\${proton-vpn-desktop-nix}/package.nix\" { }";
      description = "The proton-vpn-desktop package to use.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Every connection type (OpenVPN, WireGuard, protun) is a NetworkManager
    # connection; without the daemon the app starts but can't connect.
    assertions = [
      {
        assertion = config.networking.networkmanager.enable;
        message = ''
          programs.proton-vpn-desktop needs NetworkManager: the app creates
          all of its VPN connections through it. Remove
          `networking.networkmanager.enable = false`, or use Proton's
          WireGuard/OpenVPN config files with networking.wg-quick or
          services.openvpn instead of this app.
        '';
      }
    ];

    # The app drives NetworkManager over D-Bus: WireGuard is built in,
    # OpenVPN needs its plugin, and protun (behind a server-side feature
    # flag) is the plugin shipped in the package.
    networking.networkmanager = {
      enable = lib.mkDefault true;
      plugins = [
        pkgs.networkmanager-openvpn
        cfg.package
      ];
    };

    # Listing the package as a plugin also adds it to services.dbus.packages,
    # which installs the protun bus policy and the D-Bus-activated, root-run
    # firewall kill switch service.

    environment.systemPackages = [ cfg.package ];

    # Polkit action for turning off another user's kill switch.
    security.polkit.enable = lib.mkDefault true;

    # proton-vpn-kill-switch-boot.service, for the permanent kill switch.
    # The app enables it at runtime with systemctl, which NixOS doesn't
    # allow, so it stays disabled unless enabled here declaratively.
    systemd.packages = [ cfg.package ];
  };
}
