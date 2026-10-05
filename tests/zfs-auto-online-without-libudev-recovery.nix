{
  pkgs,
  lib ? pkgs.lib,
  ...
}:
let
  zfs = import ../lib/zfs.nix { inherit pkgs; };
  inherit (import ./lib/auto-online.nix { inherit pkgs; }) autoOnlineRecovery;
in
autoOnlineRecovery {
  name = "zfs-auto-online-without-libudev-recovery";
  zfsPackage = zfs.withoutLibudev;
}
