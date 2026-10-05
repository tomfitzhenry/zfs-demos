{
  pkgs,
  lib ? pkgs.lib,
  ...
}:

let
  # Common VM configuration. SCSI is required so that each disk has a
  # /sys/block/sdX/device/delete knob and an individual SCSI host we can
  # rescan to "replug" it. Each extra disk gets its own lsi53c895a HBA and a
  # stable serial, so /dev/disk/by-id/*<serial> is a stable handle.
  common =
    { ... }:
    {
      virtualisation = {
        qemu.diskInterface = "scsi";
        memorySize = 1024;
        cores = 2;
      };
      environment.systemPackages = with pkgs; [
        btrfs-progs
        zfs
        util-linux
      ];
      boot.supportedFilesystems = [ "btrfs" ];
    };

  disk = serial: {
    size = 2048;
    driveConfig.deviceExtraOpts.serial = serial;
  };

  zfsCommon = {
    imports = [ common ];
    boot.supportedFilesystems = [ "zfs" ];
    networking.hostId = "deadbeef";
    boot.zfs.forceImportRoot = false;
    boot.zfs.requestEncryptionCredentials = false;
  };
in
{
  name = "disk-unplug-zfs-btrfs";

  nodes = {
    zfs_raidz1 =
      { ... }:
      {
        imports = [ zfsCommon ];
        virtualisation.emptyDiskImages = [
          (disk "D1")
          (disk "D2")
          (disk "D3")
        ];
      };

    btrfs_raid1 =
      { ... }:
      {
        imports = [ common ];
        virtualisation.emptyDiskImages = [
          (disk "D1")
          (disk "D2")
        ];
      };

    btrfs_single =
      { ... }:
      {
        imports = [ common ];
        virtualisation.emptyDiskImages = [ (disk "D1") ];
      };
  };

  testScript = ''
    import datetime as dt

    # ----- helpers ---------------------------------------------------------

    def diag(m, tag):
        print(f"\n########## DIAG {tag} ##########")
        print(m.succeed("ls -l /dev/disk/by-id/ || true"))
        print(m.succeed("lsblk -o NAME,SIZE,SERIAL,TYPE || true"))
        print(m.succeed("ls /sys/class/scsi_host/ || true"))
        print("########## END DIAG ##########\n")

    def byid(m, serial):
        # Resolve the stable /dev/disk/by-id path for a disk serial.
        out = m.succeed(f"ls -l /dev/disk/by-id/ | grep -- {serial} || true")
        print(f"by-id lookup for {serial}:\n{out}")
        return m.succeed(f"readlink -f /dev/disk/by-id/*{serial}").strip()

    def unplug(m, serial):
        # Emulate physically unplugging a SCSI disk.
        dev = byid(m, serial)
        sd = dev.rsplit("/", 1)[-1]
        host = m.succeed(
            f"basename $(dirname $(dirname $(readlink -f /sys/block/{sd}/device)))"
        ).strip()
        print(f"UNPLUG {serial}: {dev} (sd={sd}, host={host})")
        m.succeed(f"echo 1 > /sys/block/{sd}/device/delete")
        m.succeed("udevadm settle")
        m.succeed(f"test ! -e /dev/disk/by-id/*{serial}")
        print(f"after unplug {serial}:\n{m.succeed('ls -l /dev/disk/by-id/ || true')}")
        return sd

    def replug(m, serial):
        # Rescan every SCSI host. Each disk has its own HBA, so this safely
        # rediscovers the deleted disk (and revalidates the others).
        print(f"REPLUG {serial}: rescanning all SCSI hosts")
        m.succeed("for h in /sys/class/scsi_host/host*; do echo '- - -' > $h/scan; done")
        m.succeed("udevadm settle")
        m.wait_until_succeeds(f"test -e /dev/disk/by-id/*{serial}")
        dev = byid(m, serial)
        print(f"after replug {serial}: {dev}")
        return dev

    def dmesg_tail(m, n=60):
        print(m.succeed(f"dmesg | tail -n {n} || true"))

    # ----- boot ------------------------------------------------------------

    start_all()
    for m in [zfs_raidz1, btrfs_raid1, btrfs_single]:
        m.wait_for_unit("multi-user.target")

    # =======================================================================
    # 1. ZFS raidz1 (3 disks, lose 1): pool stays usable, DEGRADED, no suspend
    # =======================================================================
    with subtest("zfs raidz1 survives losing one disk"):
        z = zfs_raidz1
        diag(z, "zfs_raidz1 boot")

        d1 = byid(z, "D1")
        d2 = byid(z, "D2")
        d3 = byid(z, "D3")
        z.succeed(f"zpool create -f tank raidz1 {d1} {d2} {d3}")
        print(z.succeed("zpool status tank"))

        z.succeed("echo 'original-content' > /tank/orig.txt")
        z.succeed("sha256sum /tank/orig.txt > /tmp/orig.sha")
        z.succeed("sync")

        unplug(z, "D2")
        print(z.succeed("zpool status tank || true"))

        # Force the vdev to be faulted instead of just waiting on timeout.
        z.succeed("zpool scrub tank || true")
        z.wait_until_succeeds(
            "zpool list -H -o health tank | grep -qx DEGRADED",
            timeout=dt.timedelta(minutes=5),
        )
        status = z.succeed("zpool status tank")
        print(status)
        assert "SUSPENDED" not in status, "raidz1 pool suspended unexpectedly"

        # Write while degraded, then read it back.
        z.succeed("echo 'degraded-write' > /tank/degraded.txt")
        z.succeed("sync")
        assert z.succeed("cat /tank/degraded.txt").strip() == "degraded-write"
        z.succeed("sha256sum -c /tmp/orig.sha")

        # Replug and restore redundancy.
        d2b = replug(z, "D2")
        z.succeed(f"zpool online tank {d2b} || zpool clear tank || true")
        z.succeed("zpool wait -t resilver tank", timeout=dt.timedelta(minutes=10))
        print(z.succeed("zpool status tank"))
        z.wait_until_succeeds("zpool list -H -o health tank | grep -qx ONLINE")
        assert "resilver in progress" not in z.succeed("zpool status tank")

        z.succeed("sha256sum -c /tmp/orig.sha")
        assert z.succeed("cat /tank/degraded.txt").strip() == "degraded-write"

    # =======================================================================
    # 2. btrfs raid1 (2 disks, lose 1): keeps running degraded, replug+scrub
    # =======================================================================
    with subtest("btrfs raid1 survives losing one disk"):
        b = btrfs_raid1
        diag(b, "btrfs_raid1 boot")

        d1 = byid(b, "D1")
        d2 = byid(b, "D2")
        b.succeed(f"mkfs.btrfs -f -d raid1 -m raid1 -L btest {d1} {d2}")
        b.succeed("mkdir -p /mnt")
        b.succeed(f"mount {d1} /mnt")
        b.succeed("echo 'original-content' > /mnt/orig.txt")
        b.succeed("sha256sum /mnt/orig.txt > /tmp/orig.sha")
        b.succeed("sync")
        print(b.succeed("btrfs filesystem show /mnt"))

        unplug(b, "D1")
        dmesg_tail(b, 80)

        # Filesystem must still be mounted, writable and readable.
        b.succeed("findmnt /mnt")
        b.succeed("mountpoint -q /mnt")
        b.succeed("echo 'degraded-write' > /mnt/degraded.txt")
        b.succeed("sync")
        assert b.succeed("cat /mnt/degraded.txt").strip() == "degraded-write"
        b.succeed("sha256sum -c /tmp/orig.sha")

        txt = b.succeed(
            "dmesg | grep -iE 'bdev .*errs|lost super block|gone missing|degraded|missing' || true"
        )
        print("btrfs degraded dmesg:\n" + txt)
        assert txt.strip(), "expected a degraded/missing-device message in dmesg"

        # Replug. btrfs device scan re-registers, but does not reattach.
        d1b = replug(b, "D1")
        b.succeed("btrfs device scan || true")
        print(b.succeed("btrfs filesystem show /mnt || true"))
        print(b.succeed("for f in /sys/fs/btrfs/*/devices/*/missing; do echo \"$f: $(cat $f)\"; done || true"))

        # Restore redundancy: remount so both devices are seen, then scrub.
        b.succeed("umount /mnt")
        b.succeed("btrfs device scan")
        b.succeed(f"mount {d1b} /mnt")
        print(b.succeed("btrfs filesystem show /mnt"))
        b.succeed("btrfs scrub start -B /mnt", timeout=dt.timedelta(minutes=10))
        b.succeed(
            "btrfs balance start -dconvert=raid1 -mconvert=raid1 /mnt",
            timeout=dt.timedelta(minutes=10),
        )
        b.succeed("sha256sum -c /tmp/orig.sha")
        assert b.succeed("cat /mnt/degraded.txt").strip() == "degraded-write"
        print(b.succeed("btrfs filesystem show /mnt"))

    # =======================================================================
    # 3. btrfs single device (lose the only disk): I/O fails
    # =======================================================================
    with subtest("btrfs single device craps itself when unplugged"):
        s = btrfs_single
        diag(s, "btrfs_single boot")

        d1 = byid(s, "D1")
        s.succeed(f"mkfs.btrfs -f -L bsingle {d1}")
        s.succeed("mkdir -p /mnt")
        s.succeed(f"mount {d1} /mnt")
        s.succeed("echo 'original-content' > /mnt/orig.txt")
        # A larger file so an O_DIRECT read really has to hit the device.
        s.succeed("dd if=/dev/zero of=/mnt/bigfile bs=1M count=16")
        s.succeed("sha256sum /mnt/bigfile > /tmp/big.sha")
        s.succeed("sync")
        # Control: direct reads work while the device is present.
        s.succeed("dd if=/mnt/bigfile of=/dev/null bs=1M count=1 iflag=direct")

        unplug(s, "D1")
        dmesg_tail(s, 80)

        # Uncache, then read: data on the only (now missing) device is gone.
        s.succeed("echo 3 > /proc/sys/vm/drop_caches")
        s.fail("timeout 30 dd if=/mnt/bigfile of=/dev/null bs=1M count=1 iflag=direct")

        # Durable writes must now fail.
        s.fail("timeout 30 dd if=/dev/zero of=/mnt/newfile bs=1M count=4 conv=fsync")
        s.fail("timeout 30 dd if=/dev/zero of=/mnt/newfile2 bs=1M count=4 conv=fsync")

        txt = s.succeed(
            "dmesg | grep -iE 'emergency shutdown|forced readonly|BTRFS: error|BTRFS error' || true"
        )
        print("btrfs single dmesg:\n" + txt)
        assert txt.strip(), "expected a btrfs emergency-shutdown / I/O-error message"

        # Recovery requires remount after the device returns.
        d1b = replug(s, "D1")
        s.succeed("umount /mnt || umount -l /mnt || true")
        s.succeed("btrfs device scan")
        s.succeed(f"mount {d1b} /mnt")
        assert s.succeed("cat /mnt/orig.txt").strip() == "original-content"
        s.succeed("sha256sum -c /tmp/big.sha")
  '';
}
