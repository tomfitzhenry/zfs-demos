# Local stand-in for the upstream fix that links zed against libudev. ZED's
# vdev auto-online / auto-replace handling requires libudev
# (config/user-libudev.m4); without it ZED compiles a no-op disk-event stub
# (cmd/zed/zed_disk_event.c) and never sees udev add events.
# https://github.com/openzfs/zfs/blob/master/config/user-libudev.m4
{ pkgs }:
let
  systemdMinimal = pkgs.systemdMinimal;
in
{
  # Stock zfs plus the libudev dependency: the "recovery works" case.
  withLibudev = pkgs.zfs.overrideAttrs (old: {
    buildInputs = (old.buildInputs or [ ]) ++ [ systemdMinimal ];
  });

  # The same package with libudev removed, so ZED never auto-onlines a
  # returned vdev: the negative characterisation case.
  withoutLibudev = pkgs.zfs.overrideAttrs (old: {
    buildInputs = builtins.filter (p: (p.outPath or null) != systemdMinimal.outPath) (
      old.buildInputs or [ ]
    );
  });
}
