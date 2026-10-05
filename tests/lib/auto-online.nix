{ pkgs }:
let
  # A mirror leg is physically unplugged and replugged entirely from the host
  # through the QEMU monitor, over a virtio-scsi controller: `device_del`
  # disconnects the leg and `device_add scsi-hd` reconnects it, and the guest's
  # own SCSI stack emits the udev remove/add events. The test runs no in-guest
  # device/delete, no host rescan and no `udevadm settle`, and no
  # `zpool online`/`clear`/`replace`/`attach`/`detach`, so any recovery is
  # ZED's doing alone.
  #
  # SCSI (rather than virtio-blk) is deliberate: ZED matches a returned vdev by
  # its persistent devid, which zfs_device_get_devid builds from ID_BUS and a
  # /dev/disk/by-id link. SCSI gives ID_BUS=scsi and the link
  # /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_<serial>; virtio-blk provides
  # neither.
  #
  # The pool is a 2-disk mirror created with primarycache=none. Leg A is pulled,
  # foo is written (landing only on the surviving leg B) and A is replugged.
  # The decisive read is then done with B pulled and the page cache dropped:
  # over a mirror it can only succeed if ZED resilvered A from its DTL, another
  # leg cannot mask an unrecovered A.
  #
  # The userspace package is supplied by the caller: the positive leaf uses the
  # with-libudev build from ../../lib/zfs.nix, the negative leaves the
  # libudev-less one. `boot.zfs.package` makes the zfs-zed unit's ExecStart
  # refer to that same zed binary (the unit is taken from
  # `systemd.packages = [ cfgZfs.package ]`).
  mkNode =
    zfsPackage:
    { ... }:
    {
      boot.supportedFilesystems = [ "zfs" ];
      boot.zfs.package = zfsPackage;
      boot.zfs.forceImportRoot = false;
      networking.hostId = "deadbeef";
      virtualisation.qemu.options = [
        "-device"
        "virtio-scsi-pci,id=scsi0"
      ];
    };

  # Python shared by all three leaves: the host-side QEMU-monitor hotplug
  # machinery and the persistent-devid helpers.
  pythonHelpers = ''
    import time
    from datetime import timedelta

    DISK_BYTES = 2048 * 1024 * 1024
    # Backend/device id -> explicit SCSI serial. The serial is what udev
    # turns into the persistent /dev/disk/by-id link that
    # zfs_device_get_devid records on the vdev and ZED later matches.
    SERIALS = {"diskA": "ZA", "diskB": "ZB"}

    def clean(out):
        return " | ".join(
            line.strip()
            for line in out.splitlines()
            if line.strip() and "(qemu)" not in line
        )

    def attach(name, serial):
        # QEMU keeps an if=none block backend across device_del, so a
        # second drive_add is expected to report a duplicate id; that is
        # harmless.
        img = hotplug.state_dir / f"{name}.img"
        if not img.exists():
            with open(img, "wb") as f:
                f.truncate(DISK_BYTES)
        out = hotplug.send_monitor_command(
            f"drive_add 0 id={name},if=none,file={img},format=raw"
        )
        if "Error" in out and "Duplicate ID" not in out:
            raise Exception(f"drive_add {name}: {clean(out)}")
        # device_del is asynchronous, so retry until QEMU frees the id.
        for _ in range(60):
            out = hotplug.send_monitor_command(
                f"device_add scsi-hd,id={name},drive={name},bus=scsi0.0,serial={serial}"
            )
            if "Error" not in out:
                return
            time.sleep(1)
        raise Exception(f"device_add {name}: {clean(out)}")

    def unplug(name):
        out = hotplug.send_monitor_command(f"device_del {name}")
        if "Error" in out:
            raise Exception(f"device_del {name}: {clean(out)}")

    def by_id(serial):
        return f"/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_{serial}"

    def wait_disk(serial):
        dev = by_id(serial)
        hotplug.wait_until_succeeds(
            f"test -e {dev}", timeout=timedelta(seconds=120)
        )
        return dev
  '';

  # Positive (`expectRecovery = true`) and negative (`expectRecovery = false`)
  # variants of the same hands-free scenario. The negative variant is the
  # failing side of the positive test: it asserts the broken behaviour, which
  # is stable because the libudev-less override is deterministic.
  autoOnline =
    {
      name,
      zfsPackage ? pkgs.zfs,
      expectRecovery,
    }:
    {
      inherit name;

      nodes.hotplug = mkNode zfsPackage;

      testScript = pythonHelpers + ''
        # Whether ZED's libudev disk-event agent is expected to recover the
        # returned leg hands-free.
        RECOVER = ${if expectRecovery then "True" else "False"}

        hotplug.wait_for_unit("multi-user.target", timeout=timedelta(minutes=5))

        with subtest("ZED auto-onlines a physically returned mirror leg"):
            for name, serial in SERIALS.items():
                attach(name, serial)
            a, b = wait_disk(SERIALS["diskA"]), wait_disk(SERIALS["diskB"])

            # failmode=continue makes a lost mirror leg return an error
            # instead of suspending the pool, so a read against a broken
            # mirror cannot wedge the harness.
            hotplug.succeed(
                f"zpool create -f -o failmode=continue -O primarycache=none tank mirror {a} {b}",
                timeout=timedelta(seconds=120),
            )
            hotplug.succeed(
                "zfs create -o primarycache=none tank/data",
                timeout=timedelta(seconds=60),
            )
            # primarycache=none is set before any test file is written, so the
            # decisive read can never be served from the ARC.
            cache = hotplug.succeed(
                "zfs get -H -o value primarycache tank/data",
                timeout=timedelta(seconds=60),
            ).strip()
            print("tank/data primarycache =", cache)
            assert cache == "none", cache

            # A control file present on both legs, checksummed now. foo's
            # expected hash is recorded once leg A is gone.
            hotplug.succeed(
                "printf pre > /tank/data/pre; sync; sha256sum /tank/data/pre > /tmp/pre.sha",
                timeout=timedelta(seconds=120),
            )

            # Host-side unplug of leg A.
            unplug("diskA")
            hotplug.wait_until_fails(
                f"test -e {a}", timeout=timedelta(seconds=120)
            )
            hotplug.wait_until_succeeds(
                "zpool list -H -o health tank | grep -qx DEGRADED",
                timeout=timedelta(seconds=120),
            )
            # foo is written while the pool is degraded, so only the
            # surviving leg B can receive it.
            hotplug.succeed(
                "printf foo > /tank/data/foo; sync; sha256sum /tank/data/foo > /tmp/foo.sha",
                timeout=timedelta(seconds=120),
            )

            # Host-side replug of leg A. No zpool repair verb is issued.
            attach("diskA", SERIALS["diskA"])
            wait_disk(SERIALS["diskA"])

            if RECOVER:
                # Gate on the DTL-driven resilver finishing, then health.
                hotplug.wait_until_succeeds(
                    "zpool status tank | grep -q 'resilvered.*with 0 errors'",
                    timeout=timedelta(seconds=240),
                )
                hotplug.wait_until_succeeds(
                    "zpool status -x | grep -qx 'all pools are healthy'",
                    timeout=timedelta(seconds=120),
                )
                status = hotplug.succeed(
                    "zpool status tank", timeout=timedelta(seconds=60)
                )
                print(status)
                assert "state: ONLINE" in status, status
                assert "resilvered" in status and "with 0 errors" in status, status
                assert (
                    hotplug.succeed(
                        "zpool get -H -o value health tank",
                        timeout=timedelta(seconds=60),
                    ).strip()
                    == "ONLINE"
                )
            else:
                # A zed built without libudev never sees the SCSI add event,
                # so leg A is never onlined and no resilver is started.
                hotplug.succeed(
                    "zpool list -H -o health tank | grep -qx DEGRADED",
                    timeout=timedelta(seconds=60),
                )
                time.sleep(60)
                status = hotplug.succeed(
                    "zpool status tank", timeout=timedelta(seconds=60)
                )
                print(status)
                assert "state: DEGRADED" in status, status
                assert "resilvered" not in status, status
                # The returned leg A is present again but still not onlined.
                assert "REMOVED" in status or "FAULTED" in status, status
                assert (
                    hotplug.succeed(
                        "zpool get -H -o value health tank",
                        timeout=timedelta(seconds=60),
                    ).strip()
                    == "DEGRADED"
                )
                # Q4: the breakage is visible, not silent. zpool status -x
                # prints unhealthy pools and their fix, so this must not read
                # "all pools are healthy".
                xstatus = hotplug.succeed(
                    "zpool status -x", timeout=timedelta(seconds=60)
                )
                print(xstatus)
                assert "all pools are healthy" not in xstatus, xstatus
                assert "DEGRADED" in xstatus, xstatus
                # Q1: while the surviving leg B is present the write is still
                # readable and checksum-correct, i.e. unreplicated, not lost.
                readback = hotplug.succeed(
                    "cat /tank/data/foo", timeout=timedelta(seconds=60)
                ).strip()
                print("read /tank/data/foo while degraded:", readback)
                assert readback == "foo", readback
                hotplug.succeed(
                    "sha256sum -c /tmp/foo.sha", timeout=timedelta(seconds=60)
                )

            # Pull B, the leg that certainly holds foo, and drop the page
            # cache so the read must come from a vdev. Over a 2-disk mirror
            # this can only work if ZED resilvered A; otherwise A is stale
            # and B is gone.
            unplug("diskB")
            hotplug.wait_until_fails(
                f"test -e {b}", timeout=timedelta(seconds=120)
            )
            hotplug.succeed(
                "sync; echo 3 > /proc/sys/vm/drop_caches",
                timeout=timedelta(seconds=120),
            )

            if RECOVER:
                readback = hotplug.succeed(
                    "timeout 60 cat /tank/data/foo",
                    timeout=timedelta(seconds=90),
                ).strip()
                print("read back /tank/data/foo with leg B pulled:", readback)
                assert readback == "foo", readback
                hotplug.succeed(
                    "timeout 60 sha256sum -c /tmp/foo.sha",
                    timeout=timedelta(seconds=90),
                )
                hotplug.succeed(
                    "timeout 60 sha256sum -c /tmp/pre.sha",
                    timeout=timedelta(seconds=90),
                )

                # Reinsert B and let ZED heal the mirror again, hands-free.
                attach("diskB", SERIALS["diskB"])
                wait_disk(SERIALS["diskB"])
                hotplug.wait_until_succeeds(
                    "zpool status -x | grep -qx 'all pools are healthy'",
                    timeout=timedelta(seconds=240),
                )
            else:
                # Without zed's libudev agent the write is now lost: A never
                # received foo and B is unplugged.
                err = hotplug.fail(
                    "timeout 60 cat /tank/data/foo 2>&1",
                    timeout=timedelta(seconds=90),
                )
                print("read after losing the last current leg:", err)
                assert (
                    "Input/output error" in err
                    or "I/O error" in err
                    or "No such device or address" in err
                ), err
      '';
    };

  # Follow-up to auto-online-without-libudev. ZED's disk-event agent is only
  # the *event-driven* online/replace trigger; the resilver itself is kernel
  # DTL logic. With libudev removed from zed (so it can never see the SCSI add
  # event) a returned leg is still repairable: an admin `zpool online` starts a
  # resilver, and a plain `zpool export` + `zpool import` (what a reboot does)
  # starts one too, because spa_load_impl() calls vdev_resilver_needed() and
  # requests SPA_ASYNC_RESILVER. This leaf demonstrates both, and then the only
  # true-loss condition: losing the surviving leg before any repair.
  autoOnlineRecovery =
    {
      name,
      zfsPackage ? pkgs.zfs,
    }:
    {
      inherit name;

      nodes.hotplug = mkNode zfsPackage;

      testScript = pythonHelpers + ''
        hotplug.wait_for_unit("multi-user.target", timeout=timedelta(minutes=5))

        # This zed was built with systemdMinimal removed from buildInputs, so
        # configure dropped HAVE_LIBUDEV and the disk-event agent is a no-op.
        # Prove the missing dependency instead of assuming it.
        zed = hotplug.succeed("command -v zed").strip()
        print("zed =", zed)
        hotplug.fail(f"ldd {zed} | grep -q libudev")

        def break_mirror_and_write(path, content):
            # Unplug A and write a file. Mirror writes are issued to every leg,
            # so this both forces the kernel to notice the loss (an idle pool
            # can otherwise hold the dead vdev open indefinitely) and lands the
            # file only on B. Replug A afterwards without onlining it.
            unplug("diskA")
            hotplug.wait_until_fails(
                f"test -e {a}", timeout=timedelta(seconds=120)
            )
            hotplug.succeed(
                f"printf {content} > {path}; sync", timeout=timedelta(seconds=120)
            )
            hotplug.wait_until_succeeds(
                "zpool list -H -o health tank | grep -qx DEGRADED",
                timeout=timedelta(seconds=120),
            )
            attach("diskA", SERIALS["diskA"])
            wait_disk(SERIALS["diskA"])

        with subtest("without zed, admin online repairs the DTL"):
            for name, serial in SERIALS.items():
                attach(name, serial)
            a, b = wait_disk(SERIALS["diskA"]), wait_disk(SERIALS["diskB"])

            hotplug.succeed(
                f"zpool create -f -o failmode=continue -O primarycache=none tank mirror {a} {b}",
                timeout=timedelta(seconds=120),
            )
            hotplug.succeed(
                "zfs create -o primarycache=none tank/data",
                timeout=timedelta(seconds=60),
            )
            hotplug.succeed(
                "printf pre > /tank/data/pre; sync; sha256sum /tank/data/pre > /tmp/pre.sha",
                timeout=timedelta(seconds=120),
            )

            break_mirror_and_write("/tank/data/foo", "foo")
            hotplug.succeed(
                "sha256sum /tank/data/foo > /tmp/foo.sha; sync",
                timeout=timedelta(seconds=60),
            )

            # Q4: the breakage is visible, and Q1: the write is unreplicated,
            # not lost, while the surviving leg exists.
            status = hotplug.succeed("zpool status tank")
            print(status)
            assert "state: DEGRADED" in status, status
            assert "REMOVED" in status or "FAULTED" in status, status
            assert "resilvered" not in status, status
            xstatus = hotplug.succeed("zpool status -x")
            print(xstatus)
            assert "all pools are healthy" not in xstatus, xstatus
            assert hotplug.succeed("cat /tank/data/foo").strip() == "foo"
            hotplug.succeed("sha256sum -c /tmp/foo.sha")

            # Nothing recovers unaided within a bounded window.
            time.sleep(20)
            assert "resilvered" not in hotplug.succeed("zpool status tank")

            # Admin path: online the returned leg. zed has no libudev, so this
            # recovery is the kernel's alone.
            hotplug.succeed(f"zpool online tank {a}")
            hotplug.wait_until_succeeds(
                "zpool status tank | grep -q 'resilvered.*with 0 errors'",
                timeout=timedelta(seconds=240),
            )
            hotplug.wait_until_succeeds(
                "zpool status -x | grep -qx 'all pools are healthy'",
                timeout=timedelta(seconds=120),
            )
            assert "state: ONLINE" in hotplug.succeed("zpool status tank")
            assert hotplug.succeed("cat /tank/data/foo").strip() == "foo"
            hotplug.succeed("sha256sum -c /tmp/foo.sha")

        with subtest("without zed, export/import repairs the DTL"):
            # Break the mirror again; bar lands only on B.
            break_mirror_and_write("/tank/data/bar", "bar")
            hotplug.succeed(
                "sha256sum /tank/data/bar > /tmp/bar.sha; sync",
                timeout=timedelta(seconds=60),
            )
            status = hotplug.succeed("zpool status tank")
            assert "state: DEGRADED" in status, status
            assert "REMOVED" in status or "FAULTED" in status, status
            assert "resilver in progress" not in status, status
            scan_before = hotplug.succeed(
                "zpool status tank | grep -m1 scan:"
            ).strip()
            print("scan before import:", scan_before)

            # Simulate a reboot: export then import. No `zpool online` is
            # issued and zed has no libudev, so any resilver here is the
            # kernel's spa_load_impl -> vdev_resilver_needed -> SPA_ASYNC_RESILVER.
            hotplug.succeed(
                "zpool export -f tank", timeout=timedelta(seconds=120)
            )
            hotplug.succeed(
                "zpool import -d /dev/disk/by-id tank",
                timeout=timedelta(seconds=120),
            )
            hotplug.succeed("zfs mount -a", timeout=timedelta(seconds=120))

            # The kernel itself must start a DTL resilver on import: wait for a
            # completed scan that differs from the pre-import one, so the
            # earlier admin resilver cannot satisfy the check.
            deadline = time.time() + 240
            scan_after = scan_before
            while time.time() < deadline:
                scan_after = hotplug.succeed(
                    "zpool status tank | grep -m1 scan:"
                ).strip()
                if (
                    scan_after != scan_before
                    and "with 0 errors" in scan_after
                    and "in progress" not in scan_after
                ):
                    break
                time.sleep(2)
            else:
                raise AssertionError(
                    f"import did not start its own resilver:"
                    f" before={scan_before!r} after={scan_after!r}"
                )
            print("scan after import: ", scan_after)
            # A comes back ONLINE: opening the now-present device clears the
            # removed flag, and the kernel DTL resilver above repaired it.
            hotplug.wait_until_succeeds(
                "zpool status tank | grep -E 'scsi-0QEMU_QEMU_HARDDISK_ZA[[:space:]]+ONLINE'",
                timeout=timedelta(seconds=120),
            )
            status = hotplug.succeed("zpool status tank")
            print(status)
            assert "state: ONLINE" in status, status
            # Reading the stale leg's old labels during import records checksum
            # counters on it. That is bookkeeping, not unrepair: clearing it
            # (no resilver) is enough to make the pool fully healthy.
            print(hotplug.succeed("zpool status -x"))
            hotplug.succeed("zpool clear tank", timeout=timedelta(seconds=60))
            hotplug.wait_until_succeeds(
                "zpool status -x | grep -qx 'all pools are healthy'",
                timeout=timedelta(seconds=120),
            )
            assert hotplug.succeed("cat /tank/data/foo").strip() == "foo"
            assert hotplug.succeed("cat /tank/data/bar").strip() == "bar"
            hotplug.succeed("sha256sum -c /tmp/foo.sha")
            hotplug.succeed("sha256sum -c /tmp/bar.sha")
            hotplug.succeed("sha256sum -c /tmp/pre.sha")

        with subtest("without recovery, losing the last current leg is unavailability"):
            # A fresh broken window. baz lands only on B and is never repaired:
            # no zed event and no admin/import action happens.
            break_mirror_and_write("/tank/data/baz", "baz")
            status = hotplug.succeed("zpool status tank")
            # The returned leg stays REMOVED: nothing repairs it on its own.
            assert "REMOVED" in status or "FAULTED" in status, status
            assert "resilver in progress" not in status, status

            # Lose B too: baz now has no readable copy. This is data
            # unavailability (ENXIO), not silent corruption.
            unplug("diskB")
            hotplug.wait_until_fails(
                f"test -e {b}", timeout=timedelta(seconds=120)
            )
            hotplug.succeed(
                "sync; echo 3 > /proc/sys/vm/drop_caches",
                timeout=timedelta(seconds=120),
            )
            err = hotplug.fail(
                "timeout 60 cat /tank/data/baz 2>&1",
                timeout=timedelta(seconds=90),
            )
            print("read baz with only the stale leg left:", err)
            assert (
                "Input/output error" in err
                or "I/O error" in err
                or "No such device or address" in err
            ), err
            print(hotplug.succeed("zpool status tank"))
      '';
    };
in
{
  inherit autoOnline autoOnlineRecovery;
}
