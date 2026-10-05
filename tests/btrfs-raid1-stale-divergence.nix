{
  pkgs,
  lib ? pkgs.lib,
  ...
}:

let
  # SCSI is required so each disk has a /sys/block/sdX/device/delete knob and
  # its own SCSI host, which lets us remove and rediscover one disk at a time
  # (the extra disks get a stable serial so /dev/disk/by-id is a stable handle).
  disk = serial: {
    size = 2048;
    driveConfig.deviceExtraOpts.serial = serial;
  };
in
{
  name = "btrfs-raid1-stale-divergence";

  nodes.machine =
    { pkgs, lib, ... }:
    {
      virtualisation = {
        qemu.diskInterface = "scsi";
        memorySize = 1024;
        cores = 2;
        emptyDiskImages = [
          (disk "D1")
          (disk "D2")
        ];
      };
      environment.systemPackages = with pkgs; [
        btrfs-progs
        util-linux
      ];
      boot.supportedFilesystems = [ "btrfs" ];
    };

  testScript = ''
    import datetime as dt
    import re

    # ------------------------------------------------------------------ helpers

    def byid(m, serial):
        return m.succeed(f"readlink -f /dev/disk/by-id/*{serial}").strip()

    def disk_host(m, sd):
        # Each empty disk is attached to its own SCSI HBA. Record the host so
        # a later replug rescans only that disk and does not resurrect another
        # disk that was deliberately left unplugged.
        return m.succeed(
            f"basename $(dirname $(dirname $(readlink -f /sys/block/{sd}/device)))"
        ).strip()

    def unplug(m, serial):
        dev = byid(m, serial)
        sd = dev.rsplit("/", 1)[-1]
        host = disk_host(m, sd)
        print(f"UNPLUG {serial}: {dev} (sd={sd}, host={host})")
        m.succeed(f"echo 1 > /sys/block/{sd}/device/delete")
        m.succeed("udevadm settle")
        m.succeed(f"test ! -e /dev/disk/by-id/*{serial}")
        return host

    def replug(m, serial, host):
        print(f"REPLUG {serial}: scanning only {host}")
        m.succeed(f"echo '- - -' > /sys/class/scsi_host/{host}/scan")
        m.succeed("udevadm settle")
        m.wait_until_succeeds(f"test -e /dev/disk/by-id/*{serial}")
        dev = byid(m, serial)
        print(f"after replug {serial}: {dev}")
        return dev

    def gen(m, dev):
        return int(
            m.succeed(
                f"btrfs inspect-internal dump-super -f {dev} 2>/dev/null "
                f"| awk '/^generation/ {{print $2; exit}}'"
            ).strip()
        )

    def scrub_errors(m, path):
        out = m.succeed(
            f"btrfs scrub start -B {path} 2>&1", timeout=dt.timedelta(minutes=10)
        )
        print("===== SCRUB OUTPUT =====\n" + out + "\n===== END SCRUB =====")
        # Whether btrfs also reports *data* verify errors is allocation
        # dependent; the stale superblock generation is always reported.
        summary = re.search(r"Error summary:\s+(\S+)", out)
        corrected = re.search(r"Corrected:\s+(\d+)", out)
        uncorrectable = re.search(r"Uncorrectable:\s+(\d+)", out)
        assert "Status:" in out and "finished" in out, "scrub did not finish:\n" + out
        assert summary, "scrub did not report an error summary:\n" + out
        assert corrected, "scrub did not report a Corrected count:\n" + out
        assert uncorrectable, "scrub did not report an Uncorrectable count:\n" + out
        return (
            summary.group(1),
            int(corrected.group(1)),
            int(uncorrectable.group(1)),
        )

    # --------------------------------------------------------------------- boot

    start_all()
    machine.wait_for_unit("multi-user.target")
    print("KERNEL:", machine.succeed("uname -r").strip())
    print(machine.succeed("ls -l /dev/disk/by-id/"))

    # =========================================================================
    # 1. A returning mirror, mounted on its own, silently serves stale data.
    #
    # D1 is unplugged, new data is written (only to D2), then D1 comes back.
    # Mounting the returned device alone must not pretend it is current: either
    # it refuses/EIOs (safe) or it serves the pre-divergence contents (stale).
    # =========================================================================
    with subtest("returning stale mirror serves old data when mounted alone"):
        d1 = byid(machine, "D1")
        d2 = byid(machine, "D2")
        print(f"D1={d1} D2={d2}")

        machine.succeed(f"mkfs.btrfs -f -d raid1 -m raid1 -L btest {d1} {d2}")
        machine.succeed("mkdir -p /mnt")
        machine.succeed(f"mount {d1} /mnt")
        machine.succeed("printf 'GEN1\\n' > /mnt/file")
        machine.succeed("sync")
        sha_gen1 = machine.succeed("sha256sum /mnt/file").strip()
        print("GEN1 sha:", sha_gen1)
        print("generation before unplug: D1=%d D2=%d" % (gen(machine, d1), gen(machine, d2)))

        h1 = unplug(machine, "D1")
        machine.succeed("printf 'GEN2\\n' > /mnt/file")
        machine.succeed("printf 'NEWDATA\\n' > /mnt/newfile")
        machine.succeed("sync")
        sha_gen2 = machine.succeed("sha256sum /mnt/file").strip()
        print("GEN2 sha (written only to D2):", sha_gen2)
        assert sha_gen2 != sha_gen1
        # Read D2's generation while it is still present.
        g_current = gen(machine, d2)
        print("current D2 generation:", g_current)

        # Unmount while D1 is still gone so D1's stale state is frozen, then
        # remove D2 as well and bring back only D1.
        machine.succeed("umount /mnt")
        h2 = unplug(machine, "D2")
        d1b = replug(machine, "D1", h1)

        g_stale = gen(machine, d1b)
        print(f"generations: stale D1={g_stale} (returned), current D2={g_current}")
        assert g_stale < g_current, "returned device is not behind the current one"

        rc, mountout = machine.execute(f"mount -o degraded {d1b} /mnt")
        print(f"mount -o degraded rc={rc} out={mountout!r}")
        assert rc == 0, f"degraded mount of the stale device failed: {mountout!r}"
        mounted = machine.succeed("findmnt -n /mnt")
        print("mounted via:", machine.succeed("findmnt -no SOURCE /mnt"))
        assert "btrfs" in mounted

        # Clear the ring buffer so the reads below are the only thing inspected.
        machine.succeed("dmesg -C")
        machine.succeed("echo 3 > /proc/sys/vm/drop_caches")
        for i in range(1, 6):
            rc, out = machine.execute("cat /mnt/file")
            print(f"read /mnt/file #{i}: rc={rc} out={out!r}")
        got = machine.succeed("cat /mnt/file")
        print("served content:", repr(got))
        assert got == "GEN1\n", f"expected stale GEN1, got {got!r}"
        assert machine.succeed("sha256sum /mnt/file").strip() == sha_gen1
        # The file created while degraded must not exist on the stale mirror.
        rc, _ = machine.execute("cat /mnt/newfile")
        print("read /mnt/newfile rc (expect nonzero = ENOENT):", rc)
        assert rc != 0
        readlog = machine.succeed("dmesg | grep -iE 'BTRFS error|checksum|csum|corrupt' || true")
        print("read-time errors (expect none):", repr(readlog))
        assert readlog.strip() == "", "serving stale data must be silent, but errors were logged"

        machine.succeed("umount /mnt")
        print("btrfs filesystem show after stale mount:\n" + machine.succeed("btrfs filesystem show /mnt 2>&1 || true"))
        machine.execute("btrfs device scan || true")

        # Restore both devices; the newer mirror wins and current data is back.
        d2b = replug(machine, "D2", h2)
        machine.succeed("btrfs device scan || true")
        d1c = byid(machine, "D1")
        print(f"after both return: D1={d1c} D2={d2b}")
        print("generations: D1=%d D2=%d" % (gen(machine, d1c), gen(machine, d2b)))
        machine.succeed(f"mount {d2b} /mnt")
        print("full-mount content:", repr(machine.succeed("cat /mnt/file")))
        assert machine.succeed("cat /mnt/file") == "GEN2\n"
        machine.succeed("umount /mnt")

    # =========================================================================
    # 2. With both mirrors back, the newest generation is served, and scrub
    #    detects and repairs the divergence.
    # =========================================================================
    with subtest("scrub reconciles divergence once both mirrors are present"):
        d1 = byid(machine, "D1")
        d2 = byid(machine, "D2")
        machine.succeed(f"mkfs.btrfs -f -d raid1 -m raid1 -L scrubtest {d1} {d2}")
        machine.succeed(f"mount {d1} /mnt")
        machine.succeed("printf 'BASE\\n' > /mnt/f")
        machine.succeed("sync")

        h1 = unplug(machine, "D1")
        machine.succeed("printf 'DIVERGED\\n' > /mnt/f")
        machine.succeed("printf 'EXTRA\\n' > /mnt/g")
        machine.succeed("sync")
        machine.succeed("umount /mnt")

        d1b = replug(machine, "D1", h1)
        g_stale = gen(machine, d1b)
        g_current = gen(machine, d2)
        print(f"divergent superblock generations: D1={g_stale} D2={g_current}")
        assert g_stale < g_current, "mirrors should have diverged in generation"

        machine.succeed("btrfs device scan || true")
        machine.succeed(f"mount {d2} /mnt")
        print(machine.succeed("btrfs filesystem show /mnt"))
        assert machine.succeed("cat /mnt/f") == "DIVERGED\n", "newest mirror should be served"
        assert machine.succeed("cat /mnt/g") == "EXTRA\n"

        summary, corrected, uncorrectable = scrub_errors(machine, "/mnt")
        print(f"scrub summary={summary!r} corrected={corrected} uncorrectable={uncorrectable}")
        # The returned mirror's superblock is behind, so scrub always reports
        # (and repairs) at least that divergence.
        assert re.search(r"(super|verify)=[1-9]", summary), "scrub saw no divergence"
        assert uncorrectable == 0

        print(machine.succeed("btrfs device stats /mnt || true"))
        g1 = gen(machine, d1b)
        g2 = gen(machine, d2)
        print(f"generations after scrub: D1={g1} D2={g2}")
        assert g1 == g2, "scrub should have brought both mirrors to the same generation"
        assert machine.succeed("cat /mnt/f") == "DIVERGED\n"
        assert machine.succeed("cat /mnt/g") == "EXTRA\n"
        machine.succeed("umount /mnt")

        # After scrub the previously stale mirror must now hold the new data:
        # mount it alone and confirm it no longer serves the old contents.
        machine.succeed("dmesg -C")
        h2 = unplug(machine, "D2")
        d1c = byid(machine, "D1")
        machine.succeed(f"mount -o degraded {d1c} /mnt")
        print("post-scrub stale-mirror f:", repr(machine.succeed("cat /mnt/f")))
        assert machine.succeed("cat /mnt/f") == "DIVERGED\n"
        assert machine.succeed("cat /mnt/g") == "EXTRA\n"
        machine.succeed("umount /mnt")
        replug(machine, "D2", h2)
  '';
}
