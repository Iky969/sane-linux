# Bundled license texts

This directory contains the full upstream license texts and notices referenced
by S.A.N.E Linux. The generic SPDX placeholder files (`MIT.txt`, `ISC.txt`,
`BSD-2-Clause.txt`, `BSD-3-Clause.txt`) were removed and replaced with the
actual upstream notices below; each text was copied from the named upstream
release or distribution source package, not from a placeholder template.

| File | License / content | Provenance |
|---|---|---|
| `GPL-2.0.txt` | GNU General Public License v2.0 | Canonical GNU text distributed as `/usr/share/common-licenses/GPL-2` on Debian 13; original at <https://www.gnu.org/licenses/old-licenses/gpl-2.0.txt>; also matches glibc 2.43 `COPYINGv2` |
| `GPL-3.0.txt` | GNU General Public License v3.0 | Canonical GNU text distributed as `/usr/share/common-licenses/GPL-3` on Debian 13; original at <https://www.gnu.org/licenses/gpl-3.0.txt>; also matches glibc 2.43 `COPYINGv3` |
| `LGPL-2.1.txt` | GNU Lesser General Public License v2.1 | Canonical GNU text distributed as `/usr/share/common-licenses/LGPL-2.1` on Debian 13; original at <https://www.gnu.org/licenses/old-licenses/lgpl-2.1.txt>; byte-identical to glibc 2.43 `COPYING.LIB` |
| `LGPL-2.0.txt` | GNU Library General Public License v2.0 | `COPYING.LIB` from procps-ng 4.0.8 at <https://sourceforge.net/projects/procps-ng/files/Production/procps-ng-4.0.8.tar.xz> |
| `glibc-LICENSES.txt` | Additional glibc copying notices (BSD, ISC, CMU, and other portions) | Upstream `LICENSES` file from glibc 2.43 (<https://ftp.gnu.org/gnu/glibc/glibc-2.43.tar.xz>); SHA-256 `b22a69aa3f80a5201818c66cb0df0f25f9fa13cf5861b0093a058dbd12d50dce` |
| `glibc-2.43-COPYRIGHT.txt` | Debian/Ubuntu copyright file for glibc 2.43 (LGPL-2.1+ and per-file notices) | `debian/copyright` from Ubuntu source package `glibc 2.43-2ubuntu2.9`, <https://launchpad.net/ubuntu/+source/glibc/2.43-2ubuntu2.9> (`glibc_2.43-2ubuntu2.9.debian.tar.xz`) |
| `curl.txt` | curl license (MIT/X derivative with name-use restriction) | `COPYING` from curl 8.11.0 at <https://github.com/curl/curl/blob/curl-8_11_0/COPYING> |
| `dash.txt` | BSD-3-Clause (dash) | `COPYING` from dash 0.5.13.6 at <http://gondor.apana.org.au/~herbert/dash/files/dash-0.5.13.6.tar.gz> |
| `bash.txt` | GNU GPL v3.0 | Bundled GPL-3.0 text from GNU bash 5.3, <https://ftp.gnu.org/gnu/bash/bash-5.3.tar.gz> (identical to `GPL-3.0.txt`) |
| `coreutils.txt` | GNU GPL v3.0 | Bundled GPL-3.0 text from GNU coreutils 9.12, <https://ftp.gnu.org/gnu/coreutils/coreutils-9.12.tar.xz> (identical to `GPL-3.0.txt`) |
| `nano.txt` | GNU GPL v3.0 (nano) | `COPYING` from nano 9.3, <https://www.nano-editor.org/dist/latest/nano-9.3.tar.xz> |
| `ncurses.txt` | MIT-like (ncurses) | `COPYING` from ncurses 6.6, <https://ftp.gnu.org/gnu/ncurses/ncurses-6.6.tar.gz> |
| `kbd.txt` | GNU GPL v2.0 (kbd) | `COPYING` from kbd 2.9.0, <https://www.kernel.org/pub/linux/utils/kbd/kbd-2.9.0.tar.xz> |
| `procps-ng.txt` | GNU GPL v2.0 (procps-ng programs) | `COPYING` from procps-ng 4.0.8, <https://sourceforge.net/projects/procps-ng/files/Production/procps-ng-4.0.8.tar.xz> |
| `less.txt` | Less License (BSD-style) | `COPYING` from less 710, <https://www.greenwoodsoftware.com/less/less-710.tar.gz> |
| `vim.txt` | Vim License (GPL-compatible charityware) | `LICENSE` from Vim 9.2.1559, <https://github.com/vim/vim/archive/refs/tags/v9.2.1559.tar.gz> |
| `tree-sitter.txt` | MIT (bundled tree-sitter parsers in gettext) | Bundled tree-sitter LICENSE texts from GNU gettext 1.0, <https://ftp.gnu.org/gnu/gettext/gettext-1.0.tar.xz> |
| `util-linux.txt` | GNU GPL v2.0 (util-linux programs) | `COPYING` from util-linux 2.42.4, <https://cdn.kernel.org/pub/linux/utils/util-linux/v2.42/util-linux-2.42.4.tar.xz> |
| `logrotate.txt` | GNU GPL v2.0 (logrotate) | `COPYING` from logrotate 3.22.0, <https://github.com/logrotate/logrotate/releases/download/3.22.0/logrotate-3.22.0.tar.xz> |
| `popt.txt` | MIT (popt) | `COPYING` from popt 1.19, <https://ftp.osuosl.org/pub/rpm/popt/releases/popt-1.x/popt-1.19.tar.gz> |
| `man-pages.txt` | Collection of man-pages 6.20 per-page license texts (LGPL-3.0-with-exception, GPL, LGPL, BSD, MIT, Linux-man-pages-copyleft) | Upstream license texts from man-pages 6.20, <https://www.kernel.org/pub/linux/docs/man-pages/man-pages-6.20.tar.xz> |
| `wpa_supplicant.txt` | BSD-3-Clause license statement (wpa_supplicant/hostapd) | `README` from wpa_supplicant 2.10, <https://w1.fi/releases/wpa_supplicant-2.10.tar.gz> |
| `wpa_supplicant-COPYING.txt` | wpa_supplicant/hostapd copyright and BSD-only licensing note | `COPYING` from wpa_supplicant 2.10, <https://w1.fi/releases/wpa_supplicant-2.10.tar.gz> |
| `musl.txt` | MIT (musl libc), including the full 2-clause BSD TRE notice | `COPYRIGHT` from musl 1.2.5 plus the TRE copyright/license notice from `src/regex/regcomp.c` (also in `src/regex/tre.h`), <https://musl.libc.org/releases/musl-1.2.5.tar.gz> |
| `doas.txt` | ISC (OpenDoas) | `LICENSE` from OpenDoas v6.8.2, <https://github.com/Duncaen/OpenDoas/releases/download/v6.8.2/opendoas-6.8.2.tar.gz> |
| `libressl.txt` | ISC plus OpenSSL-derived license terms (LibreSSL), including the per-file ISC notice for `crypto/chacha/chacha.c` | `COPYING` from LibreSSL 3.9.2 plus the Joel Sing notice in `crypto/chacha/chacha.c`, <https://cdn.openbsd.org/pub/OpenBSD/LibreSSL/libressl-3.9.2.tar.gz> |
| `limine.txt` | BSD-2-Clause (Limine bootloader) | `COPYING` from Limine v12.9.6, <https://github.com/Limine-Bootloader/Limine/releases/download/v12.9.6/limine-binary.tar.xz> |
| `linux-COPYING.txt` | Linux kernel copying rules (GPL-2.0 WITH Linux-syscall-note) | `COPYING` from Linux 6.6.134, <https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.134.tar.xz> |
| `linux-syscall-note.txt` | Linux syscall exception notice | `LICENSES/exceptions/Linux-syscall-note` from Linux 6.6.134, <https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.134.tar.xz> |
| `MPL-2.0.txt` | Mozilla Public License 2.0 | Debian 13 `/usr/share/common-licenses/MPL-2.0` (SHA-256 `fab3dd6bdab226f1c08630b1dd917e11fcb4ec5e1e020e2c16f83a0a13863e85`); canonical texts at <https://www.mozilla.org/MPL/2.0/> and <https://raw.githubusercontent.com/spdx/license-list-data/main/text/MPL-2.0.txt> (the latter differs only in `https://` vs `http://` in Exhibit A); referenced by the Mozilla CA list/scripts in `ca-certificates` |
| `ca-certificates-copyright.txt` | Debian/Ubuntu copyright and per-certificate license notices for ca-certificates | `/usr/share/doc/ca-certificates/copyright` (source `debian/copyright`) from Ubuntu `ca-certificates 20260816ubuntu0.26.04.2`, <https://launchpad.net/ubuntu/+source/ca-certificates/20260816ubuntu0.26.04.2> |

Note: direct network access to `www.gnu.org` was unavailable from the build
host, so the three canonical GNU license texts were copied from Debian's
`common-licenses` package, which ships the unmodified texts originally
published by the Free Software Foundation. The canonical GNU license index is
<https://www.gnu.org/licenses/licenses.html>; the original per-license URLs
above are recorded for verification. Component-specific texts copied from
upstream tarballs or distro source packages retain their own FSF-address or
formatting variants.

For the GPL/LGPL binaries shipped in S.A.N.E Linux images, including the
static-glibc binaries and the glibc relink-kit offer, see
[`SOURCE-OFFER.md`](../SOURCE-OFFER.md), [`NOTICE`](../NOTICE), and
[`THIRD_PARTY_LICENSES.md`](../THIRD_PARTY_LICENSES.md).

## Prebuilt package payloads

The binaries under `packages/*/x` are build outputs and are not committed to
git (some metadata/certificate files are tracked exceptions). They are
published as `sane-packages-prebuilt-v1.2.1.tar.xz` in the
[`v1.2.1-prebuilt`](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-prebuilt)
release and fetched by `scripts/fetch-prebuilt-packages.sh`. The source offer
and license notices above apply to those payloads as well. Every SPM package
archive built by `scripts/build-package.sh` bundles `LICENSE`, `NOTICE`,
`THIRD_PARTY_LICENSES.md`, `SOURCE-OFFER.md` and this directory under
`.META/legal/`, so standalone package recipients receive the same notices and
offer; the ninit package payload also installs them under
`/usr/share/doc/sane-linux/`.

## License artifact allowlist

`allowlist.json` is consumed by `scripts/check-license-artifacts.py` and by the
`license-check` GitHub Actions workflow. Each entry names a binary path or
glob, its license, and its source reference. First-party packages are marked
with `first_party: true` so they are not mistaken for third-party GPL payloads.
`*` and `?` in globs do not cross `/`; use `**` for recursive matching.
Unreadable files or directories fail the gate rather than being skipped.

Every ELF that contains glibc static-link markers (`GLIBC_PRIVATE` or
`GLIBC_TUNABLES`) must match an entry with a `static_glibc` object containing
non-empty `package`, `version`, `source_ref`, and `relink_ref` fields (and
optional `copyright_refs`); its `license` field must also name `LGPL-2.1`.
The checker verifies that the required LGPL/glibc texts and notices exist and
that each detected static-glibc binary path is listed in `NOTICE`,
`THIRD_PARTY_LICENSES.md`, and `SOURCE-OFFER.md`, with the recorded glibc
version/source references present.

Optional `sha256` fields pin critical prebuilt artifacts (BusyBox, kernel,
dosfstools/disk-tools, ca-certificates bundle, Limine payloads, curl, doas,
LibreSSL, wpa_supplicant, musl); when present they are checked for every
matched regular file. `packages/ninit/x/sbin/init` and
`packages/busybox/x/bin/busybox` intentionally have no fixed `sha256` pin
because their payloads can be compiled with the host toolchain (ninit in CI,
BusyBox by default). Instead each entry names a build-time `glibc_provenance`
sidecar (`packages/<pkg>/.META/glibc-provenance`) and `prebuilt_sha256`.
Sidecars are generated by the package recipes from the actual build and are
never committed; documentation checks pass on a clean checkout without them.
When an ELF payload is scanned, the checker validates the sidecar's `variant`
(`prebuilt` or `host-rebuild`), payload SHA-256, glibc version, distro, source
package/version and source URL, keeps the two variants distinct, verifies the
sidecar digest against the scanned artifact, and requires docs/offer coverage
for host-rebuilt glibc. `packages/ninit/build.sh` writes the sidecar from the
actual build-host glibc and ships a copy in the ninit package docs;
`packages/busybox/build.sh` reuses a cached binary only with a digest-matching
valid sidecar, otherwise it rebuilds from source before recording host metadata.
The `static_glibc.version` value in the allowlist describes the pinned prebuilt
payload (Ubuntu glibc `2.43-2ubuntu2.9`); a source-built payload's exact
glibc version comes from its validated sidecar. Applet
symlinks are skipped because they are aliases, not independent payloads; a
new regular ELF still fails unless it is registered here. When adding a new
binary, update this file, `THIRD_PARTY_LICENSES.md`, and `NOTICE` in the same
PR, and publish its source asset if it is third-party.
