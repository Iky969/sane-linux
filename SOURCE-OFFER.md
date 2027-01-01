# Written source offer

S.A.N.E Linux distributes binaries derived from the Linux kernel, BusyBox,
the GNU C Library (glibc), GNU and other third-party projects under their
respective licenses, including GNU GPL-2.0-only, GPL-2.0-or-later,
GPL-3.0-or-later and LGPL-2.1.

In compliance with GPL-2.0 section 3(b), GPL-3.0 section 6, and LGPL-2.1
section 6(c), the copyright holder of this distribution makes a written
offer to provide the complete corresponding source code, and the object
files/relink materials needed to exercise the LGPL-2.1 relinking rights, to
any third party. The offer remains valid for **at least three years after
the last distribution of the covered binaries**, not merely for three years
from the date of this notice. If distribution continues after 2026-11-30,
the offer continues for three years after that final distribution.

## GNU C Library (glibc) — static linking / LGPL-2.1

S.A.N.E Linux does **not** distribute a standalone glibc library or dynamic
loader (there is no `libc.so.6`, `libc-*.so`, or `ld-linux-*.so.*` in the
images). Instead, glibc code is statically linked into the following
distributed ELF binaries. glibc is licensed under LGPL-2.1 (with the
additional notices in `licenses/glibc-LICENSES.txt`); the LGPL-2.1 text is
`licenses/LGPL-2.1.txt` and the glibc copyright/license file is
`licenses/glibc-2.43-COPYRIGHT.txt`.

| Binary containing embedded static glibc | SHA-256 | Recorded toolchain / glibc source |
|---|---|---|
| `packages/busybox/x/bin/busybox` | `8d4e5a13ce30fb66fa7156a25f738e690b1dfc4823774dfab5a0f1fd7fed48f7` (explicit opt-in prebuilt 1.37.0; default source build 1.36.1 has host-rebuild digest in `.META/glibc-provenance`) | opt-in prebuilt: GCC `Ubuntu 15.2.0-16ubuntu1`; glibc 2.43, Ubuntu `2.43-2ubuntu2.9`. Default source build: exact build-host version, source package/version, source URL and compiler in `packages/busybox/.META/glibc-provenance` |
| `packages/ninit/x/sbin/init` | `dcf7b220fec34d5020dd2a7e778014079d65507a275c5ba722db42270e5e5838` (prebuilt; host-rebuild digest in `.META/glibc-provenance`) | prebuilt: GCC `Ubuntu 15.2.0-16ubuntu1`; glibc 2.43, Ubuntu `2.43-2ubuntu2.9`. Host-rebuild: exact version, source package/version, source URL and compiler in `packages/ninit/.META/glibc-provenance` |
| `packages/disk-tools/x/usr/sbin/mkfs.fat` | `3bded05c428857023571416308f0ecf0fce2f9d44f0e5b7ec3b371c1350f45a4` | GCC `Ubuntu 15.2.0-16ubuntu1`; glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/disk-tools/x/usr/sbin/mke2fs` | `7256c63115d8de8215924b81e6c7da445337954d5666d6c88c41288abdb6f6ed` | GCC `Ubuntu 15.2.0-16ubuntu1`; glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/disk-tools/x/usr/sbin/sgdisk` | `b7975ae54a2e0df97f9ca9e9310bf35618bb77e5535d968afe9072c76201ecb1` | GCC `Ubuntu 15.2.0-16ubuntu1`; glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/limine-static/x/usr/bin/limine` | `78ad54118be605774bec9c7f7332e5f903f78d840ffe5faa1869d30a531e02ce` | GCC `Ubuntu 15.2.0-16ubuntu1`; glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/spm/x/usr/libexec/spm-fsync` | built from this repository by `packages/spm/build.sh`; no fixed digest | build-host GCC; build-host static glibc (written offer covers exact matching source); recorded baseline glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/spm/x/usr/libexec/spm-resolve` | built from this repository by `packages/spm/build.sh`; no fixed digest | build-host GCC; build-host static glibc (written offer covers exact matching source); recorded baseline glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |

### Version identification

The distributed static executables are stripped and do not expose a full
glibc patchlevel string. The version above is identified from the embedded
compiler strings, the Ubuntu Resolute (26.04) build provenance, and glibc
marker strings (`GLIBC_PRIVATE`, `GLIBC_TUNABLES`; `mke2fs` also contains the
string `2.43`). To avoid ambiguity, this offer explicitly covers the complete
matching source package for glibc 2.43 (`2.43-2ubuntu2.9`), and S.A.N.E will
provide the exact matching source and relink kit for any shipped binary on
request.

The SHA-256 shown for `packages/ninit/x/sbin/init` is the published prebuilt
payload. Because `packages/ninit/build.sh` rebuilds `ninit.c` with the build
host toolchain when `ninit.c` is present, a host-rebuilt `ninit` has a
different digest and links the build host's glibc. Each ninit and BusyBox
package build generates `packages/<pkg>/.META/glibc-provenance` from the
actual build; these sidecars are never committed to git. They record `variant`
(`prebuilt` or `host-rebuild`), the payload `sha256`, `glibc_version`,
`glibc_distro`, `glibc_source_package`, `glibc_source_version`, `glibc_source`,
and `compiler`. The ninit recipe also ships its sidecar as
`/usr/share/doc/sane-linux/ninit-glibc-provenance.txt` in the ninit package.
The checker enforces this metadata when an ELF payload is scanned, and this
written offer covers the exact matching build-host glibc source and relink kit
recorded in that sidecar as well.

<a id="build-host-glibc-source"></a>
### Complete corresponding glibc source

The complete corresponding source for Ubuntu glibc `2.43-2ubuntu2.9`
(upstream glibc 2.43 tarball plus the Ubuntu/Debian patch set) is available
from the Ubuntu archive:

- Source package page: <https://launchpad.net/ubuntu/+source/glibc/2.43-2ubuntu2.9>
- `glibc_2.43.orig.tar.xz`:
  <https://launchpad.net/ubuntu/+archive/primary/+sourcefiles/glibc/2.43-2ubuntu2.9/glibc_2.43.orig.tar.xz>
  — SHA-256 `d9c86c6b5dbddb43a3e08270c5844fc5177d19442cf5b8df4be7c07cd5fa3831`
- `glibc_2.43-2ubuntu2.9.debian.tar.xz`:
  <https://launchpad.net/ubuntu/+archive/primary/+sourcefiles/glibc/2.43-2ubuntu2.9/glibc_2.43-2ubuntu2.9.debian.tar.xz>
  — SHA-256 `527606cbb3554357616563798dd2c5ee90c63a88c443b2a8e159bd88befe0963`
- `glibc_2.43-2ubuntu2.9.dsc`:
  <https://launchpad.net/ubuntu/+archive/primary/+sourcefiles/glibc/2.43-2ubuntu2.9/glibc_2.43-2ubuntu2.9.dsc>
  — SHA-256 `8aba6e16af8ccfdf52bbbbe6304f1a31020e9d3587933a4935ffe88c884723f5`
- Upstream glibc: <https://ftp.gnu.org/gnu/glibc/glibc-2.43.tar.xz>

The `.orig.tar.xz` plus `.debian.tar.xz` (or the `.dsc` and its referenced
files) constitute the complete source, including all distro patches. S.A.N.E
does not add a separate glibc patch. If a particular distributed build used a
different build-host glibc (for example the Ubuntu `ubuntu-latest` runner used
to build BusyBox 1.36.1 from source, a host glibc used to rebuild `ninit` or
`limine`, or the host static glibc linked into `spm-fsync`/`spm-resolve`), the exact source
package for that build-host glibc version is also available under this same
written offer; include the image/release tag, workflow run, and binary path in
the request.
The `build-image` and `license-check` GitHub Actions workflows record the build
host's OS, GCC and glibc versions in their job logs (step `Record build
toolchain versions`).

<a id="relink-kit-offer"></a>
### Object files and relink kit offer (LGPL-2.1 §6)

For **each** binary listed in the table above, and for any other distributed
binary to which S.A.N.E statically linked glibc, S.A.N.E makes a written
offer, valid for at least three years after the last distribution of that
binary, to provide on request:

1. the complete corresponding source code of the exact glibc version used
   (upstream source plus all distro or local patches), and
2. an object-file/relink kit containing the non-library object files
   (`*.o`) and/or the non-library source needed to relink the program, together
   with the exact build/link script or Makefile and linker flags (`-static`,
   build flags, and any link inputs), so the recipient can modify glibc and
   relink it with the modified library to produce a modified executable
   containing the modified Library.

This written offer is made under LGPL-2.1 §6(c) and covers the §6(a) materials
(glibc source and the object-code/source of the work needed to relink).
Prebuilt distro binaries do not have their original build objects committed to
the git repository; on request S.A.N.E will prepare the object files/relink kit
from the matching corresponding source and publish or deliver them to the
requester. There is no charge beyond the cost of performing the distribution
(electronic delivery by email/download is free; physical media, if requested,
is supplied for no more than the cost of the media and shipping).

Request the kit by writing to **ryuzarza@gmail.com** with subject
`S.A.N.E glibc relink kit`, naming the binary path and SHA-256 from the table
above (and the release/image tag if applicable).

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
configs, including `virt.x86_64.config`. The kernel license texts are
bundled as `licenses/linux-COPYING.txt` and
`licenses/linux-syscall-note.txt`.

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

The SPM busybox package payload (`packages/busybox/x/bin/busybox`) is built the
same way by default (`packages/busybox/build.sh`, source build with
`config-1.36.1`). Its exact embedded glibc version, source URL and compiler are
recorded per build in `packages/busybox/.META/glibc-provenance` (generated at
build time, never committed). A cached BusyBox binary is reused only when a
strictly valid sidecar matches its exact payload digest; otherwise it is rebuilt
from source before recording the build host's glibc. The prebuilt Ubuntu payload
is an explicit `BUSYBOX_MODE=prebuilt` opt-in identified by the
`prebuilt_sha256` pinned in `licenses/allowlist.json`.

If this source-built BusyBox is linked statically with the build host's
glibc, its embedded glibc is covered by the glibc section above.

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
last distribution of those binaries. Both binaries also contain statically
linked glibc; see the glibc section above.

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

No **standalone** GCC or glibc binary/library from the clawrza toolchain
recipes is distributed in S.A.N.E release images; those paths ship recipes
only. glibc code is nevertheless statically linked into the binaries listed
under "GNU C Library (glibc)" above, and that embedded glibc (source and
relink kit) is covered by this written offer. S.A.N.E also does not ship a
signed bootloader or any key that prevents a recipient from installing a
modified version of a GPL-3.0 component. If that changes, the required
Installation Information will be published alongside the image.

## Optional GNU/GPL packages and other bundled source

The optional packages listed in `THIRD_PARTY_LICENSES.md` (including bash
5.3, coreutils 9.12, nano 9.3 with ncurses 6.6, kbd 2.9.0, procps-ng 4.0.8,
less 710, vim 9.2.1559, gettext 1.0 with libtextstyle/libintl/tree-sitter,
screen 5.0.3, util-linux 2.42.4, man-pages 6.20, logrotate 3.22.0 with popt
1.19, plus musl 1.2.5, LibreSSL 3.9.2, curl 8.11.0, wpa_supplicant 2.10,
dash 0.5.13.6, OpenDoas 6.8.2 and Limine 12.9.6) are built from their
published upstream source tarballs. For every GPL/LGPL-covered binary shipped
from these packages, S.A.N.E makes the same written offer, valid for at least
three years after the last distribution of that binary, to provide the
complete corresponding source, build scripts, and any patches needed to
produce it. Some of these source tarballs are already published as release
assets; the remainder are available on request from the contact address
below. License texts and source URLs for each component are in
`THIRD_PARTY_LICENSES.md` and `licenses/`.

The `ca-certificates` package payload matches the 120-certificate Mozilla
bundle in Ubuntu `ca-certificates 20260816ubuntu0.26.04.2` (SHA-256
`a9bdea6ecf3eea678a2a25ec45b6167abd5fe18c2caef26380186bceff2a5fdd`). Its
complete corresponding source package is available from the Ubuntu archive
and under this written offer; the packaging and Mozilla/certificate notices
are bundled in `licenses/ca-certificates-copyright.txt`,
`licenses/MPL-2.0.txt`, and `licenses/GPL-2.0.txt`.

## Distribution in package archives

Every SPM package archive built by `scripts/build-package.sh` bundles
`LICENSE`, `NOTICE`, `THIRD_PARTY_LICENSES.md`, this `SOURCE-OFFER.md`, and the
complete `licenses/` directory under `.META/legal/`. This applies to standalone
packages as well as base packages, so a recipient of an individual `.spm.tar.xz`
package receives the license texts and this written offer without needing the
full image. Each package archive also carries its build-time
`.META/glibc-provenance` for payloads registered with the checker. The ninit
package payload additionally installs those documents and its
`ninit-glibc-provenance.txt` sidecar under `/usr/share/doc/sane-linux/`.

## Contact

Requests for source, object files/relink kits, questions about this offer, or
requests for a physical copy may be sent to the monitored maintainer mailbox:

**ryuzarza@gmail.com**

For glibc relink kits, use subject `S.A.N.E glibc relink kit` and include the
binary path and SHA-256 from the table above. The git authorship identity
`168882072+Iky969@users.noreply.github.com` is listed only for commit
attribution; it is not a contact address for source or relink requests.

This offer remains valid for at least three years after the last distribution
of the covered binaries.
