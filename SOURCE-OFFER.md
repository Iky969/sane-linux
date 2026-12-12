# Written source offer

S.A.N.E Linux distributes binaries derived from the Linux kernel and BusyBox
under the GNU General Public License, version 2 only (GPL-2.0-only).

In compliance with GPL-2.0 section 3(b), the copyright holder of this
distribution makes a written offer to provide the complete corresponding
source code to any third party. The offer remains valid for **at least three
years after the last distribution of the covered binaries**, not merely for
three years from the date of this notice. If distribution continues after
2026-11-30, the offer continues for three years after that final distribution.

## Linux kernel 6.6.134 + Alpine patchset

The kernel binary shipped as `bzImage` / `vmlinuz-virt` in S.A.N.E Linux images
corresponds to Linux `6.6.134` with the Alpine `linux-virt` build inputs for
`pkgver=6.6.134`, `pkgrel=0` (aports commit `6fb194e3`, branch `3.20-stable`).

Complete corresponding source is available as a permanent GitHub Release
asset:

- Release page: <https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source>
- Direct asset: <https://github.com/Iky969/sane-linux/releases/download/v1.2.1-source/linux-6.6.134-sane-source.tar.gz>
- SHA-256: `e9b7581621073752f0c5403f85b8cff13ba133fd9ac56965d5013d52a259ec59`

The bundle contains the upstream kernel source, the official stable patch,
the Alpine `APKBUILD`, Alpine's five patches, and all `lts.*` / `virt.*`
configs, including `virt.x86_64.config`.

## BusyBox

Two BusyBox binaries are distributed by this project, and both are covered.

### Ubuntu package binary (1.37.0)

The BusyBox binary distributed in the `v1.2.1-prebuilt` package-payload asset
(path `packages/busybox/x/bin/busybox` inside that archive) identifies itself as
`BusyBox v1.37.0 (Ubuntu 1:1.37.0-7ubuntu1)`. Its complete corresponding
source, including the Ubuntu packaging patches, is published as:

- Asset: <https://github.com/Iky969/sane-linux/releases/download/v1.2.1-source/busybox-ubuntu-1.37.0-7ubuntu1-source.tar.gz?download=1>
- Asset SHA-256: `adbf424f592ceedc8d5bc544769ee8e2cb9c306777fc532d9fce25e72db9244c`
- Binary SHA-256: `8d4e5a13ce30fb66fa7156a25f738e690b1dfc4823774dfab5a0f1fd7fed48f7`

### Source-built rootfs binary (1.36.1)

The release image build uses `BUSYBOX_MODE=source` and `BB_VERSION=1.36.1`;
the `BUSYBOX_PREBUILT` fallback is not used for distributed release images.
Complete corresponding source is available at:

- Direct asset: <https://github.com/Iky969/sane-linux/releases/download/v1.2.1-source/busybox-1.36.1.tar.bz2>
- SHA-256: `b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314`
- SHA-512: `8c0c754c9ae04b5e6b23596283a7d3a4ef96225fe179f92d6f6a99c69c0caa95b1aa56c267f52d7c807f6cc69e1f0b7dd29a8ac624098f601738f8c0c57980d4`

The version-pinned build script that configures, compiles, and installs this
BusyBox is included alongside the tarball:

- <https://github.com/Iky969/sane-linux/releases/download/v1.2.1-source/build-rootfs-1.36.1.sh?download=1>

## GPL-2.0 disk tools: gptfdisk and e2fsprogs

The `disk-tools` package and S.A.N.E Linux images also distribute `sgdisk`
from GPT fdisk and `mke2fs` from e2fsprogs under GPL-2.0-only. The shipped
payloads report:

- `sgdisk`: GPT fdisk (sgdisk) 1.0.10
- `mke2fs`: mke2fs 1.47.1 (20-May-2024), EXT2FS Library version 1.47.1
- Binary SHA-256: `sgdisk` `b7975ae54a2e0df97f9ca9e9310bf35618bb77e5535d968afe9072c76201ecb1`,
  `mke2fs` `7256c63115d8de8215924b81e6c7da445337954d5666d6c88c41288abdb6f6ed`

Both binaries record the `GCC: (Ubuntu 15.2.0-16ubuntu1) 15.2.0` toolchain
string, the same one recorded for `mkfs.fat`. The maintainer makes the same
written offer as above for these binaries: complete corresponding source,
including any patches applied by the build that produced them, is available
on request from the contact address below, for at least three years after the
last distribution of those binaries.

Upstream projects:

- GPT fdisk: <https://sourceforge.net/projects/gptfdisk/>
- e2fsprogs: <https://e2fsprogs.sourceforge.net/> (1.47.1)

## GPL-3.0 components and Installation Information

The `mkfs.fat` binary distributed in the `v1.2.1-prebuilt` package-payload
asset (path `packages/disk-tools/x/usr/sbin/mkfs.fat` inside that archive) is
dosfstools 4.2, built by `GCC: (Ubuntu 15.2.0-16ubuntu1) 15.2.0` (Ubuntu
Resolute 26.04). Its complete corresponding source is published as:

- Asset: <https://github.com/Iky969/sane-linux/releases/download/v1.2.1-source/dosfstools-ubuntu-4.2-1.2build1-source.tar.gz?download=1>
- Asset SHA-256: `482fc49a6655b268c2b2cd56976e9422d86a2d50fb60bee6130297f08c560bc7`
- Binary SHA-256: `3bded05c428857023571416308f0ecf0fce2f9d44f0e5b7ec3b371c1350f45a4`

No GCC or glibc binary from the clawrza toolchain recipes is distributed in
S.A.N.E release images; those paths ship recipes only. S.A.N.E also does not
ship a signed bootloader or any key that prevents a recipient from installing a
modified version of a GPL-3.0 component. If that changes, the required
Installation Information will be published alongside the image.

## Contact

Requests for the source, questions about this offer, or requests for a physical
copy may be sent to the monitored maintainer mailbox:

**ryuzarza@gmail.com**

The git authorship identity `168882072+Iky969@users.noreply.github.com` is
listed only for commit attribution; it is not a contact address for source
requests.

This offer remains valid for at least three years after the last distribution
of the covered binaries.
