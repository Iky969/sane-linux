# Bundled license texts

This directory contains full texts for licenses referenced by S.A.N.E Linux.

| File | License | Provenance |
|---|---|---|
| `GPL-2.0.txt` | GNU General Public License v2.0 | Canonical GNU text distributed as `/usr/share/common-licenses/GPL-2` on Debian 13; original at <https://www.gnu.org/licenses/old-licenses/gpl-2.0.txt> |
| `GPL-3.0.txt` | GNU General Public License v3.0 | Canonical GNU text distributed as `/usr/share/common-licenses/GPL-3` on Debian 13; original at <https://www.gnu.org/licenses/gpl-3.0.txt> |
| `LGPL-2.1.txt` | GNU Lesser General Public License v2.1 | Canonical GNU text distributed as `/usr/share/common-licenses/LGPL-2.1` on Debian 13; original at <https://www.gnu.org/licenses/old-licenses/lgpl-2.1.txt> |
| `LGPL-2.0.txt` | GNU Library General Public License v2.0 | `COPYING.LIB` from procps-ng 4.0.8 at <https://sourceforge.net/projects/procps-ng/files/Production/procps-ng-4.0.8.tar.xz> |
| `ISC.txt` | ISC License | SPDX canonical text at <https://raw.githubusercontent.com/spdx/license-list-data/main/text/ISC.txt> |
| `MIT.txt` | MIT License | SPDX canonical text at <https://raw.githubusercontent.com/spdx/license-list-data/main/text/MIT.txt> |
| `BSD-2-Clause.txt` | BSD 2-Clause "Simplified" License | SPDX canonical text at <https://raw.githubusercontent.com/spdx/license-list-data/main/text/BSD-2-Clause.txt> |
| `BSD-3-Clause.txt` | BSD 3-Clause "New" or "Revised" License | SPDX canonical text at <https://raw.githubusercontent.com/spdx/license-list-data/main/text/BSD-3-Clause.txt> |
| `curl.txt` | curl license (MIT/X derivative with name-use restriction) | `COPYING` from curl 8.11.0 at <https://github.com/curl/curl/blob/curl-8_11_0/COPYING> |

Note: direct network access to `www.gnu.org` was unavailable from the build
host, so the three GNU license texts were copied from Debian's
`common-licenses` package, which ships the unmodified texts originally
published by the Free Software Foundation. The canonical GNU license index is
<https://www.gnu.org/licenses/licenses.html>; the original per-license URLs
above are recorded for verification.

For the GPL-2.0-only binaries shipped in S.A.N.E Linux images, see
[`SOURCE-OFFER.md`](../SOURCE-OFFER.md) and
[`THIRD_PARTY_LICENSES.md`](../THIRD_PARTY_LICENSES.md).

## Prebuilt package payloads

The binaries under `packages/*/x` are build outputs and are not committed to
git. They are published as `sane-packages-prebuilt-v1.2.1.tar.xz` in the
[`v1.2.1-prebuilt`](https://github.com/Iky969/sane-linux/releases/tag/v1.2.1-prebuilt)
release and fetched by `scripts/fetch-prebuilt-packages.sh`. The source offer
and license notices above apply to those payloads as well.

## License artifact allowlist

`allowlist.json` is consumed by `scripts/check-license-artifacts.py` and by the
`license-check` GitHub Actions workflow. Each entry names a binary path or
glob, its license, and its source reference. First-party packages are marked
with `first_party: true` so they are not mistaken for third-party GPL payloads.
`*` and `?` in globs do not cross `/`; use `**` for recursive matching.
Unreadable files or directories fail the gate rather than being skipped.
Optional `sha256` fields pin critical binaries (BusyBox, kernel, dosfstools);
when present they are checked for every matched regular file. Applet symlinks
are skipped because they are aliases, not independent payloads; a new regular
ELF still fails unless it is registered here. When adding a new binary, update
this file and `THIRD_PARTY_LICENSES.md` in the same PR, and publish its source
asset if it is third-party.
