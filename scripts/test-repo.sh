#!/bin/sh
# scripts/test-repo.sh -- tests for publish-repo.sh + fetch-repo.sh
#
# Uses a throwaway minisign keypair (a test-only signing shim is used when the
# real minisign binary is unavailable) and a local HTTP server. Covers schema 2
# publication gates, object-first/dual-bucket publication, fetch resolution,
# replay protection and planner handoff.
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
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL - %s%s\n' "$1" "${2:+: $2}"; }

command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not installed"; exit 0; }

# If real minisign is unavailable, install a self-consistent test shim. It is
# only ever used by this throwaway test repository.
if ! command -v minisign >/dev/null 2>&1; then
    mkdir -p "$WORK/fakebin"
    cat > "$WORK/fakebin/minisign" <<'SH'
#!/bin/sh
# Test-only minisign shim. Secret and public keys share one generated identity:
# signing refuses a mismatched secret/public key pair, and verification fails
# closed unless the signature's key identity matches the public key given with -p.
set -eu
cmd=""; key=""; msg=""; sig=""; pub=""
while [ $# -gt 0 ]; do
  case "$1" in
    -S) cmd=S; shift;;
    -V) cmd=V; shift;;
    -G) cmd=G; shift;;
    -W) shift;;
    -s) key="$2"; shift 2;;
    -m) msg="$2"; shift 2;;
    -x) sig="$2"; shift 2;;
    -p) pub="$2"; shift 2;;
    *) shift;;
  esac
done
key_tag() { grep -v -e '^untrusted comment:' -e '^$' "$1" | head -n1; }
case "$cmd" in
  G)
    if [ ! -f "$key" ] || [ ! -f "$pub" ]; then
      id="$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
      [ -n "$id" ] || id="$$$(date +%s)"
      printf 'untrusted comment: public key\nFAKEPUBKEY-%s\n' "$id" > "$pub"
      printf 'untrusted comment: secret key\nFAKESECRETKEY-%s\n' "$id" > "$key"
    fi
    ;;
  S)
    [ -f "$key" ] || exit 1
    secret_line="$(key_tag "$key")"
    case "$secret_line" in
      FAKESECRETKEY-*) id="${secret_line#FAKESECRETKEY-}" ;;
      *) exit 1 ;;
    esac
    if [ -n "$pub" ] && [ -f "$pub" ]; then
      [ "$(key_tag "$pub")" = "FAKEPUBKEY-$id" ] || exit 1
    fi
    h="$(sha256sum "$msg" | cut -d' ' -f1)"
    printf 'untrusted comment: fake signature\n%s:%s\n' "$h" "$id" > "$sig"
    ;;
  V)
    [ -f "$sig" ] && [ -f "$msg" ] && [ -f "$pub" ] || exit 1
    h="$(sha256sum "$msg" | cut -d' ' -f1)"
    line="$(grep -v '^untrusted comment:' "$sig" | head -n1)"
    sh="$(printf '%s' "$line" | cut -d: -f1)"
    sk="$(printf '%s' "$line" | cut -d: -f2)"
    pk="$(key_tag "$pub")"
    [ "$h" = "$sh" ] || exit 1
    [ "FAKEPUBKEY-$sk" = "$pk" ] || exit 1
    ;;
  *) exit 1;;
esac
SH
    chmod 0755 "$WORK/fakebin/minisign"
    PATH="$WORK/fakebin:$PATH"
    export PATH
fi

minisign -G -W -p "$WORK/test.pub" -s "$WORK/test.key" >/dev/null 2>&1 || {
    echo "FAIL: cannot generate throwaway minisign key"; exit 1;
}
sign() { minisign -S -s "$WORK/test.key" -p "$WORK/test.pub" -m "$1" -x "$1.sig" >/dev/null; }

# The fallback shim must bind signatures to the supplied public key and reject
# a mismatched secret/public key pair (like real minisign does).
if [ -x "$WORK/fakebin/minisign" ]; then
    minisign -G -W -p "$WORK/other.pub" -s "$WORK/other.key" >/dev/null 2>&1
    printf 'probe\n' > "$WORK/probe.txt"
    if minisign -S -s "$WORK/test.key" -p "$WORK/other.pub" -m "$WORK/probe.txt" -x "$WORK/probe.sig" >/dev/null 2>&1; then
        bad "fallback minisign shim rejects mismatched signing/public keys"
    else
        ok "fallback minisign shim rejects mismatched signing/public keys"
    fi
    sign "$WORK/probe.txt"
    if minisign -V -m "$WORK/probe.txt" -x "$WORK/probe.txt.sig" -p "$WORK/other.pub" >/dev/null 2>&1; then
        bad "fallback minisign shim rejects verification with an unrelated public key"
    else
        ok "fallback minisign shim rejects verification with an unrelated public key"
    fi
fi

cat > "$WORK/mkpkg.py" <<'PYEOF'
import sys, os, io, tarfile, lzma, hashlib, json

out, name, version, release, arch, base, deps_raw, pkgtype, generation = sys.argv[1:10]
manifest_text = sys.argv[10] if len(sys.argv) > 10 else ""
payload = {}
if pkgtype != "meta":
    content = os.environ.get("PAYLOAD_CONTENT", f"{name} {version}-{release}\n")
    payload[f"usr/bin/{name}"] = content
extra_payload = os.environ.get("EXTRA_PAYLOAD")
if extra_payload:
    payload.update(json.loads(extra_payload))
dirs = set()
for p in payload:
    parts = p.split('/')
    for i in range(1, len(parts)):
        dirs.add('/'.join(parts[:i]) + '/')
files_txt = "".join(p + "\n" for p in sorted(dirs | set(payload)))
omit_files = os.environ.get("OMIT_FILES_ENTRY", "")
if omit_files:
    files_txt = "".join(line for line in files_txt.splitlines(True)
                         if line.strip() != omit_files)
extra_files = os.environ.get("EXTRA_FILES_ENTRY", "")
if extra_files:
    files_txt += extra_files + "\n"
sha_txt = "".join(
    f"{hashlib.sha256(v.encode()).hexdigest()}  {p}\n" for p, v in sorted(payload.items()))
deps = [d for d in deps_raw.splitlines() if d.strip() != ""]
pkg_txt = f"name={name}\nversion={version}\nrelease={release}\narch={arch}\ndescription={name} fixture\n"
if pkgtype:
    pkg_txt += f"type={pkgtype}\n"
if generation:
    pkg_txt += f"generation={generation}\n"
if deps:
    pkg_txt += "dependencies=" + ",".join(deps) + "\n"
pkg_txt += f"base={base}\n"
depends_txt = "".join(d + "\n" for d in deps)
entries = [("./.META/package", pkg_txt), ("./.META/files", files_txt),
           ("./.META/depends", depends_txt), ("./.META/sha256", sha_txt)]
if manifest_text:
    if not manifest_text.endswith("\n"):
        manifest_text += "\n"
    entries.append(("./.META/manifest", manifest_text))
    entries.append(("./.META/manifest.sha256",
                    hashlib.sha256(manifest_text.encode()).hexdigest() + "  manifest\n"))
buf = io.BytesIO()
with lzma.open(buf, "wb", preset=6) as xz:
    with tarfile.open(fileobj=xz, mode="w") as tf:
        for n, c in entries:
            b = c.encode()
            ti = tarfile.TarInfo(n); ti.size = len(b); ti.mode = 0o644
            tf.addfile(ti, io.BytesIO(b))
        ti = tarfile.TarInfo("./x"); ti.type = tarfile.DIRTYPE; ti.mode = 0o755
        tf.addfile(ti)
        for d in sorted(dirs):
            ti = tarfile.TarInfo("./x/" + d.rstrip('/')); ti.type = tarfile.DIRTYPE; ti.mode = 0o755
            tf.addfile(ti)
        for p, v in sorted(payload.items()):
            b = v.encode()
            ti = tarfile.TarInfo("./x/" + p); ti.size = len(b); ti.mode = 0o755
            tf.addfile(ti, io.BytesIO(b))
with open(out, "wb") as f:
    f.write(buf.getvalue())
PYEOF
mkpkg() { python3 "$WORK/mkpkg.py" "$@"; }

make_gen1() {
    d="$1"; mkdir -p "$d"
    mkpkg "$d/beta-1.0-1-x86_64.spm.tar.xz" beta 1.0 1 x86_64 false "" package ""
    mkpkg "$d/alpha-1.0-1-x86_64.spm.tar.xz" alpha 1.0 1 x86_64 false "beta>=1.0-1" package ""
    mkpkg "$d/allpkg-1.0-1-all.spm.tar.xz" allpkg 1.0 1 all false "" package ""
    cat > "$d/sane.manifest" <<'EOF'
generation=1
arch=x86_64
member|alpha|1.0-1|shell-core|alpha fixture
member|allpkg|1.0-1|runtime|all fixture
EOF
    manifest_txt="$(cat "$d/sane.manifest")"
    sane_deps="$(printf '%s\n' 'allpkg=1.0-1' 'alpha=1.0-1' 'beta=1.0-1')"
    mkpkg "$d/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true \
        "$sane_deps" meta 1 "$manifest_txt"
}
make_gen2() {
    d="$1"; mkdir -p "$d"
    mkpkg "$d/beta-1.0-1-x86_64.spm.tar.xz" beta 1.0 1 x86_64 false "" package ""
    mkpkg "$d/alpha-2.0-1-x86_64.spm.tar.xz" alpha 2.0 1 x86_64 false "beta>=1.0-1" package ""
    mkpkg "$d/allpkg-1.0-1-all.spm.tar.xz" allpkg 1.0 1 all false "" package ""
    mkpkg "$d/extra-1.0-1-x86_64.spm.tar.xz" extra 1.0 1 x86_64 false "" package ""
    cat > "$d/sane.manifest" <<'EOF'
generation=2
arch=x86_64
member|alpha|2.0-1|shell-core|alpha fixture
member|allpkg|1.0-1|runtime|all fixture
EOF
    manifest_txt="$(cat "$d/sane.manifest")"
    sane_deps="$(printf '%s\n' 'allpkg=1.0-1' 'alpha=2.0-1' 'beta=1.0-1')"
    mkpkg "$d/sane-base-2-1-x86_64.spm.tar.xz" sane-base 2 1 x86_64 true \
        "$sane_deps" meta 2 "$manifest_txt"
}

GEN1="$WORK/gen1"; GEN2="$WORK/gen2"; GEN3="$WORK/gen3"
make_gen1 "$GEN1"
make_gen2 "$GEN2"
make_gen1 "$GEN3"
# gen3: a component changed without bumping sane-base generation.
PAYLOAD_CONTENT="beta changed content\n" \
    mkpkg "$GEN3/beta-1.0-1-x86_64.spm.tar.xz" beta 1.0 1 x86_64 false "" package ""

publish_dir() {
    pdir="$1"; outdir="$2"; shift 2
    bash "$PUBLISH" --packages "$pdir" --out "$outdir" --manifest "$pdir/sane.manifest" \
        --key "$WORK/test.key" --pubkey "$WORK/test.pub" "$@"
}

# -----------------------------------------------------------------------------
# 1. Publisher: schema 2 output and publication gates
# -----------------------------------------------------------------------------
if publish_dir "$GEN1" "$WORK/pub1" > "$WORK/pub1.out" 2>&1 && \
   grep -q '^"schema":2,$' "$WORK/pub1/index.json" && \
   grep -q '^"epoch":1,$' "$WORK/pub1/index.json" && \
   grep -q '^"generation":1,$' "$WORK/pub1/index.json" && \
   grep -q '^"sane_generation":1,$' "$WORK/pub1/index.json" && \
   grep -q '"name":"sane-base".*"type":"meta".*"depends":"allpkg=1.0-1,alpha=1.0-1,beta=1.0-1"' "$WORK/pub1/index.json" && \
   grep -q '"name":"alpha".*"depends":"beta>=1.0-1"' "$WORK/pub1/index.json"; then
    ok "publish emits schema 2 index with meta sane-base and versioned depends"
else
    bad "publish emits schema 2 index with meta sane-base and versioned depends: $(cat "$WORK/pub1.out")"
fi
cp "$WORK/pub1/index.json" "$WORK/index1.json"
cp "$WORK/pub1/index.json.sig" "$WORK/index1.json.sig"

# Component changed while sane-base generation stays 1 -> publish error.
publish_dir "$GEN1" "$WORK/pub3" >/dev/null 2>&1 || bad "baseline publish for gate test"
if publish_dir "$GEN3" "$WORK/pub3" > "$WORK/pub3.out" 2>&1; then
    bad "component change without sane-base bump is rejected"
else
    if grep -q 'without a sane-base generation bump' "$WORK/pub3.out"; then
        ok "component change without sane-base bump is rejected"
    else
        bad "component change without sane-base bump is rejected: $(cat "$WORK/pub3.out")"
    fi
fi

# Missing exact component -> publish error.
mkdir -p "$WORK/missingpkg"
cp "$GEN1"/allpkg-*.spm.tar.xz "$GEN1"/alpha-*.spm.tar.xz "$GEN1"/sane-base-*.spm.tar.xz "$GEN1/sane.manifest" "$WORK/missingpkg/"
if publish_dir "$WORK/missingpkg" "$WORK/pub-missing" > "$WORK/pub-missing.out" 2>&1; then
    bad "publish rejects sane-base closure with a missing component"
else
    if grep -q 'cannot be resolved' "$WORK/pub-missing.out"; then
        ok "publish rejects sane-base closure with a missing component"
    else
        bad "publish rejects sane-base closure with a missing component: $(cat "$WORK/pub-missing.out")"
    fi
fi

# Stale embedded manifest vs source manifest -> publish error.
cp "$GEN1/sane.manifest" "$WORK/stale.manifest"
printf '# drifted\n' >> "$WORK/stale.manifest"
if bash "$PUBLISH" --packages "$GEN1" --out "$WORK/pub-stale" --manifest "$WORK/stale.manifest" \
   --key "$WORK/test.key" --pubkey "$WORK/test.pub" > "$WORK/pub-stale.out" 2>&1; then
    bad "publish rejects stale sane-base generated metadata"
else
    if grep -q 'stale relative to' "$WORK/pub-stale.out"; then
        ok "publish rejects stale sane-base generated metadata"
    else
        bad "publish rejects stale sane-base generated metadata: $(cat "$WORK/pub-stale.out")"
    fi
fi

# Duplicate package names -> publish error.
mkdir -p "$WORK/dups"
cp "$GEN1"/*.spm.tar.xz "$GEN1/sane.manifest" "$WORK/dups/"
PAYLOAD_CONTENT="other\n" mkpkg "$WORK/dups/beta-2.0-1-x86_64.spm.tar.xz" beta 2.0 1 x86_64 false "" package ""
if publish_dir "$WORK/dups" "$WORK/pub-dups" > "$WORK/pub-dups.out" 2>&1; then
    bad "publish rejects duplicate package names"
else
    if grep -q 'duplicate package names' "$WORK/pub-dups.out"; then
        ok "publish rejects duplicate package names"
    else
        bad "publish rejects duplicate package names: $(cat "$WORK/pub-dups.out")"
    fi
fi

# Explicit reuse of an index generation -> publish error.
if publish_dir "$GEN1" "$WORK/pub1" --generation 1 > "$WORK/pub-reuse.out" 2>&1; then
    bad "publish rejects reusing an index generation"
else
    if grep -q 'same generation may not be reused' "$WORK/pub-reuse.out"; then
        ok "publish rejects reusing an index generation"
    else
        bad "publish rejects reusing an index generation: $(cat "$WORK/pub-reuse.out")"
    fi
fi

# New sane-base generation bumps index epoch and generation together.
if publish_dir "$GEN2" "$WORK/pub1" > "$WORK/pub2.out" 2>&1 && \
   grep -q '^"epoch":2,$' "$WORK/pub1/index.json" && \
   grep -q '^"generation":2,$' "$WORK/pub1/index.json" && \
   grep -q '^"sane_generation":2,$' "$WORK/pub1/index.json"; then
    ok "new sane-base generation advances index epoch/generation pairing"
else
    bad "new sane-base generation advances index epoch/generation pairing: $(cat "$WORK/pub2.out")"
fi
cp "$WORK/pub1/index.json" "$WORK/index2.json"
cp "$WORK/pub1/index.json.sig" "$WORK/index2.json.sig"

# -----------------------------------------------------------------------------
# 2. Serve gen1 and exercise fetch + schema 2 replay protection
# -----------------------------------------------------------------------------
WWW="$WORK/www"
mkdir -p "$WWW"
cp -a "$WORK/pub1/packages" "$WWW/packages"
cp "$WORK/index1.json" "$WWW/index.json"
cp "$WORK/index1.json.sig" "$WWW/index.json.sig"
# pub1/packages now contains gen2 objects too; use gen1 archive copies for exact gen1.
rm -rf "$WWW/packages"; cp -a "$GEN1" "$WWW/packages"
cp "$WORK/index1.json" "$WWW/index.json"
cp "$WORK/index1.json.sig" "$WWW/index.json.sig"

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
(cd "$WWW" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID=$!
i=0
while [ $i -lt 30 ]; do
    curl -fsS "http://127.0.0.1:$PORT/index.json" >/dev/null 2>&1 && break
    i=$((i + 1)); sleep 0.2
done
URL="http://127.0.0.1:$PORT"

out="$(sh "$FETCH" -r "$URL/" -d "$WORK/dl" -k "$WORK/test.pub" --insecure alpha 2>&1)"
rc=$?
if [ $rc -eq 0 ] && [ -f "$WORK/dl/alpha-1.0-1-x86_64.spm.tar.xz" ] && [ -f "$WORK/dl/beta-1.0-1-x86_64.spm.tar.xz" ] && \
   [ ! -f "$WORK/dl/allpkg-1.0-1-all.spm.tar.xz" ]; then
    ok "fetch resolves dependencies and downloads only the requested closure"
else
    bad "fetch resolves dependencies and downloads only the requested closure (rc=$rc) $out"
fi
first="$(printf '%s\n' "$out" | grep -oE '(alpha|beta) ' | head -n1)"
[ "$first" = "beta " ] && ok "dependency resolved before dependent" \
    || bad "dependency resolved before dependent (first=$first)"
STATE_KEY="$(printf '%s' "$(grep -v -e '^untrusted comment:' -e '^$' "$WORK/test.pub" | head -n1)" | sha256sum | cut -c1-16)"
if grep -qx 'epoch=1' "$SPM_REPO_STATE_DIR/$STATE_KEY.state" && \
   grep -qx 'generation=1' "$SPM_REPO_STATE_DIR/$STATE_KEY.state" && \
   grep -qx 'sane_generation=1' "$SPM_REPO_STATE_DIR/$STATE_KEY.state"; then
    ok "fetch state records schema 2 epoch/generation/sane_generation"
else
    bad "fetch state records schema 2 epoch/generation/sane_generation"
fi

# Multi-mirror fallback: unreachable first mirror falls through to the second.
out="$(sh "$FETCH" -r http://127.0.0.1:1 -r "$URL" -d "$WORK/dl-mm" -k "$WORK/test.pub" --insecure alpha 2>&1)"
rc=$?
if [ $rc -eq 0 ] && [ -f "$WORK/dl-mm/beta-1.0-1-x86_64.spm.tar.xz" ]; then
    ok "falls back to the next mirror"
else
    bad "falls back to the next mirror (rc=$rc) $out"
fi

# Package failover: first mirror serves the index but 404s the tarball.
mkdir -p "$WORK/www-partial/packages"
cp "$WORK/index1.json" "$WORK/index1.json.sig" "$WORK/www-partial/"
PORT2=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
(cd "$WORK/www-partial" && exec python3 -m http.server "$PORT2" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID2=$!
i=0
while [ $i -lt 30 ]; do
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

# Update the served repository to generation 2 and fetch again.
cp "$WORK/index2.json" "$WWW/index.json"
cp "$WORK/index2.json.sig" "$WWW/index.json.sig"
rm -rf "$WWW/packages"; cp -a "$GEN2" "$WWW/packages"
out="$(sh "$FETCH" -r "$URL" -d "$WORK/dl2" -k "$WORK/test.pub" --insecure alpha 2>&1)"
rc=$?
if [ $rc -eq 0 ] && [ -f "$WORK/dl2/alpha-2.0-1-x86_64.spm.tar.xz" ] && \
   grep -qx 'epoch=2' "$SPM_REPO_STATE_DIR/$STATE_KEY.state" && \
   grep -qx 'generation=2' "$SPM_REPO_STATE_DIR/$STATE_KEY.state" && \
   grep -qx 'sane_generation=2' "$SPM_REPO_STATE_DIR/$STATE_KEY.state"; then
    ok "fetch accepts a newer generation and updates replay state"
else
    bad "fetch accepts a newer generation and updates replay state (rc=$rc) $out"
fi

# Replay of the older signed index is rejected.
cp "$WORK/index1.json" "$WWW/index.json"
cp "$WORK/index1.json.sig" "$WWW/index.json.sig"
out="$(sh "$FETCH" -r "$URL" -d "$WORK/dl-old" -k "$WORK/test.pub" --insecure alpha 2>&1)"
rc=$?
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'possible rollback'; then
    ok "replay of an older index is rejected"
else
    bad "replay of an older index is rejected (rc=$rc) $out"
fi

# Same epoch/generation pair with different bytes is rejected.
cp "$WORK/index2.json" "$WWW/index.json"
sed -i 's/^"generated":".*",$/"generated":"2099-12-31T23:59:59Z",/' "$WWW/index.json"
sign "$WWW/index.json"
out="$(sh "$FETCH" -r "$URL" -d "$WORK/dl-reuse" -k "$WORK/test.pub" --insecure alpha 2>&1)"
rc=$?
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'already seen with different'; then
    ok "same index generation with different content is rejected"
else
    bad "same index generation with different content is rejected (rc=$rc) $out"
fi
cp "$WORK/index2.json" "$WWW/index.json"
cp "$WORK/index2.json.sig" "$WWW/index.json.sig"

# Legacy integer generation floor still rejects rollback.
mkdir -p "$WORK/state-legacy"
printf '7\n' > "$WORK/state-legacy/$STATE_KEY.generation"
out="$(SPM_REPO_STATE_DIR="$WORK/state-legacy" sh "$FETCH" -r "$URL" -d "$WORK/dl-legacy" -k "$WORK/test.pub" --insecure alpha 2>&1)"
rc=$?
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'possible rollback'; then
    ok "legacy generation floor rejects rollback"
else
    bad "legacy generation floor rejects rollback (rc=$rc) $out"
fi

# -----------------------------------------------------------------------------
# 3. Fetch negative validation cases with signed schema 2 fixtures
# -----------------------------------------------------------------------------
header() {
    printf '{\n"schema":2,\n"channel":"stable",\n"epoch":1,\n"generation":10,\n"sane_generation":1,\n"expires":"2099-01-01T00:00:00Z",\n"generated":"2026-12-16T00:00:00Z",\n"packages":[\n'
}
footer() { printf ']\n}\n'; }
entry() { # name version depends file [epoch] [arch] [base] [type] [sha]
    e=${5:-0}; a=${6:-x86_64}; b=${7:-false}; t=${8:-package}; s=${9:-0000000000000000000000000000000000000000000000000000000000000000}
    printf '{"name":"%s","version":"%s","release":"1","epoch":"%s","arch":"%s","base":"%s","type":"%s","depends":"%s","sha256":"%s","file":"packages/%s"}\n' \
        "$1" "$2" "$e" "$a" "$b" "$t" "$3" "$s" "$4"
}
NEG_COUNT=0
expect_fail() {
    label=$1 pattern=$2; shift 2
    NEG_COUNT=$((NEG_COUNT + 1))
    out="$(SPM_REPO_STATE_DIR="$WORK/state-neg-$NEG_COUNT" sh "$FETCH" -r "$URL" -d "$WORK/dl-neg" -k "$WORK/test.pub" --insecure "$@" 2>&1)"
    rc=$?
    if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q "$pattern"; then
        ok "$label fails closed"
    else
        bad "$label fails closed (rc=$rc) $out"
    fi
}

cp "$WORK/index2.json" "$WORK/www-index2.bak"
cp "$WORK/index2.json.sig" "$WORK/www-index2.sig.bak"

# Tampered index (signature no longer matches).
printf ' ' >> "$WWW/index.json"
expect_fail "tampered index" "signature verification FAILED" alpha
cp "$WORK/index2.json" "$WWW/index.json"

# Tampered package payload.
printf 'x' >> "$WWW/packages/beta-1.0-1-x86_64.spm.tar.xz"
expect_fail "tampered package" "SHA-256 mismatch" alpha
cp "$GEN2/beta-1.0-1-x86_64.spm.tar.xz" "$WWW/packages/"

# Missing dependency.
{ header; entry aaa 1.0 ghost aaa-1.0-1-x86_64.spm.tar.xz; footer; } > "$WWW/index.json"; sign "$WWW/index.json"
expect_fail "missing dependency" "missing dependency" aaa

# Circular dependency.
{ header; entry aaa 1.0 bbb aaa-1.0-1-x86_64.spm.tar.xz | sed 's/}$/},/'; entry bbb 1.0 aaa bbb-1.0-1-x86_64.spm.tar.xz; footer; } > "$WWW/index.json"; sign "$WWW/index.json"
expect_fail "circular dependency" "circular dependency" aaa

# Duplicate name / version conflict.
{ header; entry aaa 1.0 "" aaa-1.0-1-x86_64.spm.tar.xz | sed 's/}$/},/'; entry aaa 2.0 "" aaa-2.0-1-x86_64.spm.tar.xz; footer; } > "$WWW/index.json"; sign "$WWW/index.json"
expect_fail "duplicate package name" "version conflict" aaa

# Malformed index (signed but incomplete).
printf '{\n"schema":2,\n"packages":[\n]\n}\n' > "$WWW/index.json"; sign "$WWW/index.json"
expect_fail "malformed index" "incomplete index document" aaa

# Channel mismatch.
{ printf '{\n"schema":2,\n"channel":"testing",\n"epoch":1,\n"generation":10,\n"sane_generation":1,\n"expires":"2099-01-01T00:00:00Z",\n"generated":"2026-12-16T00:00:00Z",\n"packages":[\n'; entry aaa 1.0 "" aaa-1.0-1-x86_64.spm.tar.xz; footer; } > "$WWW/index.json"; sign "$WWW/index.json"
expect_fail "channel mismatch" "does not match expected" aaa

# Expired index.
{ printf '{\n"schema":2,\n"channel":"stable",\n"epoch":1,\n"generation":10,\n"sane_generation":1,\n"expires":"2000-01-01T00:00:00Z",\n"generated":"2026-12-16T00:00:00Z",\n"packages":[\n'; entry aaa 1.0 "" aaa-1.0-1-x86_64.spm.tar.xz; footer; } > "$WWW/index.json"; sign "$WWW/index.json"
expect_fail "expired index" "expired" aaa

cp "$WORK/index2.json" "$WWW/index.json"
cp "$WORK/index2.json.sig" "$WWW/index.json.sig"

# Cleartext http refused unless --insecure.
out="$(sh "$FETCH" -r "$URL" -d "$WORK/dl-http" -k "$WORK/test.pub" alpha 2>&1)"; rc=$?
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q "refusing plain http"; then
    ok "plain http refused without --insecure"
else
    bad "plain http refused without --insecure (rc=$rc) $out"
fi

# -----------------------------------------------------------------------------
# 4. --install path: per-package for ordinary packages, planner for sane-base
# -----------------------------------------------------------------------------
mkdir -p "$WORK/bin"
cat > "$WORK/bin/spm" <<SHIM
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/spm.log"
SHIM
chmod 0755 "$WORK/bin/spm"
: > "$WORK/spm.log"
PATH="$WORK/bin:$PATH" SPM_REPO_STATE_DIR="$WORK/state-inst" \
    sh "$FETCH" -r "$URL" -k "$WORK/test.pub" --insecure --install alpha >/dev/null 2>&1 \
    && ok "--install runs spm for ordinary packages" || bad "--install runs spm for ordinary packages"
first="$(head -n1 "$WORK/spm.log" 2>/dev/null | awk '{print $1 " " $NF}')"
case "$first" in
    install\ *beta-1.0-1-x86_64.spm.tar.xz) ok "--install order is dependency first" ;;
    *) bad "--install order is dependency first (first=$first)" ;;
esac
: > "$WORK/spm.log"
PATH="$WORK/bin:$PATH" SPM_REPO_STATE_DIR="$WORK/state-inst-sb" \
    sh "$FETCH" -r "$URL" -k "$WORK/test.pub" --insecure --install sane-base >/dev/null 2>&1 \
    && ok "--install of sane-base uses the planner" || bad "--install of sane-base uses the planner"
if [ "$(wc -l < "$WORK/spm.log")" -eq 2 ] && \
   head -n1 "$WORK/spm.log" | grep -qx 'upgrade --resume' && \
   sed -n '2p' "$WORK/spm.log" | grep -q '^upgrade --index ' && \
   sed -n '2p' "$WORK/spm.log" | grep -q 'sane-base-2-1-x86_64.spm.tar.xz' && \
   sed -n '2p' "$WORK/spm.log" | grep -q 'alpha-2.0-1-x86_64.spm.tar.xz' && \
   ! grep -q '^install ' "$WORK/spm.log"; then
    ok "--install resumes any saved plan before passing the verified closure to spm upgrade"
else
    bad "--install resumes any saved plan before passing the verified closure to spm upgrade: $(cat "$WORK/spm.log")"
fi

# Extra requested packages outside the sane-base closure are separated from the
# planner input and installed afterwards, in dependency order.
: > "$WORK/spm.log"
PATH="$WORK/bin:$PATH" SPM_REPO_STATE_DIR="$WORK/state-inst-split" \
    sh "$FETCH" -r "$URL" -k "$WORK/test.pub" --insecure --install sane-base extra >/dev/null 2>&1 \
    && ok "--install sane-base extra runs both planner and per-package path" \
    || bad "--install sane-base extra runs both planner and per-package path"
upgrade_line="$(grep '^upgrade --index ' "$WORK/spm.log" | head -n1)"
if [ -n "$upgrade_line" ] && \
   printf '%s\n' "$upgrade_line" | grep -q 'sane-base-2-1' && \
   printf '%s\n' "$upgrade_line" | grep -q 'alpha-2.0-1' && \
   ! printf '%s\n' "$upgrade_line" | grep -q 'extra-1.0-1'; then
    ok "--install hands only the sane-base closure to spm upgrade"
else
    bad "--install hands only the sane-base closure to spm upgrade: $upgrade_line"
fi
upgrade_ln="$(grep -n '^upgrade --index ' "$WORK/spm.log" | head -n1 | cut -d: -f1)"
extra_ln="$(grep -n '^install .*extra-1.0-1-x86_64.spm.tar.xz' "$WORK/spm.log" | head -n1 | cut -d: -f1)"
if [ -n "$upgrade_ln" ] && [ -n "$extra_ln" ] && [ "$extra_ln" -gt "$upgrade_ln" ]; then
    ok "--install installs extra requested packages after the generation upgrade"
else
    bad "--install installs extra requested packages after the generation upgrade" \
        "upgrade_ln=$upgrade_ln extra_ln=$extra_ln log=$(cat "$WORK/spm.log")"
fi

# -----------------------------------------------------------------------------
# 5. S3 publication: repeatable targets, objects before index, immutability
# -----------------------------------------------------------------------------
mkdir -p "$WORK/aws-bin" "$WORK/s3-local" "$WORK/s3-locks"
cat > "$WORK/aws-bin/aws" <<SHIM
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/aws.log"
case "\$1 \$2" in
    "s3api put-object")
        bucket=""; key=""; body=""; if_none=""
        shift 2
        while [ "\$#" -gt 0 ]; do
            case "\$1" in
                --bucket) bucket="\$2"; shift 2 ;;
                --key) key="\$2"; shift 2 ;;
                --body) body="\$2"; shift 2 ;;
                --if-none-match) if_none="\$2"; shift 2 ;;
                --query|--output) shift 2 ;;
                *) shift ;;
            esac
        done
        mkdir -p "$WORK/s3-locks"
        safe_key="\$(printf '%s' "\$bucket/\$key" | tr '/' '_')"
        lock_path="$WORK/s3-locks/\$safe_key"
        if [ -e "\$lock_path" ] && [ "\$if_none" = "*" ]; then
            printf 'An error occurred (PreconditionFailed) when calling the PutObject operation: At least one of the pre-conditions you specified did not hold\n' >&2
            exit 254
        fi
        cp "\$body" "\$lock_path" || exit 1
        etag="\$(sha256sum "\$lock_path" | cut -d' ' -f1)"
        printf '"%s"\n' "\$etag"
        exit 0 ;;
    "s3api delete-object")
        bucket=""; key=""; if_match=""
        shift 2
        while [ "\$#" -gt 0 ]; do
            case "\$1" in
                --bucket) bucket="\$2"; shift 2 ;;
                --key) key="\$2"; shift 2 ;;
                --if-match) if_match="\$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        safe_key="\$(printf '%s' "\$bucket/\$key" | tr '/' '_')"
        lock_path="$WORK/s3-locks/\$safe_key"
        [ -e "\$lock_path" ] || exit 0
        if [ -n "\$if_match" ]; then
            etag="\$(sha256sum "\$lock_path" | cut -d' ' -f1)"
            if [ "\$if_match" != "\\"\$etag\\"" ] && [ "\$if_match" != "\$etag" ]; then
                printf 'PreconditionFailed\n' >&2
                exit 254
            fi
        fi
        rm -f "\$lock_path"
        exit 0 ;;
    "s3api head-object")
        if [ "\${FAKE_HEAD_EXISTS:-1}" = "0" ]; then exit 0; fi
        if [ -n "\${FAKE_HEAD_ERROR:-}" ]; then
            printf '%s\n' "\$FAKE_HEAD_ERROR" >&2
            exit 255
        fi
        printf 'An error occurred (404) when calling the HeadObject operation: Not Found\n' >&2
        exit 254 ;;
    "s3api copy-object")
        if [ -n "\${FAKE_COPY_FAIL:-}" ]; then
            printf 'copy-object failed\\n' >&2
            exit 1
        fi
        if [ -f "$WORK/s3-local/index.json.tmp" ]; then
            cp "$WORK/s3-local/index.json.tmp" "$WORK/s3-local/index.json"
        fi
        exit 0 ;;
    "s3 rm") exit 0 ;;
    "s3 cp")
        src="\$3"; dst="\$4"
        case "\$src" in
            s3://*index.json.sig)
                if [ -n "\${FAKE_PREV_ERROR:-}" ]; then
                    printf 'AccessDenied\\n' >&2
                    exit 1
                fi
                if [ -f "$WORK/s3-local/index.json.sig" ]; then
                    cp "$WORK/s3-local/index.json.sig" "\$dst"; exit 0
                fi
                printf 'download failed: NoSuchKey\\n' >&2
                exit 1 ;;
            s3://*index.json)
                if [ -n "\${FAKE_PREV_ERROR:-}" ]; then
                    printf 'AccessDenied\\n' >&2
                    exit 1
                fi
                if [ -f "$WORK/s3-local/index.json" ]; then
                    cp "$WORK/s3-local/index.json" "\$dst"; exit 0
                fi
                printf 'download failed: NoSuchKey\\n' >&2
                exit 1 ;;
            s3://*packages/*)
                if [ -n "\${FAKE_REMOTE_PKG:-}" ]; then cp "\$FAKE_REMOTE_PKG" "\$dst"; fi
                exit 0 ;;
        esac
        if [ -n "\${FAKE_UPLOAD_FAIL:-}" ]; then
            printf 'upload failed\\n' >&2
            exit 1
        fi
        case "\$dst" in
            *index.json.tmp) cp "\$src" "$WORK/s3-local/index.json.tmp"; exit 0 ;;
            *index.json.sig) cp "\$src" "$WORK/s3-local/index.json.sig"; exit 0 ;;
            *packages/*) exit 0 ;;
        esac
        exit 0 ;;
esac
exit 0
SHIM
chmod 0755 "$WORK/aws-bin/aws"
: > "$WORK/aws.log"
# A non-404 head-object failure (permission/transient error) must stop
# publication instead of treating the immutable object as absent.
if FAKE_HEAD_ERROR="An error occurred (AccessDenied) when calling the HeadObject operation: Access Denied" \
   PATH="$WORK/aws-bin:$PATH" publish_dir "$GEN1" "$WORK/pub-head-error" \
   --s3 s3://testbucket1/testprefix1 > "$WORK/head-error.out" 2>&1; then
    bad "a non-404 head-object failure stops publication"
else
    if grep -q "cannot check existing S3 object.*(exit 255)" "$WORK/head-error.out"; then
        ok "a non-404 head-object failure stops publication and reports its exit status"
    else
        bad "a non-404 head-object failure stops publication and reports its exit status: $(cat "$WORK/head-error.out")"
    fi
fi
: > "$WORK/aws.log"
PATH="$WORK/aws-bin:$PATH" publish_dir "$GEN1" "$WORK/pub-s3" \
    --s3 s3://testbucket2/testprefix2 --s3 s3://testbucket1/testprefix1 \
    > "$WORK/s3.out" 2>&1 && ok "publish accepts repeatable s3://bucket/prefix targets" \
    || bad "publish accepts repeatable s3://bucket/prefix targets: $(cat "$WORK/s3.out")"
if grep -q -- "--bucket testbucket1 --key testprefix1/packages/" "$WORK/aws.log" && \
   grep -q -- "--bucket testbucket2 --key testprefix2/packages/" "$WORK/aws.log" && \
   grep -q -- "--bucket testbucket1 --copy-source testbucket1/testprefix1/index.json.tmp --key testprefix1/index.json" "$WORK/aws.log" && \
   grep -q -- "--bucket testbucket2 --copy-source testbucket2/testprefix2/index.json.tmp --key testprefix2/index.json" "$WORK/aws.log"; then
    ok "s3 prefix applied to both buckets and keys separately"
else
    bad "s3 prefix applied to both buckets and keys separately: $(cat "$WORK/aws.log")"
fi
# Every package upload line must precede the first index switch line.
if awk '
    /s3 cp .*s3:\/\/.*\/packages\// { if (index_seen) { bad=1 } }
    /s3api copy-object|s3 cp .*index\.json\.tmp/ { index_seen=1 }
    END { exit bad ? 1 : 0 }
' "$WORK/aws.log"; then
    ok "s3 publication uploads package objects before switching the signed index"
else
    bad "s3 publication uploads package objects before switching the signed index"
fi
# S3 conditional-create locks were requested in reverse caller order; they
# must still be acquired in sorted target order and released after success.
lock_order="$(grep 's3api put-object' "$WORK/aws.log" | \
    sed -n 's/.*--bucket \([^ ]*\) --key \([^ ]*\).*/\1\/\2/p')"
expected_lock_order="$(printf '%s\n' 'testbucket1/testprefix1/.sane-publish.lock' 'testbucket2/testprefix2/.sane-publish.lock')"
if [ -z "$(find "$WORK/s3-locks" -type f 2>/dev/null)" ] && \
   [ "$lock_order" = "$expected_lock_order" ] && \
   grep -q -- "s3api delete-object --bucket testbucket1 --key testprefix1/.sane-publish.lock" "$WORK/aws.log" && \
   grep -q -- "s3api delete-object --bucket testbucket2 --key testprefix2/.sane-publish.lock" "$WORK/aws.log"; then
    ok "publisher acquires conditional S3 publication locks in sorted order and releases them"
else
    bad "publisher acquires conditional S3 publication locks in sorted order and releases them" \
        "order=$(printf '%s' "$lock_order" | tr '\n' ' ') log=$(cat "$WORK/aws.log")"
fi

# A lock held by another publisher blocks publication after the timeout.
printf 'other-publisher\n' > "$WORK/s3-locks/testbucket1_testprefix1_.sane-publish.lock"
if SANE_PUBLISH_LOCK_TIMEOUT=1 SANE_PUBLISH_LOCK_POLL=1 PATH="$WORK/aws-bin:$PATH" \
   publish_dir "$GEN1" "$WORK/pub-remote-lock" --s3 s3://testbucket1/testprefix1 \
   > "$WORK/remote-lock.out" 2>&1; then
    bad "publisher waits for and times out on a held S3 lock"
else
    if grep -q "timed out waiting for remote publication lock" "$WORK/remote-lock.out" && \
       [ ! -f "$WORK/pub-remote-lock/index.json" ]; then
        ok "publisher waits for and times out on a held S3 lock"
    else
        bad "publisher waits for and times out on a held S3 lock: $(cat "$WORK/remote-lock.out")"
    fi
fi
rm -f "$WORK/s3-locks/testbucket1_testprefix1_.sane-publish.lock"

printf 'garbage' > "$WORK/garbage.bin"
if FAKE_HEAD_EXISTS=0 FAKE_REMOTE_PKG="$WORK/garbage.bin" PATH="$WORK/aws-bin:$PATH" \
   publish_dir "$GEN1" "$WORK/pub-s3-mismatch" --s3 s3://testbucket1/testprefix1 \
   > "$WORK/s3-mismatch.log" 2>&1; then
    bad "existing s3 object with different content aborts"
else
    if grep -q "already exists in S3 with different content" "$WORK/s3-mismatch.log"; then
        ok "existing s3 object with different content aborts"
    else
        bad "existing s3 object with different content aborts: $(cat "$WORK/s3-mismatch.log")"
    fi
fi

# A failed index-switch upload leaves neither publisher state nor a local
# index floor: the next run can republish the same generation explicitly.
: > "$WORK/aws.log"
if FAKE_COPY_FAIL=1 PATH="$WORK/aws-bin:$PATH" publish_dir "$GEN1" "$WORK/pub-fail" \
   --s3 s3://testbucket1/testprefix1 --generation 2 > "$WORK/s3-fail.log" 2>&1; then
    bad "failed s3 index switch aborts publication"
else
    if [ ! -f "$WORK/pub-fail/.publish-state" ] && \
       [ ! -f "$WORK/pub-fail/index.json" ] && \
       [ ! -f "$WORK/pub-fail/index.json.sig" ]; then
        ok "failed s3 publication records no state and does not advance the local index"
    else
        bad "failed s3 publication records no state and does not advance the local index" \
            "state=$(ls -la "$WORK/pub-fail" 2>/dev/null)"
    fi
fi
: > "$WORK/aws.log"
if PATH="$WORK/aws-bin:$PATH" publish_dir "$GEN1" "$WORK/pub-fail" \
   --s3 s3://testbucket1/testprefix1 --generation 2 > "$WORK/s3-retry.log" 2>&1 && \
   grep -q '^"generation":2,$' "$WORK/pub-fail/index.json"; then
    ok "publication can be retried with the same generation after a failed index switch"
else
    bad "publication can be retried with the same generation after a failed index switch: $(cat "$WORK/s3-retry.log")"
fi

# A previous-index read failure other than NoSuchKey must stop publication.
rm -rf "$WORK/pub-fc"
if FAKE_PREV_ERROR=1 PATH="$WORK/aws-bin:$PATH" publish_dir "$GEN1" "$WORK/pub-fc" \
   --s3 s3://testbucket1/testprefix1 > "$WORK/s3-fc.log" 2>&1; then
    bad "transient previous-index read failure stops publication"
else
    if grep -q "cannot read previous index" "$WORK/s3-fc.log"; then
        ok "transient previous-index read failure stops publication"
    else
        bad "transient previous-index read failure stops publication: $(cat "$WORK/s3-fc.log")"
    fi
fi

# A malformed downloaded previous index stops publication instead of being
# silently treated as an empty repository (floor zero). Place a malformed
# index.json in the local output directory so the publisher reads it as the
# previous index.
rm -rf "$WORK/pub-malformed"
mkdir -p "$WORK/pub-malformed"
printf 'not a json index\n' > "$WORK/pub-malformed/index.json"
out="$(publish_dir "$GEN1" "$WORK/pub-malformed" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE "malformed or incomplete|unknown or missing schema"; then
    ok "malformed previous index stops publication"
else
    bad "malformed previous index stops publication" "rc=$rc out=$out"
fi

# Restored publisher state enforces the schema-2 epoch floor even when the
# live index.json is missing from the output directory.
rm -f "$WORK/pub1/index.json"
out="$(bash "$PUBLISH" --packages "$GEN2" --out "$WORK/pub1" --manifest "$GEN2/sane.manifest" \
    --key "$WORK/test.key" --pubkey "$WORK/test.pub" --epoch 1 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q 'index epoch/generation pair must increase monotonically'; then
    ok "restored publisher state keeps the epoch floor without a live index"
else
    bad "restored publisher state keeps the epoch floor without a live index" "rc=$rc out=$out"
fi

# Payload ownership conflicts between closure members are rejected pre-signing.
mkdir -p "$WORK/ownconf"
cp "$GEN1/allpkg-1.0-1-all.spm.tar.xz" "$GEN1/sane-base-1-1-x86_64.spm.tar.xz" \
   "$GEN1/sane.manifest" "$WORK/ownconf/"
EXTRA_PAYLOAD='{"usr/bin/shared":"alpha copy\n"}' \
    mkpkg "$WORK/ownconf/alpha-1.0-1-x86_64.spm.tar.xz" alpha 1.0 1 x86_64 false "beta>=1.0-1" package ""
EXTRA_PAYLOAD='{"usr/bin/shared":"beta copy\n"}' \
    mkpkg "$WORK/ownconf/beta-1.0-1-x86_64.spm.tar.xz" beta 1.0 1 x86_64 false "" package ""
out="$(publish_dir "$WORK/ownconf" "$WORK/pub-ownconf" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q 'file ownership conflict'; then
    ok "publish rejects closure members claiming the same path"
else
    bad "publish rejects closure members claiming the same path" "rc=$rc out=$out"
fi

# File-versus-directory conflicts between closure members are rejected even
# when directory entries are implicit in the non-directory paths.
mkdir -p "$WORK/fdconf"
EXTRA_PAYLOAD='{"usr/share/node":"node file\n"}' \
    mkpkg "$WORK/fdconf/alpha-1.0-1-x86_64.spm.tar.xz" alpha 1.0 1 x86_64 false "beta>=1.0-1" package ""
EXTRA_PAYLOAD='{"usr/share/node/item":"child file\n"}' \
    mkpkg "$WORK/fdconf/beta-1.0-1-x86_64.spm.tar.xz" beta 1.0 1 x86_64 false "" package ""
cat > "$WORK/fdconf/sane.manifest" <<'EOF'
generation=1
arch=x86_64
member|alpha|1.0-1|shell-core|alpha fixture
member|beta|1.0-1|shell-core|beta fixture
EOF
fd_sane_deps="$(printf '%s\n' 'alpha=1.0-1' 'beta=1.0-1')"
mkpkg "$WORK/fdconf/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true \
    "$fd_sane_deps" meta 1 "$(cat "$WORK/fdconf/sane.manifest")"
out="$(publish_dir "$WORK/fdconf" "$WORK/pub-fdconf" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q 'file/directory conflict'; then
    ok "publish rejects file-versus-directory conflicts between closure members"
else
    bad "publish rejects file-versus-directory conflicts between closure members" "rc=$rc out=$out"
fi

# Existing local package objects with the same path but different bytes are
# rejected before any local object is overwritten or the index changes.
mkdir -p "$WORK/pub-local-conflict/packages"
printf 'old-local-object-bytes' > "$WORK/pub-local-conflict/packages/beta-1.0-1-x86_64.spm.tar.xz"
out="$(publish_dir "$GEN1" "$WORK/pub-local-conflict" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q 'already exists in .* with different content' && \
   [ "$(cat "$WORK/pub-local-conflict/packages/beta-1.0-1-x86_64.spm.tar.xz")" = "old-local-object-bytes" ] && \
   [ ! -f "$WORK/pub-local-conflict/index.json" ]; then
    ok "publish rejects a differing existing local package object before copying any object"
else
    bad "publish rejects a differing existing local package object before copying any object" "rc=$rc out=$out"
fi

# A missing or symlinked sane-base source manifest must stop publication rather
# than silently skipping the stale-source comparison.
if publish_dir "$GEN1" "$WORK/pub-nomanifest" --manifest "$WORK/does-not-exist.manifest" \
   > "$WORK/pub-nomanifest.out" 2>&1; then
    bad "publish requires a regular sane-base source manifest"
else
    if grep -q "sane-base source manifest missing or not a regular file" "$WORK/pub-nomanifest.out"; then
        ok "publish requires a regular sane-base source manifest"
    else
        bad "publish requires a regular sane-base source manifest: $(cat "$WORK/pub-nomanifest.out")"
    fi
fi

# Package epochs/releases accept canonical unsigned values up to 20 digits,
# matching spm-resolve (header replay counters remain limited to 18).
mkdir -p "$WORK/longrel"
mkpkg "$WORK/longrel/longrel-1.0-1000000000000000000-x86_64.spm.tar.xz" \
    longrel 1.0 1000000000000000000 x86_64 false "" package ""
cat > "$WORK/longrel/sane.manifest" <<'EOF'
generation=1
arch=x86_64
member|longrel|1.0-1000000000000000000|runtime|long release fixture
EOF
long_deps="$(printf '%s\n' 'longrel=1.0-1000000000000000000')"
mkpkg "$WORK/longrel/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true \
    "$long_deps" meta 1 "$(cat "$WORK/longrel/sane.manifest")"
if publish_dir "$WORK/longrel" "$WORK/pub-longrel" > "$WORK/pub-longrel.out" 2>&1 && \
   grep -q '"name":"longrel".*"release":"1000000000000000000"' "$WORK/pub-longrel/index.json"; then
    ok "publish accepts canonical 19-digit package release values"
else
    bad "publish accepts canonical 19-digit package release values" \
        "out=$(cat "$WORK/pub-longrel.out" 2>/dev/null)"
fi

# A previous index truncated after its header must be rejected, not treated as
# a repository with no components.
mkdir -p "$WORK/pub-trunc"
sed -n '1,/^"sane_generation":/p' "$WORK/index1.json" > "$WORK/pub-trunc/index.json"
out="$(publish_dir "$GEN3" "$WORK/pub-trunc" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE 'malformed or incomplete|unknown or missing schema'; then
    ok "truncated previous index is rejected before component gates"
else
    bad "truncated previous index is rejected before component gates" "rc=$rc out=$out"
fi

# Large decimal counter strings must not be rounded through awk numbers.
mkdir -p "$WORK/pub-big"
sed 's/^"generation":1,$/"generation":100000000000000001,/' \
    "$WORK/index1.json" > "$WORK/pub-big/index.json"
sign "$WORK/pub-big/index.json"
out="$(publish_dir "$GEN1" "$WORK/pub-big" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^"generation":100000000000000002,$' "$WORK/pub-big/index.json"; then
    ok "previous generation is preserved as a decimal string without rounding"
else
    bad "previous generation is preserved as a decimal string without rounding" "rc=$rc out=$out gen=$(grep '^"generation"' "$WORK/pub-big/index.json" 2>/dev/null)"
fi

# Independent floors: local (epoch 2, generation 2) and remote (epoch 1,
# generation 10) must publish (epoch 2, generation 11), not roll back either.
mkdir -p "$WORK/pub-div"
sed -e 's/^"epoch":1,$/"epoch":2,/' -e 's/^"generation":1,$/"generation":2,/' \
    "$WORK/index1.json" > "$WORK/pub-div/index.json"
sign "$WORK/pub-div/index.json"
sed 's/^"generation":1,$/"generation":10,/' \
    "$WORK/index1.json" > "$WORK/s3-local/index.json"
sign "$WORK/s3-local/index.json"
out="$(PATH="$WORK/aws-bin:$PATH" publish_dir "$GEN1" "$WORK/pub-div" \
    --s3 s3://divbucket/prefix 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^"epoch":2,$' "$WORK/pub-div/index.json" && \
   grep -q '^"generation":11,$' "$WORK/pub-div/index.json"; then
    ok "publisher keeps independent epoch and generation maxima across local and S3 targets"
else
    bad "publisher keeps independent epoch and generation maxima across local and S3 targets" "rc=$rc out=$out"
fi

# Publisher waits for the exclusive publication lock held by another process.
mkdir -p "$WORK/pub-locktest"
(
    exec 9>>"$WORK/pub-locktest/.publish.lock"
    flock -x 9 || exit 1
    : > "$WORK/lock-held"
    while [ ! -f "$WORK/lock-release" ]; do sleep 0.05; done
) &
lock_holder=$!
lock_tries=0
while [ ! -f "$WORK/lock-held" ] && [ "$lock_tries" -lt 100 ]; do
    lock_tries=$((lock_tries + 1))
    sleep 0.02
done
publish_dir "$GEN1" "$WORK/pub-locktest" > "$WORK/lock-publish.out" 2>&1 &
lock_publisher=$!
sleep 0.5
if kill -0 "$lock_publisher" 2>/dev/null && [ ! -d "$WORK/pub-locktest/packages" ]; then
    ok "publisher waits for the exclusive publication lock"
else
    bad "publisher waits for the exclusive publication lock" \
        "publisher completed or created output while lock was held"
fi
: > "$WORK/lock-release"
wait "$lock_holder" 2>/dev/null || true
if wait "$lock_publisher" && [ -f "$WORK/pub-locktest/index.json" ]; then
    ok "publisher proceeds after the publication lock is released"
else
    bad "publisher proceeds after the publication lock is released" \
        "$(cat "$WORK/lock-publish.out" 2>/dev/null)"
fi

# The publisher must not trust .META/files without proving it matches the
# actual ./x payload.
mkdir -p "$WORK/parityomit"
cp "$GEN1"/allpkg-*.spm.tar.xz "$GEN1"/sane-base-*.spm.tar.xz "$GEN1/sane.manifest" "$WORK/parityomit/"
OMIT_FILES_ENTRY="usr/bin/alpha" \
    mkpkg "$WORK/parityomit/alpha-1.0-1-x86_64.spm.tar.xz" alpha 1.0 1 x86_64 false "beta>=1.0-1" package ""
mkpkg "$WORK/parityomit/beta-1.0-1-x86_64.spm.tar.xz" beta 1.0 1 x86_64 false "" package ""
out="$(publish_dir "$WORK/parityomit" "$WORK/pub-parityomit" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "payload parity violation" && \
   printf '%s\n' "$out" | grep -q "payload-not-declared='usr/bin/alpha'"; then
    ok "publish rejects a closure member with an unrecorded payload file"
else
    bad "publish rejects a closure member with an unrecorded payload file" "rc=$rc out=$out"
fi

mkdir -p "$WORK/parityghost"
cp "$GEN1"/beta-*.spm.tar.xz "$GEN1"/allpkg-*.spm.tar.xz "$GEN1"/sane-base-*.spm.tar.xz "$GEN1/sane.manifest" "$WORK/parityghost/"
EXTRA_FILES_ENTRY="usr/bin/ghost" \
    mkpkg "$WORK/parityghost/alpha-1.0-1-x86_64.spm.tar.xz" alpha 1.0 1 x86_64 false "beta>=1.0-1" package ""
out="$(publish_dir "$WORK/parityghost" "$WORK/pub-parityghost" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "payload parity violation" && \
   printf '%s\n' "$out" | grep -q "declared-not-in-payload='usr/bin/ghost'"; then
    ok "publish rejects a closure member with a ghost .META/files entry"
else
    bad "publish rejects a closure member with a ghost .META/files entry" "rc=$rc out=$out"
fi

# Explicit --generation/--epoch values must fit the validator's 18-digit bound
# and automatic increments must not cross it.
for bad_counter in generation epoch; do
    out="$(publish_dir "$GEN1" "$WORK/pub-counter-$bad_counter" "--$bad_counter" 1000000000000000000 2>&1)"
    rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "at most 18 digits"; then
        ok "publisher rejects a 19-digit --$bad_counter"
    else
        bad "publisher rejects a 19-digit --$bad_counter" "rc=$rc out=$out"
    fi
done

mkdir -p "$WORK/pub-auto-bound"
sed -e 's/^"generation":1,$/"generation":999999999999999999,/' \
    "$WORK/index1.json" > "$WORK/pub-auto-bound/index.json"
sign "$WORK/pub-auto-bound/index.json"
out="$(publish_dir "$GEN1" "$WORK/pub-auto-bound" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "generation exceeds the 18-digit limit"; then
    ok "publisher rejects automatic generation increment beyond 18 digits"
else
    bad "publisher rejects automatic generation increment beyond 18 digits" "rc=$rc out=$out"
fi

# index-validate header replay counters: 18 digits accepted, 19 rejected.
for counter_field in epoch generation sane_generation; do
    for counter_len in 18 19; do
        if [ "$counter_len" -eq 18 ]; then val=999999999999999999; else val=1000000000000000000; fi
        idx="$WORK/idx-$counter_field-$counter_len.json"
        { header; entry aaa 1.0 "" aaa-1.0-1-x86_64.spm.tar.xz; footer; } > "$idx"
        sed "s/^\"$counter_field\":[0-9]*,$/\"$counter_field\":$val,/" "$idx" > "$idx.tmp"
        mv "$idx.tmp" "$idx"
        if awk -v roots=aaa -v expected_channel=stable \
            -f "$REPO_ROOT/scripts/repo/index-validate.awk" "$idx" >/dev/null 2>"$idx.err"; then
            if [ "$counter_len" -eq 18 ]; then
                ok "index validator accepts an 18-digit $counter_field"
            else
                bad "index validator rejects a 19-digit $counter_field" "unexpectedly accepted"
            fi
        else
            if [ "$counter_len" -eq 19 ] && grep -q "invalid $counter_field field" "$idx.err"; then
                ok "index validator rejects a 19-digit $counter_field"
            else
                bad "index validator 18/19-digit $counter_field boundary" "len=$counter_len err=$(cat "$idx.err")"
            fi
        fi
    done
done

# Existing previous indexes must carry a valid signature before their replay
# floor is trusted (local and S3).
mkdir -p "$WORK/pub-badsig"
cp "$WORK/index1.json" "$WORK/pub-badsig/index.json"
cp "$WORK/index1.json.sig" "$WORK/pub-badsig/index.json.sig"
sed 's/^"generated":".*",$/"generated":"2099-12-31T23:59:59Z",/' \
    "$WORK/index1.json" > "$WORK/pub-badsig/index.json"
out="$(publish_dir "$GEN1" "$WORK/pub-badsig" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "invalid signature"; then
    ok "publisher rejects a locally signed previous index with an invalid signature"
else
    bad "publisher rejects a locally signed previous index with an invalid signature" "rc=$rc out=$out"
fi

mkdir -p "$WORK/pub-nosig"
cp "$WORK/index1.json" "$WORK/pub-nosig/index.json"
out="$(publish_dir "$GEN1" "$WORK/pub-nosig" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "invalid signature"; then
    ok "publisher rejects a local previous index with no signature"
else
    bad "publisher rejects a local previous index with no signature" "rc=$rc out=$out"
fi

printf 'other message\n' > "$WORK/other-prev-msg"
sign "$WORK/other-prev-msg"
cp "$WORK/s3-local/index.json.sig" "$WORK/s3-local/index.json.sig.bak"
cp "$WORK/other-prev-msg.sig" "$WORK/s3-local/index.json.sig"
out="$(PATH="$WORK/aws-bin:$PATH" publish_dir "$GEN1" "$WORK/pub-s3-badsig" \
    --s3 s3://testbucket1/testprefix1 2>&1)"
rc=$?
cp "$WORK/s3-local/index.json.sig.bak" "$WORK/s3-local/index.json.sig"
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "invalid signature"; then
    ok "publisher rejects an S3 previous index with an invalid signature"
else
    bad "publisher rejects an S3 previous index with an invalid signature" "rc=$rc out=$out"
fi

# Meta-package payload contract: a type=meta archive whose .META/files matches a
# non-empty ./x payload must be rejected before signing.
mkdir -p "$WORK/metapayload"
cp "$GEN1"/*.spm.tar.xz "$GEN1/sane.manifest" "$WORK/metapayload/"
meta_deps="$(printf '%s\n' 'allpkg=1.0-1' 'alpha=1.0-1' 'beta=1.0-1')"
EXTRA_PAYLOAD='{"usr/bin/badmeta":"x\n"}' \
    mkpkg "$WORK/metapayload/sane-base-1-1-x86_64.spm.tar.xz" sane-base 1 1 x86_64 true \
    "$meta_deps" meta 1 "$(cat "$WORK/metapayload/sane.manifest")"
out="$(publish_dir "$WORK/metapayload" "$WORK/pub-metapayload" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "meta package .*must have an empty"; then
    ok "publisher rejects a type=meta archive with a matching non-empty payload"
else
    bad "publisher rejects a type=meta archive with a matching non-empty payload" "rc=$rc out=$out"
fi

# Reserved package-manager paths are rejected even when .META/files matches the
# actual payload.
mkdir -p "$WORK/reservedpath"
cp "$GEN1"/*.spm.tar.xz "$GEN1/sane.manifest" "$WORK/reservedpath/"
EXTRA_PAYLOAD='{"var/lib/spm/foo":"x\n"}' \
    mkpkg "$WORK/reservedpath/beta-1.0-1-x86_64.spm.tar.xz" beta 1.0 1 x86_64 false "" package ""
out="$(publish_dir "$WORK/reservedpath" "$WORK/pub-reservedpath" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "reserved package-manager path forbidden in payload"; then
    ok "publisher rejects a payload path under var/lib/spm"
else
    bad "publisher rejects a payload path under var/lib/spm" "rc=$rc out=$out"
fi

# A failing copy into the local objects directory must not leave a partial
# immutable object or temporary file at the final path.
mkdir -p "$WORK/failcp-bin"
cat > "$WORK/failcp-bin/cp" <<EOF
#!/bin/sh
for last do :; done
case "\$last" in
    "$WORK/pub-atomic-fail/packages/.spm-object."*)
        printf 'partial-write' > "\$last"
        printf 'injected local copy failure\n' >&2
        exit 1 ;;
esac
exec /bin/cp "\$@"
EOF
chmod 0755 "$WORK/failcp-bin/cp"
out="$(PATH="$WORK/failcp-bin:$PATH" publish_dir "$GEN1" "$WORK/pub-atomic-fail" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "cannot copy package object" && \
   [ -z "$(find "$WORK/pub-atomic-fail/packages" -type f 2>/dev/null)" ] && \
   [ ! -e "$WORK/pub-atomic-fail/index.json" ] && \
   [ ! -e "$WORK/pub-atomic-fail/.publish-state" ]; then
    ok "failed local object copy leaves no partial object or temp file"
else
    bad "failed local object copy leaves no partial object or temp file" \
        "rc=$rc out=$out files=$(find "$WORK/pub-atomic-fail" -maxdepth 3 -print 2>/dev/null | tr '\n' ' ')"
fi

# Zero-padded counters remain accepted and normalized to canonical decimals.
out="$(publish_dir "$GEN1" "$WORK/pub-leadingzero" --epoch 0001 --generation 0001 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && \
   grep -q '^"epoch":1,$' "$WORK/pub-leadingzero/index.json" && \
   grep -q '^"generation":1,$' "$WORK/pub-leadingzero/index.json"; then
    ok "publisher accepts and normalizes zero-padded epoch/generation"
else
    bad "publisher accepts and normalizes zero-padded epoch/generation" "rc=$rc out=$out"
fi

printf '\nRepo tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
