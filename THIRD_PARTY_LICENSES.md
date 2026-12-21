# Third-Party Components and License Notices

S.A.N.E Linux ships binaries produced by upstream projects. The project's own
source is MIT-licensed ([LICENSE](LICENSE)); the components below keep their
upstream licenses. This notice accompanies distributed rootfs, initramfs and
raw disk images. Full license texts are bundled under [`licenses/`](licenses/)
and the written GPL source offer is in [`SOURCE-OFFER.md`](SOURCE-OFFER.md).

| Component | S.A.N.E package version | License | Upstream source |
|---|---|---|---|
| BusyBox (SPM package binary, Ubuntu build) | 1.37.0 (`1:1.37.0-7ubuntu1`) | GPL-2.0-only | Ubuntu source package in [v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source) as `busybox-ubuntu-1.37.0-7ubuntu1-source.tar.gz` |
| BusyBox (source-built rootfs path) | 1.36.1 | GPL-2.0-only | <https://busybox.net/downloads/busybox-1.36.1.tar.bz2> (mirror asset in [v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source)) |
| Linux kernel (`bzImage`/`vmlinuz-virt`) | 6.6.134 | GPL-2.0-only | <https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.134.tar.xz>; binary from Alpine v3.20.10 netboot, patches in <https://git.alpinelinux.org/aports/>; full bundle in [v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source) |
| LibreSSL | 3.9.2 | ISC (includes OpenSSL-derived code) | <https://cdn.openbsd.org/pub/OpenBSD/LibreSSL/libressl-3.9.2.tar.gz> |
| curl | 8.11.0 | curl license (MIT/X derivative) | <https://curl.se/download/curl-8.11.0.tar.xz>, bundled text in [`licenses/curl.txt`](licenses/curl.txt) |
| dash (POSIX shell payload) | 0.5.13.6 | BSD-3-Clause | <http://gondor.apana.org.au/~herbert/dash/files/dash-0.5.13.6.tar.gz>, bundled text in [`licenses/dash.txt`](licenses/dash.txt) |
| bash (GNU shell payload) | 5.3 | GPL-3.0-or-later | <https://ftp.gnu.org/gnu/bash/bash-5.3.tar.gz>, bundled text in [`licenses/bash.txt`](licenses/bash.txt) |
| nano (text editor payload, bundled ncurses) | 9.3 | GPL-3.0-or-later (nano) + MIT-like (ncurses) | <https://www.nano-editor.org/dist/latest/nano-9.3.tar.xz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>, bundled texts in [`licenses/nano.txt`](licenses/nano.txt) and [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| coreutils (GNU core utilities payload) | 9.12 | GPL-3.0-or-later | <https://ftp.gnu.org/gnu/coreutils/coreutils-9.12.tar.xz>, bundled text in [`licenses/coreutils.txt`](licenses/coreutils.txt) |
| kbd (console tools and keymaps/fonts payload) | 2.9.0 | GPL-2.0-or-later | <https://www.kernel.org/pub/linux/utils/kbd/kbd-2.9.0.tar.xz>, bundled text in [`licenses/kbd.txt`](licenses/kbd.txt) |
| procps-ng (process utilities payload, bundled ncurses) | 4.0.8 | GPL-2.0-or-later (programs) + LGPL-2.0 (libproc) + MIT-like (ncurses) | <https://sourceforge.net/projects/procps-ng/files/Production/procps-ng-4.0.8.tar.xz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>, bundled texts in [`licenses/procps-ng.txt`](licenses/procps-ng.txt), [`licenses/LGPL-2.0.txt`](licenses/LGPL-2.0.txt) and [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| less (pager payload, bundled ncurses) | 710 | Less License (BSD-style) + MIT-like (ncurses) | <https://www.greenwoodsoftware.com/less/less-710.tar.gz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>, bundled texts in [`licenses/less.txt`](licenses/less.txt) and [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| vim (editor payload, bundled ncurses) | 9.2.1559 | Vim License (GPL-compatible charityware) + MIT-like (ncurses) | <https://github.com/vim/vim/archive/refs/tags/v9.2.1559.tar.gz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>, bundled texts in [`licenses/vim.txt`](licenses/vim.txt) and [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| gettext (i18n tools, bundled libtextstyle and tree-sitter parsers) | 1.0 | GPL-3.0-or-later (gettext, libtextstyle) + LGPL-2.1-or-later (libintl) + MIT (tree-sitter) | <https://ftp.gnu.org/gnu/gettext/gettext-1.0.tar.xz>, bundled texts in [`licenses/GPL-3.0.txt`](licenses/GPL-3.0.txt), [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt) and [`licenses/tree-sitter.txt`](licenses/tree-sitter.txt) |
| screen (terminal multiplexer payload, bundled ncurses) | 5.0.3 | GPL-3.0-or-later (screen) + MIT-like (ncurses) | <https://ftp.gnu.org/gnu/screen/screen-5.0.3.tar.gz> and <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz>, bundled texts in [`licenses/GPL-3.0.txt`](licenses/GPL-3.0.txt) and [`licenses/ncurses.txt`](licenses/ncurses.txt) |
| util-linux (mount, blkid, lsblk, agetty) | 2.42.4 | GPL-2.0-or-later + LGPL-2.1-or-later | <https://cdn.kernel.org/pub/linux/utils/util-linux/v2.42/util-linux-2.42.4.tar.xz>, bundled text in [`licenses/util-linux.txt`](licenses/util-linux.txt) and [`licenses/LGPL-2.1.txt`](licenses/LGPL-2.1.txt) |
| man-pages (manual pages) | 6.20 | Mixed: LGPL-3.0-only WITH LGPL-3.0-linking-exception (project) plus per-page licenses (GPL-1.0-or-later, GPL-2.0-only, GPL-2.0-or-later, GPL-3.0-or-later, LGPL-3.0-or-later, BSD-2-Clause, BSD-3-Clause, BSD-4-Clause-UC, MIT, Linux-man-pages-copyleft) | <https://www.kernel.org/pub/linux/docs/man-pages/man-pages-6.20.tar.xz>, bundled texts in [`licenses/man-pages.txt`](licenses/man-pages.txt) |
| logrotate (log rotation payload, bundled popt) | 3.22.0 | GPL-2.0-or-later (logrotate) + MIT (popt) | <https://github.com/logrotate/logrotate/releases/download/3.22.0/logrotate-3.22.0.tar.xz> and <https://ftp.osuosl.org/pub/rpm/popt/releases/popt-1.x/popt-1.19.tar.gz>, bundled texts in [`licenses/logrotate.txt`](licenses/logrotate.txt) and [`licenses/popt.txt`](licenses/popt.txt) |
| wpa_supplicant | 2.10 | BSD-3-Clause (GPL-2.0 alternative) | <https://w1.fi/releases/wpa_supplicant-2.10.tar.gz> |
| musl libc (headers and static objects) | 1.2.5 | MIT | <https://musl.libc.org/releases/musl-1.2.5.tar.gz> |
| doas (OpenDoas) | 6.8.2 | ISC | <https://github.com/Duncaen/OpenDoas/releases/download/v6.8.2/opendoas-6.8.2.tar.gz> |
| Limine bootloader (BIOS/UEFI payloads) | 12.9.6 | BSD-2-Clause | <https://github.com/Limine-Bootloader/Limine/releases/download/v12.9.6/limine-binary.tar.xz> (license in upstream `COPYING`) |
| ca-certificates bundle | 2024.11 (S.A.N.E package; upstream bundle varies by build host, e.g. `20250419+deb13u1`) | Individual CA terms; Debian `ca-certificates` packaging GPL-2.0+ | <https://salsa.debian.org/debian/ca-certificates> |
| disk-tools (`sgdisk`, `mke2fs`, `mkfs.fat`) | 1.0.0 (S.A.N.E package; `sgdisk` 1.0.10, `mke2fs` 1.47.1, `mkfs.fat` 4.2 from Ubuntu `4.2-1.2build1`) | GPL-2.0 (gptfdisk, e2fsprogs), GPL-3.0 (dosfstools) | dosfstools source in [v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source) as `dosfstools-ubuntu-4.2-1.2build1-source.tar.gz`; gptfdisk/e2fsprogs source via the written offer in [`SOURCE-OFFER.md`](SOURCE-OFFER.md); upstream gptfdisk <https://sourceforge.net/projects/gptfdisk/>, e2fsprogs <https://e2fsprogs.sourceforge.net/>, dosfstools <https://github.com/dosfstools/dosfstools> |

## Source availability

Binary BusyBox is included together with its complete corresponding source in
[v1.2.1-source](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-source):
the Ubuntu `1:1.37.0-7ubuntu1` package binary is covered by
`busybox-ubuntu-1.37.0-7ubuntu1-source.tar.gz`, and the source-built rootfs
variant is covered by `busybox-1.36.1.tar.bz2` plus
`build-rootfs-1.36.1.sh`. The Linux kernel binary is accompanied by its source
through the written offer in [`SOURCE-OFFER.md`](SOURCE-OFFER.md) and the
`linux-6.6.134-sane-source.tar.gz` asset in the same release. The GPL-3.0
`mkfs.fat` binary is accompanied by the Ubuntu `dosfstools 4.2-1.2build1`
source in `dosfstools-ubuntu-4.2-1.2build1-source.tar.gz`.

For the kernel, BusyBox and `mkfs.fat` binaries, redistributors do not need to
obtain these sources separately; they are already published with the release.
The GPL-2.0 `sgdisk` and `mke2fs` binaries are covered by the written offer in
[`SOURCE-OFFER.md`](SOURCE-OFFER.md), which also lists their binary SHA-256
digests.

Notes:

- BusyBox contains a few files under other permissive licenses; the upstream
  `LICENSE` file shipped with the exact source revision is authoritative.
- Packages named `clawrza-*` are maintained by this project's author in
  <https://github.com/Iky969/clawrza-glibc-selfhost> and are not third-party to
  S.A.N.E Linux. They are built from upstream toolchain sources whose licenses
  (GPL-3.0 with exceptions for GCC, LGPL-2.1 for glibc, GPL-3.0 for binutils)
  apply to those toolchain packages when redistributed separately.
- `ninit`, `spm`, the installer and the account/network/reliability scripts are
  original MIT-licensed code in this repository.
- If you redistribute an image, include this notice together with `LICENSE`
  and make the corresponding upstream source available as required by each
  license above.
