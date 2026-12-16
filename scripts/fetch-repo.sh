#!/bin/sh
# Fetch packages from the SANE package repository and optionally install them.
#
# Security order (never skip a step):
#   1. download index.json + index.json.sig
#   2. verify the signature with the trusted public key
#   3. only then parse and validate the index
#   4. download packages, verify SHA-256 against the signed index
#   5. hand the verified files to spm
#
# POSIX sh + awk only (runs on the BusyBox installer); minisign must be present
# or the script fails closed - it never falls back to unverified data.
#
# Usage: fetch-repo.sh [-r REPO_URL] [-d DEST_DIR] [-k PUBKEY] [--install] PKG...
set -eu

REPO_URL="https://spm-repo-sane.s3.ap-southeast-2.amazonaws.com"
DEST_DIR=""
PUBKEY=""
DO_INSTALL=0
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"

while [ $# -gt 0 ]; do
    case "$1" in
        -r) REPO_URL="$2"; shift 2 ;;
        -d) DEST_DIR="$2"; shift 2 ;;
        -k) PUBKEY="$2"; shift 2 ;;
        --install) DO_INSTALL=1; shift ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        -*) printf 'ERROR: unknown option: %s\n' "$1" >&2; exit 1 ;;
        *) break ;;
    esac
done
[ $# -gt 0 ] || { printf 'ERROR: no package names given\n' >&2; exit 1; }

if [ -z "$PUBKEY" ]; then
    if [ -f "$SCRIPT_DIR/repo/minisign.pub" ]; then
        PUBKEY="$SCRIPT_DIR/repo/minisign.pub"
    else
        printf 'ERROR: public key not found (scripts/repo/minisign.pub); use -k\n' >&2
        exit 1
    fi
fi
[ -f "$PUBKEY" ] || { printf 'ERROR: public key not found: %s\n' "$PUBKEY" >&2; exit 1; }

# Fail closed: without a verifier we must not consume the index at all.
command -v minisign >/dev/null 2>&1 || {
    printf 'ERROR: minisign is required to verify the repository index\n' >&2
    printf '       (refusing to continue without signature verification)\n' >&2
    exit 1
}
if command -v curl >/dev/null 2>&1; then
    fetch() { curl -fsS --retry 2 --connect-timeout 15 -o "$2" "$1"; }
elif command -v wget >/dev/null 2>&1; then
    fetch() { wget -q -O "$2" "$1"; }
else
    printf 'ERROR: curl or wget is required\n' >&2
    exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT INT TERM

# 1-2. Download the index and verify its signature before looking inside it.
printf 'Fetching index from %s\n' "$REPO_URL"
fetch "$REPO_URL/index.json" "$TMP/index.json"
fetch "$REPO_URL/index.json.sig" "$TMP/index.json.sig"
minisign -V -m "$TMP/index.json" -x "$TMP/index.json.sig" -P "$(grep -v '^untrusted comment:' "$PUBKEY" | head -n1)" >/dev/null || {
    printf 'ERROR: repository index signature verification FAILED\n' >&2
    exit 1
}

# 3. Parse and validate the signed index, then resolve the dependency order.
ORDER="$TMP/order"
awk -v roots="$*" '
    function fail(msg) { printf "ERROR: index: %s\n", msg > "/dev/stderr"; failed = 1; exit 1 }
    function value(body, key,    re, s) {
        re = "\"" key "\":\"[^\"]*\""
        if (!match(body, re)) return ""
        s = substr(body, RSTART, RLENGTH)
        sub("^\"" key "\":\"", "", s)
        sub("\"$", "", s)
        return s
    }
    function valid_name(s) { return s ~ /^[A-Za-z0-9._+-]+$/ }
    BEGIN { nr = 0; schema_seen = 0; channel_seen = 0; gen_seen = 0; pkgs_seen = 0; closed = 0 }
    NR == 1 { if ($0 != "{") fail("first line is not an opening brace"); next }
    /^"schema":/ {
        if (schema_seen) fail("duplicate schema field")
        if ($0 != "\"schema\":1,") fail("unsupported schema version")
        schema_seen = 1; next
    }
    /^"channel":/ {
        if (channel_seen) fail("duplicate channel field")
        if ($0 !~ /^"channel":"[a-z0-9-]+",$/) fail("invalid channel field")
        channel_seen = 1; next
    }
    /^"generated":/ {
        if (gen_seen) fail("duplicate generated field")
        if ($0 !~ /^"generated":"[0-9T:Z-]+",$/) fail("invalid generated field")
        gen_seen = 1; next
    }
    $0 == "\"packages\":[" { if (pkgs_seen) fail("duplicate packages field"); pkgs_seen = 1; next }
    $0 == "]" { pk_end = 1; next }
    $0 == "}" { closed = 1; next }
    /^\{/ {
        if (!pkgs_seen || pk_end) fail("package entry outside packages array")
        line = $0
        sub(/},?$/, "", line)
        if (line !~ /^\{"name":"/) fail("malformed package entry")
        body = substr(line, 2)
        copy = body
        if (gsub(/":"/, "&", copy) != 8) fail("package entry has wrong field count")
        n = split("name version release arch base depends sha256 file", keys, " ")
        for (i = 1; i <= n; i++) {
            copy = body
            if (gsub("\"" keys[i] "\":", "&", copy) != 1) fail("missing or duplicate field " keys[i])
        }
        name = value(body, "name"); version = value(body, "version")
        release = value(body, "release"); arch = value(body, "arch")
        base = value(body, "base"); depends = value(body, "depends")
        sha = value(body, "sha256"); file = value(body, "file")
        if (!valid_name(name)) fail("invalid package name")
        if (version !~ /^[A-Za-z0-9._+-]+$/ || release !~ /^[A-Za-z0-9._+-]+$/) fail("invalid version")
        if (arch != "x86_64" && arch != "all") fail("invalid arch for " name)
        if (base != "true" && base != "false") fail("invalid base flag for " name)
        if (length(sha) != 64 || sha ~ /[^0-9a-f]/) fail("invalid sha256 for " name)
        if (file !~ /^packages\/[A-Za-z0-9._+-]+$/) fail("invalid file path for " name)
        if (depends != "" && depends !~ /^[A-Za-z0-9._+-]+(,[A-Za-z0-9._+-]+)*$/) fail("invalid depends for " name)
        if (name in pkgfile) fail("duplicate package name (version conflict): " name)
        pkgfile[name] = file; pkgsha[name] = sha; pkgdep[name] = depends
        pkgver[name] = version "-" release
        nr++; next
    }
    { fail("unexpected line " NR) }
    function visit(name, path,    i, d, list, nd) {
        if (!(name in pkgfile)) fail("missing dependency or package: " name)
        if (state[name] == 2) return
        if (state[name] == 1) fail("circular dependency: " path " -> " name)
        state[name] = 1
        nd = split(pkgdep[name], list, ",")
        for (i = 1; i <= nd; i++) if (list[i] != "") visit(list[i], path " -> " name)
        state[name] = 2
        print name "\t" pkgfile[name] "\t" pkgsha[name] "\t" pkgver[name]
    }
    END {
        if (failed) exit 1
        if (!schema_seen || !channel_seen || !gen_seen || !pkgs_seen || !pk_end || !closed)
            fail("incomplete index document")
        if (nr == 0) fail("index contains no packages")
        n = split(roots, want, " ")
        for (i = 1; i <= n; i++) visit(want[i], "root")
    }
' "$TMP/index.json" > "$ORDER" || { printf 'ERROR: index validation failed\n' >&2; exit 1; }

[ -s "$ORDER" ] || { printf 'ERROR: resolver produced no packages\n' >&2; exit 1; }

# 4. Download every package and verify it against the signed index.
if [ -z "$DEST_DIR" ]; then
    DEST_DIR="$(mktemp -d)"
fi
mkdir -p "$DEST_DIR"
while IFS="$(printf '\t')" read -r name file sha version; do
    out="$DEST_DIR/$(basename "$file")"
    printf '  %-16s %-8s %s\n' "$name" "$version" "$(basename "$file")"
    fetch "$REPO_URL/$file" "$out"
    actual="$(sha256sum "$out" | cut -d' ' -f1)"
    if [ "$actual" != "$sha" ]; then
        printf 'ERROR: SHA-256 mismatch for %s\nExpected: %s\nGot:      %s\n' "$file" "$sha" "$actual" >&2
        rm -f "$out"
        exit 1
    fi
done < "$ORDER"

# 5. Optional install in dependency order (spm keeps doing its own checks).
if [ "$DO_INSTALL" -eq 1 ]; then
    command -v spm >/dev/null 2>&1 || { printf 'ERROR: spm not found in PATH\n' >&2; exit 1; }
    while IFS="$(printf '\t')" read -r name file sha version; do
        printf 'Installing %s %s\n' "$name" "$version"
        spm install "$DEST_DIR/$(basename "$file")"
    done < "$ORDER"
fi
printf 'Done: %d package(s) verified in %s\n' "$(wc -l < "$ORDER")" "$DEST_DIR"
