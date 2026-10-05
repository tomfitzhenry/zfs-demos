{
  description = "ZFS vs BTRFS failure-resilience demos as NixOS VM tests";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = lib.genAttrs systems;

      testFiles = {
        zfs-raw-send = ./tests/zfs-raw-send.nix;
        zfs-low-memory = ./tests/zfs-low-memory.nix;
        zfs-auto-online = ./tests/zfs-auto-online.nix;
        zfs-auto-online-without-libudev = ./tests/zfs-auto-online-without-libudev.nix;
        zfs-auto-online-without-libudev-recovery = ./tests/zfs-auto-online-without-libudev-recovery.nix;
        disk-unplug-zfs-btrfs = ./tests/disk-unplug-zfs-btrfs.nix;
        btrfs-raid1-stale-divergence = ./tests/btrfs-raid1-stale-divergence.nix;
      };

      # CI runners generally lack /dev/kvm. This nixpkgs supports
      # requiredFeatures.kvm (nixos/lib/testing/run.nix), so disable it to let
      # the VMs run under QEMU TCG emulation instead of failing the feature gate.
      mkTest =
        pkgs: path:
        pkgs.testers.runNixOSTest ((import path { inherit pkgs; }) // { requiredFeatures.kvm = false; });
    in
    {
      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        lib.mapAttrs (_name: path: mkTest pkgs path) testFiles
      );

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt-rfc-style);

      # `nix run .#<name>` drops into the interactive test driver.
      apps = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          checks = lib.mapAttrs (_name: path: mkTest pkgs path) testFiles;
        in
        lib.mapAttrs (_name: check: {
          type = "app";
          program = "${check.driverInteractive}/bin/nixos-test-driver";
        }) checks
      );
    };
}
