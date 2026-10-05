{
  pkgs,
  lib ? pkgs.lib,
  ...
}:
let
  zfs = import ../lib/zfs.nix { inherit pkgs; };
  inherit (import ./lib/auto-online.nix { inherit pkgs; }) autoOnline;
in
autoOnline {
  name = "zfs-auto-online";
  zfsPackage = zfs.withLibudev;
  expectRecovery = true;
}
