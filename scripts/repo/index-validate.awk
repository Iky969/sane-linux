# Strict validator/parser for the SANE repository index.json.
#
# Document shape: schema, channel, generation (monotonic counter), expires,
# generated, then the packages array.
#
# One package object per line, fixed key order, no spaces:
#   {"name":"..","version":"..","release":"..","arch":"..","base":"..",
#    "depends":"a,b","sha256":"..","file":"packages/.."}
#
# Also resolves the requested roots in dependency order and prints
#   name<TAB>file<TAB>sha256<TAB>version-release
# for each package, dependencies first.
#
# Variables: roots (space separated package names), expected_channel.
# Used by scripts/fetch-repo.sh (client) and scripts/publish-repo.sh (pre-sign
# validation), so both sides accept exactly the same document shape.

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
    channel = value(substr($0, 1, length($0) - 1), "channel")
    if (channel != expected_channel) fail("channel " channel " does not match expected " expected_channel)
    channel_seen = 1; next
}
/^"generation":/ {
    if (gen_counter_seen) fail("duplicate generation field")
    if ($0 !~ /^"generation":[1-9][0-9]*,$/) fail("invalid generation field")
    gen_counter_seen = 1; next
}
/^"expires":/ {
    if (expires_seen) fail("duplicate expires field")
    if ($0 !~ /^"expires":"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z",$/) fail("invalid expires field")
    expires_seen = 1; next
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
    if (file !~ /^packages\/[A-Za-z0-9._+-]+\.spm\.tar\.(xz|gz)$/) fail("invalid file path for " name)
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
    if (!schema_seen || !channel_seen || !gen_counter_seen || !expires_seen || !gen_seen || !pkgs_seen || !pk_end || !closed)
        fail("incomplete index document")
    if (nr == 0) fail("index contains no packages")
    n = split(roots, want, " ")
    for (i = 1; i <= n; i++) visit(want[i], "root")
}
