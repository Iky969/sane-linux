# Third-Party Components and License Notices

S.A.N.E Linux ships binaries produced by upstream projects. The project's own
source is MIT-licensed ([LICENSE](LICENSE)); the components below keep their
upstream licenses. This notice accompanies distributed rootfs, initramfs, raw
disk images, and SPM package archives (each archive bundles the license
documents and offer under `.META/legal/`). Full upstream license texts are
bundled under [`licenses/`](licenses/), the written source and relink offer is
in [`SOURCE-OFFER.md`](SOURCE-OFFER.md), and [`NOTICE`](NOTICE) is the short
notice that must remain with every image, rootfs, and package archive.

## GNU C Library (glibc) — statically linked (LGPL-2.1)

S.A.N.E Linux does **not** ship a standalone glibc shared library or dynamic
loader: there is no `libc.so.6`, `libc-*.so`, or `ld-linux-*.so.*` in the
distributed packages or images. Instead, **glibc code is statically linked
inside the following distributed ELF binaries**. Those binaries are therefore
subject to the GNU Lesser General Public License, version 2.1 (LGPL-2.1), and
its relinking requirement (LGPL-2.1 §6), in addition to the program's own
license.

| Binary containing embedded static glibc | SHA-256 | Recorded toolchain | Recorded glibc source |
|---|---|---|---|
| `packages/busybox/x/bin/busybox` | `8d4e5a13ce30fb66fa7156a25f738e690b1dfc4823774dfab5a0f1fd7fed48f7` (explicit opt-in prebuilt 1.37.0; default source build 1.36.1 has host-rebuild digest in `.META/glibc-provenance`) | default source build: build-host GCC, recorded in sidecar; opt-in prebuilt: GCC `Ubuntu 15.2.0-16ubuntu1` | opt-in prebuilt: glibc 2.43, Ubuntu `2.43-2ubuntu2.9`; default source build: exact build-host version/source in `packages/busybox/.META/glibc-provenance` |
| `packages/ninit/x/sbin/init` | `dcf7b220fec34d5020dd2a7e778014079d65507a275c5ba722db42270e5e5838` (prebuilt; host-rebuild differs, see `.META/glibc-provenance`) | prebuilt: GCC `Ubuntu 15.2.0-16ubuntu1`; host-rebuild: recorded in sidecar | prebuilt: glibc 2.43, Ubuntu `2.43-2ubuntu2.9`; host-rebuild: exact version/source in `packages/ninit/.META/glibc-provenance` |
| `packages/disk-tools/x/usr/sbin/mkfs.fat` | `3bded05c428857023571416308f0ecf0fce2f9d44f0e5b7ec3b371c1350f45a4` | GCC `Ubuntu 15.2.0-16ubuntu1` | glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/disk-tools/x/usr/sbin/mke2fs` | `7256c63115d8de8215924b81e6c7da445337954d5666d6c88c41288abdb6f6ed` | GCC `Ubuntu 15.2.0-16ubuntu1` | glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/disk-tools/x/usr/sbin/sgdisk` | `b7975ae54a2e0df97f9ca9e9310bf35618bb77e5535d968afe9072c76201ecb1` | GCC `Ubuntu 15.2.0-16ubuntu1` | glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/limine-static/x/usr/bin/limine` | `78ad54118be605774bec9c7f7332e5f903f78d840ffe5faa1869d30a531e02ce` | GCC `Ubuntu 15.2.0-16ubuntu1` | glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/spm/x/usr/libexec/spm-fsync` | built from this repository by `packages/spm/build.sh`; no fixed digest | build-host GCC | build-host static glibc (written offer covers exact source); recorded baseline glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |
| `packages/spm/x/usr/libexec/spm-resolve` | built from this repository by `packages/spm/build.sh`; no fixed digest | build-host GCC | build-host static glibc (written offer covers exact source); recorded baseline glibc 2.43, Ubuntu `2.43-2ubuntu2.9` |

The prebuilt binaries are stripped and do not expose a full glibc patchlevel
string. The recorded version above is identified from the embedded compiler
strings, the Ubuntu Resolute (26.04) build provenance, and glibc marker
strings (`GLIBC_PRIVATE`, `GLIBC_TUNABLES`; `mke2fs` also contains `2.43`).
Source-built variants (the `BUSYBOX_MODE=source` BusyBox 1.36.1 build, a
host rebuild of `ninit` or `limine`, or `spm-fsync`/`spm-resolve` built by
`packages/spm/build.sh`) link the build host's glibc instead; the written offer
covers the exact matching build-host glibc source as well. See
[`SOURCE-OFFER.md`](SOURCE-OFFER.md) for version identification details.

### ninit and BusyBox prebuilt and host-rebuild provenance

`packages/ninit/.META/glibc-provenance` and
`packages/busybox/.META/glibc-provenance` are generated at build time by the
package recipes and are not committed to git. Each distinguishes the prebuilt
and host-rebuild variants and records the exact metadata shipped alongside the
compiled artifact:

- `variant=prebuilt` requires the published prebuilt payload SHA-256 and the
  Ubuntu glibc `2.43-2ubuntu2.9` source package. For BusyBox this is the
  explicit `BUSYBOX_MODE=prebuilt` opt-in (Ubuntu 1.37.0); the default BusyBox
  package build is the source-built 1.36.1 variant.
- `variant=host-rebuild` is written by `packages/ninit/build.sh` when it
  compiles `ninit.c`, and by `packages/busybox/build.sh` when it builds or
  accepts a source-built BusyBox with the build host toolchain. It records the
  actual payload SHA-256, `glibc_version`, `glibc_distro`,
  `glibc_source_package`, `glibc_source_version`, `glibc_source` URL (or the
  written-offer anchor), and compiler string. A cached BusyBox binary is reused
  only with a strictly valid sidecar matching its exact digest; otherwise it is
  rebuilt from source before recording host metadata. The ninit recipe also
  installs its sidecar as
  `/usr/share/doc/sane-linux/ninit-glibc-provenance.txt`; both packages bundle
  their sidecar in the package archive under `.META/glibc-provenance`.

`scripts/check-license-artifacts.py` validates the sidecar fields when its ELF
payload is scanned, checks that the variant matches the prebuilt digest,
verifies the sidecar SHA-256 against the scanned artifact, and requires the
written offer to cover the build-host glibc source for host-rebuilt payloads.
Documentation checks pass on a clean checkout where these build-time sidecars
are absent. The written offer therefore covers the exact matching build-host
glibc source and relink kit for whichever ninit or BusyBox variant is
distributed.

Bundled glibc/LGPL texts and upstream provenance:

- [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt) — GNU LGPL v2.1; matches
  glibc 2.43 `COPYING.LIB`.
- [`licenses/glibc-LICENSES.txt`](licenses/glibc-LICENSES.txt) — glibc
  `LICENSES` file with the additional notices for BSD/ISC/CMU and other
  portions of glibc.
- [`licenses/glibc-2.43-COPYRIGHT.txt`](licenses/glibc-2.43-COPYRIGHT.txt) —
  Debian/Ubuntu `debian/copyright` from Ubuntu glibc `2.43-2ubuntu2.9`.

Complete corresponding glibc source, including the Debian/Ubuntu patch set,
is available at the archive URLs and SHA-256 digests recorded in
[`SOURCE-OFFER.md`](SOURCE-OFFER.md#complete-corresponding-glibc-source):

- Ubuntu glibc `2.43-2ubuntu2.9`:
  <https://launchpad.net/ubuntu/+source/glibc/2.43-2ubuntu2.9>
  (`glibc_2.43.orig.tar.xz` + `glibc_2.43-2ubuntu2.9.debian.tar.xz`).

### Object files / relink kit offer (LGPL-2.1 §6)

For **every** binary in the static-glibc table above, and for any other
distributed binary into which S.A.N.E linked glibc statically, S.A.N.E makes a
written offer valid for **at least three years after the last distribution of
that binary** to provide the complete corresponding glibc source and an
object-file / relink kit (non-library `*.o` files and/or source, exact build
and link scripts, and linker flags such as `-static`) that lets the recipient
modify glibc and relink the program with the modified library. The offer,
request contact (`ryuzarza@gmail.com`, subject `S.A.N.E glibc relink kit`), and
delivery terms are in
[`SOURCE-OFFER.md`](SOURCE-OFFER.md#relink-kit-offer).
This satisfies the LGPL-2.1 §6 written-offer path for prebuilt distro binaries
whose original build objects are not committed to this repository.

## Component inventory

| Component | S.A.N.E package version | License | Upstream source / bundled text |
|---|---|---|---|
| BusyBox (SPM package and rootfs binary, default source build) | 1.36.1 | GPL-2.0-only + LGPL-2.1 (embedded static build-host glibc) | <https://busybox.net/downloads/busybox-1.36.1.tar.bz2> (mirror asset in [v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source)); texts [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt), [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt) |
| BusyBox (explicit opt-in prebuilt payload) | 1.37.0 (`1:1.37.0-7ubuntu1`) | GPL-2.0-only + LGPL-2.1 (embedded static glibc) | Ubuntu source package in [v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source) as `busybox-ubuntu-1.37.0-7ubuntu1-source.tar.gz`; texts [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt), [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt) |
| Linux kernel (`bzImage`/`vmlinuz-virt`) | 6.6.134 | GPL-2.0-only WITH Linux-syscall-note (kernel) | <https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.134.tar.xz>; binary from Alpine v3.20.10 netboot, patches in <https://git.alpinelinux.org/aports/>; full bundle in [v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source); texts [`licenses/linux-COPYING.txt`](licenses/linux-COPYING.txt), [`licenses/linux-syscall-note.txt`](licenses/linux-syscall-note.txt), [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt) |
| LibreSSL | 3.9.2 | ISC (includes OpenSSL-derived code) | <https://cdn.openbsd.org/pub/OpenBSD/LibreSSL/libressl-3.9.2.tar.gz>; text [`licenses/libressl.txt`](licenses/libressl.txt) |
| curl | 8.11.0 | curl license (MIT/X derivative) | <https://curl.se/download/curl-8.11.0.tar.xz>; text [`licenses/curl.txt`](licenses/curl.txt) |
| dash (POSIX shell payload) | 0.5.13.6 | BSD-3-Clause | <http://gondor.apana.org.au/~herbert/dash/files/dash-0.5.13.6.tar.gz>; text [`licenses/dash.txt`](licenses/dash.txt) |
| bash (GNU shell payload) | 5.3 | GPL-3.0-or-later | <https://ftp.gnu.org/gnu/bash/bash-5.3.tar.gz>; text [`licenses/bash.txt`](licenses/bash.txt) (GPL-3.0) |
| nano (text editor payload, bundled ncurses) | 9.3 | GPL-3.0-or-later (nano) + MIT-like (ncurses) | <https://www.nano-editor.org/dist/latest/nano-9.3.tar.xz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>; texts [`licenses/nano.txt`](licenses/nano.txt), [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| coreutils (GNU core utilities payload) | 9.12 | GPL-3.0-or-later | <https://ftp.gnu.org/gnu/coreutils/coreutils-9.12.tar.xz>; text [`licenses/coreutils.txt`](licenses/coreutils.txt) (GPL-3.0) |
| kbd (console tools and keymaps/fonts payload) | 2.9.0 | GPL-2.0-or-later | <https://www.kernel.org/pub/linux/utils/kbd/kbd-2.9.0.tar.xz>; text [`licenses/kbd.txt`](licenses/kbd.txt) |
| procps-ng (process utilities payload, bundled ncurses) | 4.0.8 | GPL-2.0-or-later (programs) + LGPL-2.0 (libproc) + MIT-like (ncurses) | <https://sourceforge.net/projects/procps-ng/files/Production/procps-ng-4.0.8.tar.xz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>; texts [`licenses/procps-ng.txt`](licenses/procps-ng.txt), [`licenses/LGPL-2.0.txt`](licenses/LGPL-2.0.txt), [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| less (pager payload, bundled ncurses) | 710 | Less License (BSD-style) + MIT-like (ncurses) | <https://www.greenwoodsoftware.com/less/less-710.tar.gz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>; texts [`licenses/less.txt`](licenses/less.txt), [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| vim (editor payload, bundled ncurses) | 9.2.1559 | Vim License (GPL-compatible charityware) + MIT-like (ncurses) | <https://github.com/vim/vim/archive/refs/tags/v9.2.1559.tar.gz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>; texts [`licenses/vim.txt`](licenses/vim.txt), [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| gettext (i18n tools, bundled libtextstyle and tree-sitter parsers) | 1.0 | GPL-3.0-or-later (gettext, libtextstyle) + LGPL-2.1-or-later (libintl) + MIT (tree-sitter) | <https://ftp.gnu.org/gnu/gettext/gettext-1.0.tar.xz>; texts [`licenses/GPL-3.0.txt`](licenses/GPL-3.0.txt), [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt), [`licenses/tree-sitter.txt`](licenses/tree-sitter.txt) |
| screen (terminal multiplexer payload, bundled ncurses) | 5.0.3 | GPL-3.0-or-later (screen) + MIT-like (ncurses) | <https://ftp.gnu.org/gnu/screen/screen-5.0.3.tar.gz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>; texts [`licenses/GPL-3.0.txt`](licenses/GPL-3.0.txt), [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| util-linux (mount, blkid, lsblk, agetty) | 2.42.4 | GPL-2.0-or-later + LGPL-2.1-or-later | <https://cdn.kernel.org/pub/linux/utils/util-linux/v2.42/util-linux-2.42.4.tar.xz>; texts [`licenses/util-linux.txt`](licenses/util-linux.txt), [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt) |
| man-pages (manual pages) | 6.20 | Mixed: LGPL-3.0-only WITH LGPL-3.0-linking-exception (project) plus per-page licenses (GPL-1.0-or-later, GPL-2.0-only, GPL-2.0-or-later, GPL-3.0-or-later, LGPL-3.0-or-later, BSD-2-Clause, BSD-3-Clause, BSD-4-Clause-UC, MIT, Linux-man-pages-copyleft) | <https://www.kernel.org/pub/linux/docs/man-pages/man-pages-6.20.tar.xz>; text [`licenses/man-pages.txt`](licenses/man-pages.txt) |
| logrotate (log rotation payload, bundled popt) | 3.22.0 | GPL-2.0-or-later (logrotate) + MIT (popt) | <https://github.com/logrotate/logrotate/releases/download/3.22.0/logrotate-3.22.0.tar.xz> and <https://ftp.osuosl.org/pub/rpm/popt/releases/popt-1.x/popt-1.19.tar.gz>; texts [`licenses/logrotate.txt`](licenses/logrotate.txt), [`licenses/popt.txt`](licenses/popt.txt) |
| wpa_supplicant | 2.10 | BSD-3-Clause | <https://w1.fi/releases/wpa_supplicant-2.10.tar.gz>; texts [`licenses/wpa_supplicant.txt`](licenses/wpa_supplicant.txt), [`licenses/wpa_supplicant-COPYING.txt`](licenses/wpa_supplicant-COPYING.txt) |
| musl libc (headers and static objects) | 1.2.5 | MIT | <https://musl.libc.org/releases/musl-1.2.5.tar.gz>; text [`licenses/musl.txt`](licenses/musl.txt) |
| doas (OpenDoas) | 6.8.2 | ISC | <https://github.com/Duncaen/OpenDoas/releases/download/v6.8.2/opendoas-6.8.2.tar.gz>; text [`licenses/doas.txt`](licenses/doas.txt) |
| Limine bootloader (BIOS/UEFI payloads and `limine` CLI) | 12.9.6 | BSD-2-Clause + LGPL-2.1 (embedded static glibc in `usr/bin/limine`) | <https://github.com/Limine-Bootloader/Limine/releases/download/v12.9.6/limine-binary.tar.xz>; texts [`licenses/limine.txt`](licenses/limine.txt), [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt) |
| ca-certificates bundle | `20260816ubuntu0.26.04.2` (bundle SHA-256 `a9bdea6ecf3eea678a2a25ec45b6167abd5fe18c2caef26380186bceff2a5fdd`) | Individual CA certificate terms (Mozilla NSS/CA policy) + MPL-2.0 (Mozilla CA list/scripts); Debian/Ubuntu `ca-certificates` packaging GPL-2.0-or-later | Ubuntu source package <https://launchpad.net/ubuntu/+source/ca-certificates/20260816ubuntu0.26.04.2>; texts [`licenses/ca-certificates-copyright.txt`](licenses/ca-certificates-copyright.txt), [`licenses/MPL-2.0.txt`](licenses/MPL-2.0.txt), [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt) |
| disk-tools (`sgdisk`, `mke2fs`, `mkfs.fat`) | 1.0.0 (S.A.N.E package; `sgdisk` 1.0.10, `mke2fs` 1.47.1, `mkfs.fat` 4.2 from Ubuntu `4.2-1.2build1`) | GPL-2.0-only (gptfdisk, e2fsprogs) + GPL-3.0-only (dosfstools) + LGPL-2.1 (embedded static glibc in all three binaries) | dosfstools source in [v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source) as `dosfstools-ubuntu-4.2-1.2build1-source.tar.gz`; gptfdisk/e2fsprogs source via the written offer in [`SOURCE-OFFER.md`](SOURCE-OFFER.md); upstream gptfdisk <https://sourceforge.net/projects/gptfdisk/>, e2fsprogs <https://e2fsprogs.sourceforge.net/>, dosfstools <https://github.com/dosfstools/dosfstools>; texts [`licenses/GPL-2.0.txt`](licenses/GPL-2.0.txt), [`licenses/GPL-3.0.txt`](licenses/GPL-3.0.txt), [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt) |

## Source availability and relinking

- **glibc (LGPL-2.1):** complete corresponding source for Ubuntu glibc
  `2.43-2ubuntu2.9`, plus the relink kit offer (non-library object
  files/source, build scripts and linker flags) for all static-glibc
  binaries above, is in
  [`SOURCE-OFFER.md`](SOURCE-OFFER.md). The offer remains valid for at least
  three years after the last distribution of each covered binary. Requests:
  `ryuzarza@gmail.com` with subject `S.A.N.E glibc relink kit`.
- **BusyBox:** the Ubuntu `1:1.37.0-7ubuntu1` package binary is accompanied by
  `busybox-ubuntu-1.37.0-7ubuntu1-source.tar.gz` in
  [v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source);
  the source-built rootfs variant is accompanied by `busybox-1.36.1.tar.bz2`
  and `build-rootfs-1.36.1.sh` in the same release. BusyBox's upstream
  `LICENSE` shipped with the exact source revision is authoritative for its
  few permissively licensed files.
- **Linux kernel:** source is published as the
  `linux-6.6.134-sane-source.tar.gz` asset in the same release and through the
  written offer in [`SOURCE-OFFER.md`](SOURCE-OFFER.md).
- **mkfs.fat (GPL-3.0):** source is published as the Ubuntu dosfstools
  `4.2-1.2build1` source asset in the same release.
- **sgdisk, mke2fs (GPL-2.0) and optional GNU/GPL packages:** complete
  corresponding source and build scripts are available through the written
  offer in [`SOURCE-OFFER.md`](SOURCE-OFFER.md), which lists the binary
  SHA-256 digests. Package payloads fetched from the
  [`v1.2.1-prebuilt`](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-prebuilt)
  release are covered by the same notices and offer.
- **ca-certificates:** the shipped bundle's SHA-256 is
  `a9bdea6ecf3eea678a2a25ec45b6167abd5fe18c2caef26380186bceff2a5fdd`. Its
  source package (`ca-certificates 20260816ubuntu0.26.04.2`) is available from
  the Ubuntu archive and under the written offer in
  [`SOURCE-OFFER.md`](SOURCE-OFFER.md).

Notes:

- `ninit`, `spm`, the installer,
  and the account/network/reliability scripts are original MIT-licensed code in
  this repository. Their binaries that embed static glibc are listed in the
  glibc section above; the MIT license does not replace the LGPL-2.1
  obligations for the embedded glibc.
- Packages named `clawrza-*` are maintained by this project's author in
  <https://github.com/Iky969/clawrza-glibc-selfhost> and are not third-party to
  S.A.N.E Linux. They ship source recipes only; no standalone GCC, binutils,
  or glibc binary/library from those recipes is distributed in release images.
  If they were redistributed separately, upstream toolchain licenses (GPL-3.0
  with exceptions for GCC, LGPL-2.1 for glibc, GPL-3.0 for binutils) would
  apply.
- Generic SPDX placeholder license files (`MIT.txt`, `ISC.txt`,
  `BSD-2-Clause.txt`, `BSD-3-Clause.txt`) have been replaced by the actual
  upstream license notices of the shipped components; `licenses/README.md`
  records the provenance of every bundled text.
- If you redistribute an image, rootfs, or standalone package, include
  `LICENSE`, `NOTICE`, `THIRD_PARTY_LICENSES.md`, `SOURCE-OFFER.md`, and the
  full `licenses/` directory, and make the corresponding upstream source and
  relinking materials available as required by each license above. Package
  archives built with `scripts/build-package.sh` include these documents under
  `.META/legal/`; the ninit package also installs them under
  `/usr/share/doc/sane-linux/`.
