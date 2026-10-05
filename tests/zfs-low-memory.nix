{
  pkgs,
  lib ? pkgs.lib,
  ...
}:

let
  # Shared configuration for all three 512 MiB nodes.
  common =
    { pkgs, ... }:
    {
      virtualisation.memorySize = 512;
      virtualisation.emptyDiskImages = [ 1024 ];

      boot.supportedFilesystems = [ "zfs" ];
      networking.hostId = "deadbeef";
      boot.zfs.forceImportRoot = false;
      boot.zfs.requestEncryptionCredentials = false;
      environment.systemPackages = [ pkgs.zfs ];
    };
in
{
  name = "zfs-low-memory";

  nodes = {
    # Explicit 64 MiB ARC cap (the documented floor). Proves ZFS works on 512 MiB.
    capped =
      { ... }:
      {
        imports = [ common ];
        boot.extraModprobeConfig = "options zfs zfs_arc_max=67108864 zfs_prefetch_disable=1";
      };

    # Untuned: the Linux default ARC max is 5/8 of physical memory, far too
    # large for a 512 MiB machine.
    default =
      { ... }:
      {
        imports = [ common ];
      };

    # 32 MiB is below the 64 MiB floor, so the kernel silently ignores it.
    too_small =
      { ... }:
      {
        imports = [ common ];
        boot.extraModprobeConfig = "options zfs zfs_arc_max=33554432";
      };
  };

  testScript = ''
    import datetime as dt


    def arc_stat(machine, key):
        out = machine.succeed(
            "grep -E '^%s[[:space:]]' /proc/spl/kstat/zfs/arcstats" % key
        )
        return int(out.split()[2])


    def arc_c_max(machine):
        return arc_stat(machine, "c_max")


    def arc_size(machine):
        return arc_stat(machine, "size")


    def default_arc_max(machine):
        # Mirrors module/os/linux/zfs/arc_os.c:arc_default_max().
        allmem = arc_stat(machine, "memory_all_bytes")
        if allmem >= 1 << 30:
            floor = allmem - (1 << 30)
        else:
            floor = max(allmem // 32, 32 * 1024 * 1024)
        return max(allmem * 5 // 8, floor)


    # `default` is a Python keyword, so the node symbol cannot be referenced
    # directly; fetch it from the injected globals instead.
    capped = globals()["capped"]
    default_node = globals()["default"]
    too_small = globals()["too_small"]

    start_all()

    for machine in (capped, default_node, too_small):
        machine.wait_for_unit("multi-user.target")
        machine.wait_until_succeeds("cat /sys/module/zfs/parameters/zfs_arc_max")
        print(machine.name + " free -m:")
        print(machine.succeed("free -m"))

    with subtest("64 MiB ARC cap is honoured and ZFS works on 512 MiB"):
        assert (
            int(capped.succeed("cat /sys/module/zfs/parameters/zfs_arc_max").strip())
            == 67108864
        ), "zfs_arc_max module parameter was not applied"
        assert arc_c_max(capped) == 67108864, (
            "effective c_max is %d, expected 67108864" % arc_c_max(capped)
        )

        capped.wait_until_succeeds("test -b /dev/vdb")
        capped.succeed("zpool create -f tank /dev/vdb")
        capped.succeed("zfs create tank/data")
        capped.succeed(
            "dd if=/dev/urandom of=/tank/data/blob bs=1M count=16 status=none"
        )
        capped.succeed("sha256sum /tank/data/blob > /root/blob.sha256")
        capped.succeed("sync")

        capped.succeed("zpool scrub tank")
        capped.wait_until_succeeds(
            "zpool status tank | grep -E 'scan:.*scrub.*repaired'",
            timeout=dt.timedelta(minutes=5),
        )

        status = capped.succeed("zpool status -x")
        print(status)
        assert "healthy" in status, status

        # Export/import forces the checksum to be read back from the vdev.
        capped.succeed("zpool export tank")
        capped.succeed("zpool import tank")
        capped.succeed("sha256sum -c /root/blob.sha256")

        print(capped.succeed("zpool status"))
        print(
            capped.succeed(
                "grep -E '^(c_max|c_min|size|memory_all_bytes|memory_free_bytes)[[:space:]]'"
                " /proc/spl/kstat/zfs/arcstats"
            )
        )
        assert arc_size(capped) <= 67108864, (
            "ARC size %d exceeded the 64 MiB cap" % arc_size(capped)
        )

    with subtest("default ARC cap is too large for 512 MiB"):
        allmem = arc_stat(default_node, "memory_all_bytes")
        c_max = arc_c_max(default_node)
        print("default c_max = %d (memory_all_bytes = %d)" % (c_max, allmem))
        # The Linux default is 5/8 of physical RAM. On a 512 MiB guest only
        # ~460 MiB is usable, so the cap is ~287 MiB, not ~320 MiB.
        assert c_max == default_arc_max(default_node), (
            "default c_max %d != computed default %d"
            % (c_max, default_arc_max(default_node))
        )
        assert c_max > 256 * 1024 * 1024, "default c_max %d is not dangerously large" % c_max
        assert c_max > allmem // 2, (
            "default c_max %d is not more than half of all memory %d" % (c_max, allmem)
        )

    with subtest("32 MiB ARC cap is below the floor and silently ignored"):
        too_small.succeed("dmesg | grep -i 'ignoring tunable zfs_arc_max'")
        print(too_small.succeed("dmesg | grep -i 'ignoring tunable zfs_arc_max'"))

        param = int(
            too_small.succeed(
                "cat /sys/module/zfs/parameters/zfs_arc_max"
            ).strip()
        )
        c_max = arc_c_max(too_small)
        print("too_small module parameter = %d, effective c_max = %d" % (param, c_max))
        assert param == 33554432, "module parameter was not set to 33554432"
        assert c_max > 256 * 1024 * 1024, "32 MiB cap was not ignored (c_max=%d)" % c_max
        assert c_max == arc_c_max(default_node), (
            "ignored 32 MiB cap did not fall back to the default"
        )
  '';
}
