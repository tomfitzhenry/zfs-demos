# zfs-demos

A small collection of NixOS VM tests that demonstrate how ZFS behaves under
failure, by contrast with btrfs. They were written while learning ZFS ahead of
migrating a btrfs `raid1` mirror to a ZFS `raidz1` pool, and are kept as a
runnable, executable reference for the questions that migration raises:
what happens when a disk drops out, what the kernel can repair on its own, how
much memory the ARC really needs, and what an encrypted `zfs send` stream does
and does not expose.

Everything is packaged as a flake. Each scenario is a
[`runNixOSTest`](https://nixos.org/manual/nixpkgs/stable/#tester-runNixOSTest)
exposed as `checks.<system>.<name>` for `x86_64-linux` and `aarch64-linux`.

## Tests

### Encrypted raw send

| Check | What it shows |
| --- | --- |
| `zfs-raw-send` | An encrypted dataset is sent as a *raw* stream through an untrusted relay. The relay never receives the key and cannot read the data; full and incremental raw receive work; an incremental send without its base snapshot is rejected; loading the key on the destination reproduces identical contents. |

### Low memory

| Check | What it shows |
| --- | --- |
| `zfs-low-memory` | ZFS is usable on a 512 MiB guest when the documented 64 MiB ARC floor (`zfs_arc_max=67108864`) is set; the untuned Linux default (5/8 of physical RAM) is far too large for that guest; and a value below the 64 MiB floor is silently ignored by the kernel. Runs three 512 MiB nodes side by side. |

### Hands-free vdev auto-online

| Check | What it shows |
| --- | --- |
| `zfs-auto-online` | Positive test: a mirror leg is physically unplugged and replugged through the QEMU monitor. ZED (built *with* libudev) notices the SCSI add event, onlines the leg and resilvers it from the DTL — hands-free. A decisive read with the other leg pulled proves the repair actually happened. |
| `zfs-auto-online-without-libudev` | Characterisation of ZED built *without* libudev: it never sees the SCSI add event, the returned leg is never onlined, the mirror stays `DEGRADED`, and once the surviving leg is also unplugged the write is unreadable. This is the failing side of the positive test. |
| `zfs-auto-online-without-libudev-recovery` | The same libudev-less ZED, but showing that recovery is not ZED-only: an admin `zpool online`, and a plain `zpool export` + `zpool import` (what a reboot does), still start a DTL resilver from the kernel. Losing the last current leg before any repair is the only true-loss condition. |

### Disk unplug: ZFS vs btrfs

| Check | What it shows |
| --- | --- |
| `disk-unplug-zfs-btrfs` | A disk is removed from a live pool and read back. `raidz1` survives losing one disk; a btrfs `raid1` mirror also survives; a single-device btrfs filesystem does not. |

### btrfs raid1 stale divergence

| Check | What it shows |
| --- | --- |
| `btrfs-raid1-stale-divergence` | A stale mirror leg, returned and mounted alone, serves *old* data; once both legs are present and the filesystem is mounted, `btrfs scrub` reconciles the divergence. Demonstrates that a mirror being present is not the same as it being current. |

## Running the tests

Evaluate everything without building the (slow) VMs:

```console
$ nix flake check --no-build --show-trace
```

Build a single test; the VM boot log and `testScript` output are streamed with
`-L`:

```console
$ nix build -L .#checks.x86_64-linux.zfs-auto-online
```

Drop into the interactive test driver to poke at a VM by hand:

```console
$ nix run .#zfs-auto-online
```

## The carried libudev fix

ZED's vdev auto-online / auto-replace handling is event driven and depends on
libudev. During configure, OpenZFS probes for it
([`config/user-libudev.m4`](https://github.com/openzfs/zfs/blob/master/config/user-libudev.m4));
if it is missing, ZED compiles a no-op disk-event stub
([`cmd/zed/zed_disk_event.c`](https://github.com/openzfs/zfs/blob/master/cmd/zed/zed_disk_event.c))
and never receives udev add/remove events. `lib/zfs.nix` carries a local
stand-in for the upstream fix that links ZED against libudev: it provides both a
`withLibudev` package (recovery works) and a `withoutLibudev` package (the
negative characterisation above). See the
[`zpoolprops` manual](https://openzfs.github.io/openzfs-docs/man/master/7/zpoolprops.7.html)
for the pool properties involved.

## KVM in CI

GitHub-hosted runners generally do not expose `/dev/kvm`, so QEMU cannot use
hardware acceleration. The flake's `mkTest` sets `requiredFeatures.kvm = false`,
which lets the tests run under QEMU's TCG software emulation instead of being
skipped by the required-feature gate. TCG is slower but correct. On a
KVM-capable runner, remove that opt-out and the VMs use KVM automatically.

## Sources

These tests were ported from the `zfs-demo` branch of
[`tomfitzhenry/nixpkgs`](https://github.com/tomfitzhenry/nixpkgs/tree/zfs-demo):

- [`a87eb0763934`](https://github.com/tomfitzhenry/nixpkgs/commit/a87eb0763934) — `nixos/tests/zfs: add raw encrypted send test`
- [`bc22ddd0ccb4`](https://github.com/tomfitzhenry/nixpkgs/commit/bc22ddd0ccb4) — `nixos/tests/zfs: add low-memory (512 MiB) test`
- [`0cf5f796b3ae`](https://github.com/tomfitzhenry/nixpkgs/commit/0cf5f796b3ae) — `nixos/tests/zfs: cover hands-free vdev auto-online`
- [`c7de3a117c26`](https://github.com/tomfitzhenry/nixpkgs/commit/c7de3a117c26) — `nixos/tests/zfs: characterise zed without libudev`
- [`65b2d8f3e6a6`](https://github.com/tomfitzhenry/nixpkgs/commit/65b2d8f3e6a6) — `nixos/tests/zfs: show DTL resilver does not need zed`
- [`81a4462862d0`](https://github.com/tomfitzhenry/nixpkgs/commit/81a4462862d0) — `nixos/tests: add disk-unplug and btrfs stale-divergence tests`
- [`059ac5949226`](https://github.com/tomfitzhenry/nixpkgs/commit/059ac5949226) — `zfs: link zed against libudev`

Upstream references:

- [`zfs-send(8)`](https://openzfs.github.io/openzfs-docs/man/master/8/zfs-send.8.html)
- [`zfs-receive(8)`](https://openzfs.github.io/openzfs-docs/man/master/8/zfs-receive.8.html)
- [`zfs(4)`](https://openzfs.github.io/openzfs-docs/man/master/4/zfs.4.html) — including ARC tuning
- [btrfs status](https://btrfs.readthedocs.io/en/latest/Status.html)
