#!/bin/sh
# scripts/test-repo.sh -- tests for publish-repo.sh + fetch-repo.sh
#
# Uses a throwaway minisign keypair (never the real signing key) and a local
# HTTP server, so it is self-contained. Covers the positive install path and
# the fail-closed cases: tampered index, tampered package, missing dependency,
# circular dependency, duplicate package name and a malformed index.
set -u

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
PUBLISH="$REPO_ROOT/scripts/publish-repo.sh"
FETCH="$REPO_ROOT/scripts/fetch-repo.sh"
WORK="$(mktemp -d)"
SERVER_PID=""
cleanup() {
    [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }

command -v minisign >/dev/null 2>&1 || { echo "SKIP: minisign not installed"; exit 0; }
command -v python3  >/dev/null 2>&1 || { echo "SKIP: python3 not installed"; exit 0; }

# Throwaway keypair: the real private key must never be needed by tests.
minisign -G -W -p "$WORK/test.pub" -s "$WORK/test.key" >/dev/null 2>&1 || {
    echo "FAIL: cannot generate throwaway minisign key"; exit 1; }

# Dummy packages: beta has no deps, alpha depends on beta.
make_pkg() {
    name=$1 version=$2 depends=$3
    src="$WORK/src-$name"
    mkdir -p "$src/.META" "$src/x/usr/bin"
    printf 'name=%s\nversion=%s\nrelease=1\narch=x86_64\ndescription=dummy %s\nbase=false\n' "$name" "$version" "$name" > "$src/.META/package"
    printf '%s\n' "$depends" > "$src/.META/depends"
    printf '#!/bin/sh\necho %s\n' "$name" > "$src/x/usr/bin/$name"
    chmod 0755 "$src/x/usr/bin/$name"
    mkdir -p "$WORK/pkgs"
    tar -cJf "$WORK/pkgs/$name-$version-1-x86_64.spm.tar.xz" -C "$src" .
}
make_pkg beta 1.0 ""
make_pkg alpha 1.0 "beta"

bash "$PUBLISH" --packages "$WORK/pkgs" --out "$WORK/repo" --key "$WORK/test.key" --pubkey "$WORK/test.pub" >/dev/null 2>&1 \
    && ok "publish creates index + packages" || bad "publish creates index + packages"
[ -f "$WORK/repo/index.json" ] && [ -f "$WORK/repo/index.json.sig" ] \
    && ok "index and signature exist" || bad "index and signature exist"

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
(cd "$WORK/repo" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID=$!
i=0
while [ $i -lt 20 ]; do
    curl -fsS "http://127.0.0.1:$PORT/index.json" >/dev/null 2>&1 && break
    i=$((i + 1)); sleep 0.2
done
URL="http://127.0.0.1:$PORT"

# Positive: dependency order beta -> alpha, both downloaded.
out="$(sh "$FETCH" -r "$URL" -d "$WORK/dl" -k "$WORK/test.pub" alpha 2>&1)"
rc=$?
if [ $rc -eq 0 ] && [ -f "$WORK/dl/alpha-1.0-1-x86_64.spm.tar.xz" ] && [ -f "$WORK/dl/beta-1.0-1-x86_64.spm.tar.xz" ]; then
    ok "fetch resolves dependencies and downloads packages"
else
    bad "fetch resolves dependencies and downloads packages (rc=$rc) $out"
fi
first="$(printf '%s\n' "$out" | grep -oE '(alpha|beta) ' | head -n1)"
[ "$first" = "beta " ] && ok "dependency installed before dependent" \
    || bad "dependency installed before dependent (first=$first)"

# Negative helper: run fetch expecting failure with a message pattern.
expect_fail() {
    label=$1 pattern=$2; shift 2
    out="$(sh "$FETCH" -r "$URL" -d "$WORK/dl-neg" -k "$WORK/test.pub" "$@" 2>&1)"
    rc=$?
    if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q "$pattern"; then
        ok "$label fails closed"
    else
        bad "$label fails closed (rc=$rc) $out"
    fi
}
sign() { minisign -S -s "$WORK/test.key" -m "$WORK/repo/index.json" -x "$WORK/repo/index.json.sig" >/dev/null; }
entry() { # name version depends file
    printf '{"name":"%s","version":"%s","release":"1","arch":"x86_64","base":"false","depends":"%s","sha256":"%064d","file":"packages/%s"}\n' \
        "$1" "$2" "$3" 0 "$4"
}
header() { printf '{\n"schema":1,\n"channel":"stable",\n"generated":"2026-12-16T00:00:00Z",\n"packages":[\n'; }
footer() { printf ']\n}\n'; }

cp "$WORK/repo/index.json" "$WORK/index.json.bak"
cp "$WORK/repo/index.json.sig" "$WORK/index.json.sig.bak"

# Tampered index (signature no longer matches).
printf ' ' >> "$WORK/repo/index.json"
expect_fail "tampered index" "signature verification FAILED" alpha
cp "$WORK/index.json.bak" "$WORK/repo/index.json"

# Tampered package payload.
printf 'x' >> "$WORK/repo/packages/alpha-1.0-1-x86_64.spm.tar.xz"
expect_fail "tampered package" "SHA-256 mismatch" alpha
cp "$WORK/pkgs/alpha-1.0-1-x86_64.spm.tar.xz" "$WORK/repo/packages/"

# Missing dependency (signed).
{ header; entry aaa 1.0 ghost aaa-1.0-1-x86_64.spm.tar.xz; footer; } > "$WORK/repo/index.json"; sign
expect_fail "missing dependency" "missing dependency" aaa

# Circular dependency (signed).
{ header; entry aaa 1.0 bbb aaa-1.0-1-x86_64.spm.tar.xz; entry bbb 1.0 aaa bbb-1.0-1-x86_64.spm.tar.xz; footer; } > "$WORK/repo/index.json"; sign
expect_fail "circular dependency" "circular dependency" aaa

# Duplicate name / version conflict (signed).
{ header; entry aaa 1.0 "" aaa-1.0-1-x86_64.spm.tar.xz; entry aaa 2.0 "" aaa-2.0-1-x86_64.spm.tar.xz; footer; } > "$WORK/repo/index.json"; sign
expect_fail "duplicate package name" "version conflict" aaa

# Malformed index (signed but incomplete).
printf '{\n"schema":1,\n"packages":[\n]\n}\n' > "$WORK/repo/index.json"; sign
expect_fail "malformed index" "incomplete index document" aaa

printf '\nRepo tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
