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
export SPM_REPO_STATE_DIR="$WORK/state"
SERVER_PID=""
SERVER_PID2=""
cleanup() {
    [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
    [ -n "$SERVER_PID2" ] && kill "$SERVER_PID2" 2>/dev/null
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
out="$(sh "$FETCH" -r "$URL/" -d "$WORK/dl" -k "$WORK/test.pub" --insecure alpha 2>&1)"
rc=$?
if [ $rc -eq 0 ] && [ -f "$WORK/dl/alpha-1.0-1-x86_64.spm.tar.xz" ] && [ -f "$WORK/dl/beta-1.0-1-x86_64.spm.tar.xz" ]; then
    ok "fetch resolves dependencies and downloads packages"
else
    bad "fetch resolves dependencies and downloads packages (rc=$rc) $out"
fi
first="$(printf '%s\n' "$out" | grep -oE '(alpha|beta) ' | head -n1)"
[ "$first" = "beta " ] && ok "dependency installed before dependent" \
    || bad "dependency installed before dependent (first=$first)"

# Multi-mirror: an unreachable first mirror falls back to the next one.
out="$(sh "$FETCH" -r http://127.0.0.1:1 -r "$URL" -d "$WORK/dl-mm" -k "$WORK/test.pub" --insecure alpha 2>&1)"
rc=$?
if [ $rc -eq 0 ] && [ -f "$WORK/dl-mm/beta-1.0-1-x86_64.spm.tar.xz" ]; then
    ok "falls back to the next mirror"
else
    bad "falls back to the next mirror (rc=$rc) $out"
fi

# Package failover: the first mirror serves the index but 404s the tarball.
mkdir -p "$WORK/repo-partial/packages"
cp "$WORK/repo/index.json" "$WORK/repo/index.json.sig" "$WORK/repo-partial/"
PORT2=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
(cd "$WORK/repo-partial" && exec python3 -m http.server "$PORT2" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID2=$!
i=0
while [ $i -lt 20 ]; do
    curl -fsS "http://127.0.0.1:$PORT2/index.json" >/dev/null 2>&1 && break
    i=$((i + 1)); sleep 0.2
done
out="$(sh "$FETCH" -r "http://127.0.0.1:$PORT2" -r "$URL" -d "$WORK/dl-pf" -k "$WORK/test.pub" --insecure beta 2>&1)"
rc=$?
if [ $rc -eq 0 ] && [ -f "$WORK/dl-pf/beta-1.0-1-x86_64.spm.tar.xz" ]; then
    ok "package falls back to the next mirror"
else
    bad "package falls back to the next mirror (rc=$rc) $out"
fi

# Cross-mirror rollback: a generation accepted from mirror A is enforced on B.
printf '7\n' > "$SPM_REPO_STATE_DIR/$(printf '%s' "$(grep -v -e '^untrusted comment:' -e '^$' "$WORK/test.pub" | head -n1)" | sha256sum | cut -c1-16).generation"
out="$(sh "$FETCH" -r "$URL" -r "http://127.0.0.1:$PORT2" -d "$WORK/dl-xm" -k "$WORK/test.pub" --insecure alpha 2>&1)"
rc=$?
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q "possible rollback"; then
    ok "cross-mirror rollback rejected"
else
    bad "cross-mirror rollback rejected (rc=$rc) $out"
fi
rm -f "$SPM_REPO_STATE_DIR"/*.generation

# Error split: every mirror unreachable vs every mirror unverifiable.
out="$(sh "$FETCH" -r http://127.0.0.1:1 -r http://127.0.0.1:2 -d "$WORK/dl-ur" -k "$WORK/test.pub" --insecure aaa 2>&1)"
printf '%s' "$out" | grep -q "cannot reach any repository mirror" \
    && ok "unreachable mirrors report a network error" \
    || bad "unreachable mirrors report a network error: $out"
cp "$WORK/repo/index.json" "$WORK/index-pre-split.bak"
printf ' ' >> "$WORK/repo/index.json"
out="$(sh "$FETCH" -r "$URL" -r "$URL" -d "$WORK/dl-sig" -k "$WORK/test.pub" --insecure aaa 2>&1)"
printf '%s' "$out" | grep -q "signature verification FAILED" \
    && ok "unverifiable index reports a signature error" \
    || bad "unverifiable index reports a signature error: $out"
cp "$WORK/index-pre-split.bak" "$WORK/repo/index.json"

# Negative helper: run fetch expecting failure with a message pattern.
expect_fail() {
    label=$1 pattern=$2; shift 2
    out="$(sh "$FETCH" -r "$URL" -d "$WORK/dl-neg" -k "$WORK/test.pub" --insecure "$@" 2>&1)"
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
header() { printf '{\n"schema":1,\n"channel":"stable",\n"generation":1,\n"expires":"2099-01-01T00:00:00Z",\n"generated":"2026-12-16T00:00:00Z",\n"packages":[\n'; }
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

# Channel mismatch (signed index advertises another channel).
{ printf '{\n"schema":1,\n"channel":"testing",\n"generated":"2026-12-16T00:00:00Z",\n"packages":[\n'; entry aaa 1.0 "" aaa-1.0-1-x86_64.spm.tar.xz; footer; } > "$WORK/repo/index.json"; sign
expect_fail "channel mismatch" "does not match expected" aaa

# Cleartext http is refused unless --insecure is explicit.
out="$(sh "$FETCH" -r "$URL" -d "$WORK/dl-http" -k "$WORK/test.pub" aaa 2>&1)"; rc=$?
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q "refusing plain http"; then
    ok "plain http refused without --insecure"
else
    bad "plain http refused without --insecure (rc=$rc) $out"
fi

# --install path: a shim spm records the order instead of touching the system.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/spm" <<SHIM
#!/bin/sh
echo "install \$(basename "\$2")" >> "$WORK/spm.log"
SHIM
chmod 0755 "$WORK/bin/spm"
cp "$WORK/index.json.bak" "$WORK/repo/index.json"
cp "$WORK/index.json.sig.bak" "$WORK/repo/index.json.sig"
: > "$WORK/spm.log"
PATH="$WORK/bin:$PATH" sh "$FETCH" -r "$URL" -k "$WORK/test.pub" --insecure --install alpha >/dev/null 2>&1 \
    && ok "--install runs spm for each package" || bad "--install runs spm for each package"
first="$(head -n1 "$WORK/spm.log" 2>/dev/null)"
[ "$first" = "install beta-1.0-1-x86_64.spm.tar.xz" ] && ok "--install order is dependency first" \
    || bad "--install order is dependency first (first=$first)"

# Expired index (signed but past its expiry).
{ printf '{\n"schema":1,\n"channel":"stable",\n"generation":1,\n"expires":"2000-01-01T00:00:00Z",\n"generated":"2026-12-16T00:00:00Z",\n"packages":[\n'; entry aaa 1.0 "" aaa-1.0-1-x86_64.spm.tar.xz; footer; } > "$WORK/repo/index.json"; sign
expect_fail "expired index" "expired" aaa

# Rollback: a higher generation was already seen for this repository.
{ header; entry aaa 1.0 "" aaa-1.0-1-x86_64.spm.tar.xz; footer; } > "$WORK/repo/index.json"; sign
mkdir -p "$SPM_REPO_STATE_DIR"
printf '7\n' > "$SPM_REPO_STATE_DIR/$(printf '%s' "$(grep -v '^untrusted comment:' "$WORK/test.pub" | head -n1)" | sha256sum | cut -c1-16).generation"
expect_fail "rollback rejected" "possible rollback" aaa
rm -f "$SPM_REPO_STATE_DIR"/*.generation

# S3 argument construction and immutable-object identity, with an aws shim
# (no credentials, no network).
mkdir -p "$WORK/aws-bin" "$WORK/s3-local"
cp "$WORK/index.json.bak" "$WORK/s3-local/index.json"
cp "$WORK/index.json.sig.bak" "$WORK/s3-local/index.json.sig"
cat > "$WORK/aws-bin/aws" <<SHIM
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/aws.log"
case "\$1 \$2" in
    "s3api head-object") exit "\${FAKE_HEAD_EXISTS:-1}" ;;
    "s3api copy-object"|"s3 rm") exit 0 ;;
    "s3 cp")
        case "\$3" in
            s3://*index.json.sig) cp "$WORK/s3-local/index.json.sig" "\$4" ;;
            s3://*index.json) cp "$WORK/s3-local/index.json" "\$4" ;;
            s3://*packages/*) [ -n "\${FAKE_REMOTE_PKG:-}" ] && cp "\$FAKE_REMOTE_PKG" "\$4"; exit 0 ;;
            *) exit 0 ;;
        esac
        exit 0 ;;
esac
exit 0
SHIM
chmod 0755 "$WORK/aws-bin/aws"
: > "$WORK/aws.log"
PATH="$WORK/aws-bin:$PATH" bash "$PUBLISH" --packages "$WORK/pkgs" --out "$WORK/repo-prefix" \
    --key "$WORK/test.key" --pubkey "$WORK/test.pub" --s3 s3://testbucket/testprefix >/dev/null 2>&1 \
    && ok "publish accepts s3://bucket/prefix" || bad "publish accepts s3://bucket/prefix"
if grep -q -- "--bucket testbucket --key testprefix/packages/" "$WORK/aws.log" && \
   grep -q -- "--bucket testbucket --copy-source testbucket/testprefix/index.json.tmp --key testprefix/index.json" "$WORK/aws.log"; then
    ok "s3 prefix applied to bucket and keys separately"
else
    bad "s3 prefix applied to bucket and keys separately"
fi
printf 'garbage' > "$WORK/garbage.bin"
FAKE_HEAD_EXISTS=0 FAKE_REMOTE_PKG="$WORK/garbage.bin" PATH="$WORK/aws-bin:$PATH" \
    bash "$PUBLISH" --packages "$WORK/pkgs" --out "$WORK/repo-prefix" --key "$WORK/test.key" \
    --pubkey "$WORK/test.pub" --s3 s3://testbucket/testprefix > "$WORK/s3-mismatch.log" 2>&1 \
    && bad "existing s3 object with different content aborts" \
    || ok "existing s3 object with different content aborts"
grep -q "already exists in S3 with different content" "$WORK/s3-mismatch.log" \
    && ok "s3 mismatch error is explicit" || bad "s3 mismatch error is explicit"

printf '\nRepo tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
