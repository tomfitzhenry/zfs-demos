{
  pkgs,
  lib ? pkgs.lib,
  ...
}:
{
  name = "zfs-raw-send";

  meta.maintainers = with lib.maintainers; [ tomfitzhenry ];

  nodes.machine =
    { pkgs, lib, ... }:
    {
      virtualisation.emptyDiskImages = [
        1024
        1024
      ];
      virtualisation.memorySize = 1024;

      boot.supportedFilesystems = [ "zfs" ];
      networking.hostId = "deadbeef";
      boot.zfs.forceImportRoot = false;
      boot.zfs.requestEncryptionCredentials = false;

      environment.systemPackages = [ pkgs.zfs ];
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    with subtest("create encrypted source pool and dataset"):
        machine.succeed(
            "printf 'hunter2-hunter2\\n' > /run/zfskey",
            "chmod 600 /run/zfskey",
            "zpool create -f srcpool /dev/vdb",
            "zpool create -f dstpool /dev/vdc",
            "zfs create -o encryption=aes-256-gcm -o keyformat=passphrase "
            + "-o keylocation=file:///run/zfskey srcpool/vault",
            "zfs get -H -o value keystatus srcpool/vault",
        )

    with subtest("populate snapshots"):
        machine.succeed(
            "printf 'SUPERSECRETPLAINTEXTMARKER12345\\n' > /srcpool/vault/secret",
            "head -c 100000 /dev/urandom > /srcpool/vault/random",
            "zfs snapshot srcpool/vault@snap1",
            "printf 'MORE-TRAILING-PLAINTEXT\\n' >> /srcpool/vault/secret",
            "head -c 100000 /dev/urandom > /srcpool/vault/random",
            "printf 'EXTRA-FILE-CONTENT\\n' > /srcpool/vault/extra",
            "zfs snapshot srcpool/vault@snap2",
        )

    with subtest("record reference checksums"):
        machine.succeed(
            "sha256sum /srcpool/vault/secret | cut -d' ' -f1 > /run/ref.live",
            "sha256sum /srcpool/vault/.zfs/snapshot/snap1/secret | cut -d' ' -f1 > /run/ref.snap1",
            "sha256sum /srcpool/vault/.zfs/snapshot/snap2/secret | cut -d' ' -f1 > /run/ref.snap2",
        )

    with subtest("raw send needs no key; untrusted relay cannot read"):
        # The live dataset must be unmounted before its key can be unloaded.
        machine.succeed(
            "zfs unmount srcpool/vault",
            "zfs unload-key srcpool/vault",
            "zfs get -H -o value keystatus srcpool/vault",
            "zfs send -w srcpool/vault@snap1 > /run/full.raw",
        )
        # The relay holding the raw stream must never see the plaintext marker.
        machine.fail("grep -a -q SUPERSECRETPLAINTEXTMARKER12345 /run/full.raw")
        print(
            "source keystatus after unload-key: "
            + machine.succeed("zfs get -H -o value keystatus srcpool/vault").strip()
        )
        print(
            "full.raw plaintext-marker grep rc: "
            + str(machine.execute("grep -a -q SUPERSECRETPLAINTEXTMARKER12345 /run/full.raw")[0])
        )

    with subtest("raw full receive to untrusted destination"):
        machine.succeed(
            "cat /run/full.raw | zfs receive -u dstpool/vault",
            "zfs list -t snapshot -H -o name dstpool/vault@snap1",
            "test \"$(zfs get -H -o value keystatus dstpool/vault)\" = unavailable",
            "test \"$(zfs get -H -o value encryptionroot dstpool/vault)\" = dstpool/vault",
        )
        print(
            "dstpool/vault keystatus after raw receive: "
            + machine.succeed("zfs get -H -o value keystatus dstpool/vault").strip()
        )

    with subtest("raw incremental send/receive through relay"):
        machine.succeed(
            "zfs send -w -i srcpool/vault@snap1 srcpool/vault@snap2 > /run/inc.raw",
        )
        machine.fail("grep -a -q SUPERSECRETPLAINTEXTMARKER12345 /run/inc.raw")
        print(
            "inc.raw plaintext-marker grep rc: "
            + str(machine.execute("grep -a -q SUPERSECRETPLAINTEXTMARKER12345 /run/inc.raw")[0])
        )
        machine.succeed(
            "cat /run/inc.raw | zfs receive -u dstpool/vault",
            "zfs list -t snapshot -H -o name dstpool/vault@snap2",
        )

    with subtest("raw incremental without base snapshot is rejected"):
        machine.succeed(
            "zfs create -o encryption=aes-256-gcm -o keyformat=passphrase "
            + "-o keylocation=file:///run/zfskey dstpool/nobase",
        )
        # Capture stderr from a single attempt and assert on the reason.
        machine.succeed(
            "zfs receive -u dstpool/nobase < /run/inc.raw 2> /run/nobase.err || true",
            "grep -q 'match incremental source' /run/nobase.err",
        )

    with subtest("load key and verify contents match"):
        machine.succeed(
            "zfs load-key -L file:///run/zfskey dstpool/vault",
            "zfs mount dstpool/vault",
            "sha256sum /dstpool/vault/secret | cut -d' ' -f1 > /run/got.live",
            "sha256sum /dstpool/vault/.zfs/snapshot/snap1/secret | cut -d' ' -f1 > /run/got.snap1",
            "sha256sum /dstpool/vault/.zfs/snapshot/snap2/secret | cut -d' ' -f1 > /run/got.snap2",
            "diff /run/ref.live /run/got.live",
            "diff /run/ref.snap1 /run/got.snap1",
            "diff /run/ref.snap2 /run/got.snap2",
        )
  '';
}
