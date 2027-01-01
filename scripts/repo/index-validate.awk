# Strict validator/parser for the SANE repository index.json.
#
# Supports schema 2 (versioned constraints, explicit epoch/type and paired
# epoch/generation + sane_generation replay identity) and legacy schema 1.
#
# Schema 2 header order:
#   schema, channel, epoch, generation, sane_generation, expires, generated,
#   packages
# Package object fixed key order:
#   name version release epoch arch base type depends sha256 file
#
# Resolves requested roots in dependency-first order and prints
#   name<TAB>file<TAB>sha256<TAB>full-version
# Variables: roots (space separated names), expected_channel.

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
function valid_pkgname(s) { return s ~ /^[a-z0-9][a-z0-9-]*$/ }
function canonical_uint(s) {
    # Package epochs, releases and constraint versions match spm-resolve's
    # canonical unsigned grammar: up to 20 decimal digits. Header replay
    # counters are bounded separately to 18 digits before shell comparisons.
    # No interval regex: the client awk may be BusyBox.
    return s ~ /^0$/ || (s ~ /^[1-9][0-9]*$/ && length(s) <= 20)
}
function valid_upstream(s,    n, i, c) {
    n = length(s)
    if (n < 1 || n > 128) return 0
    if (s !~ /^[A-Za-z0-9]/ || s !~ /[A-Za-z0-9]$/) return 0
    for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (c !~ /[A-Za-z0-9.+_~-]/) return 0
    }
    return 1
}
# Globals set by parse_full_version: PV_EPOCH PV_UP PV_REL
function parse_full_version(s,    colon, lastdash, i, c, ep, up, rel) {
    if (s == "" || length(s) > 256 || s ~ /[[:cntrl:] ]/) return 0
    colon = 0
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == ":") {
            if (colon) return 0
            colon = i
        }
        if (c == "-") lastdash = i
    }
    if (!lastdash || lastdash == 1 || lastdash == length(s)) return 0
    if (colon) {
        ep = substr(s, 1, colon - 1)
        if (!canonical_uint(ep)) return 0
        if (colon + 1 >= lastdash) return 0
        up = substr(s, colon + 1, lastdash - colon - 1)
    } else {
        ep = "0"
        if (lastdash == 1) return 0
        up = substr(s, 1, lastdash - 1)
    }
    rel = substr(s, lastdash + 1)
    if (!valid_upstream(up) || !canonical_uint(rel)) return 0
    PV_EPOCH = ep; PV_UP = up; PV_REL = rel
    return 1
}
function uint_cmp(a, b) {
    if (length(a) < length(b)) return -1
    if (length(a) > length(b)) return 1
    if (a < b) return -1
    if (a > b) return 1
    return 0
}
function numeric_span_cmp(a, b,    sa, sb, la, lb) {
    # strip leading zeroes but keep at least one digit
    while (length(a) > 1 && substr(a, 1, 1) == "0") a = substr(a, 2)
    while (length(b) > 1 && substr(b, 1, 1) == "0") b = substr(b, 2)
    if (length(a) < length(b)) return -1
    if (length(a) > length(b)) return 1
    if (a < b) return -1
    if (a > b) return 1
    return 0
}
function alpha_rank(s,    low) {
    low = tolower(s)
    if (low == "a") return 20
    if (low == "b") return 30
    if (low == "dev") return 10
    if (low == "alpha") return 20
    if (low == "beta") return 30
    if (low == "pre" || low == "preview") return 40
    if (low == "rc") return 50
    if (low == "p" || low == "patch" || low == "pl") return 70
    if (low == "post") return 80
    return 62
}
# Tokenizer globals: TK_POS TK_TYPE TK_RANK TK_LEN TK_TEXT
function tok_next(s,    n, c) {
    n = length(s)
    while (TK_POS <= n) {
        c = substr(s, TK_POS, 1)
        if (c == "." || c == "_" || c == "+" || c == "-") TK_POS++
        else break
    }
    if (TK_POS > n) { TK_TYPE = "end"; TK_RANK = 60; TK_LEN = 0; TK_TEXT = ""; return }
    c = substr(s, TK_POS, 1)
    if (c == "~") {
        TK_TYPE = "tilde"; TK_RANK = 0; TK_LEN = 1; TK_TEXT = "~"; TK_POS++; return
    }
    if (c ~ /[0-9]/) {
        TK_TEXT = ""
        while (TK_POS <= n && substr(s, TK_POS, 1) ~ /[0-9]/) {
            TK_TEXT = TK_TEXT substr(s, TK_POS, 1); TK_POS++
        }
        TK_TYPE = "num"; TK_RANK = 65; TK_LEN = length(TK_TEXT); return
    }
    if (c ~ /[A-Za-z]/) {
        TK_TEXT = ""
        while (TK_POS <= n && substr(s, TK_POS, 1) ~ /[A-Za-z]/) {
            TK_TEXT = TK_TEXT substr(s, TK_POS, 1); TK_POS++
        }
        TK_TYPE = "alpha"; TK_RANK = alpha_rank(TK_TEXT); TK_LEN = length(TK_TEXT); return
    }
    TK_TYPE = "end"; TK_RANK = 60; TK_LEN = 0; TK_TEXT = ""; TK_POS++
}
function upstream_cmp(a, b,    ta, tb, ra, rb, ta_text, tb_text, ax, bx) {
    TK_POS = 1; tok_next(a); ta = TK_TYPE; ra = TK_RANK; ta_text = TK_TEXT
    TK_POS = 1; tok_next(b); tb = TK_TYPE; rb = TK_RANK; tb_text = TK_TEXT
    while (1) {
        if (ta == "end" && tb == "end") break
        if (ra != rb) return (ra < rb) ? -1 : 1
        if (ta == "num") {
            ax = numeric_span_cmp(ta_text, tb_text)
            if (ax != 0) return ax
        } else if (ta == "alpha") {
            ax = tolower(ta_text); bx = tolower(tb_text)
            if (ax < bx) return -1
            if (ax > bx) return 1
            if (length(ax) != length(bx)) return (length(ax) < length(bx)) ? -1 : 1
        } else if (ta != tb) {
            return (ta < tb) ? -1 : 1
        }
        TK_POS = TK_POS; # unchanged; recompute next from saved position below
        # advance using stored positions encoded by re-parsing remainder:
        # tok_next consumed from s; keep separate position variables instead.
        # (implemented by helper wrappers below)
        break
    }
    if (a < b) return -1
    if (a > b) return 1
    return 0
}
# Rewritten upstream comparator with independent positions.
function up_tok(s, pos,    n, c, text, typ, rank) {
    n = length(s)
    while (pos <= n) {
        c = substr(s, pos, 1)
        if (c == "." || c == "_" || c == "+" || c == "-") pos++
        else break
    }
    if (pos > n) { TV_POS = pos; TV_TYPE = 0; TV_RANK = 60; TV_TEXT = ""; return }
    c = substr(s, pos, 1)
    if (c == "~") { TV_POS = pos + 1; TV_TYPE = 1; TV_RANK = 0; TV_TEXT = "~"; return }
    if (c ~ /[0-9]/) {
        text = ""
        while (pos <= n && substr(s, pos, 1) ~ /[0-9]/) { text = text substr(s, pos, 1); pos++ }
        TV_POS = pos; TV_TYPE = 2; TV_RANK = 65; TV_TEXT = text; return
    }
    if (c ~ /[A-Za-z]/) {
        text = ""
        while (pos <= n && substr(s, pos, 1) ~ /[A-Za-z]/) { text = text substr(s, pos, 1); pos++ }
        TV_POS = pos; TV_TYPE = 3; TV_RANK = alpha_rank(text); TV_TEXT = text; return
    }
    TV_POS = pos + 1; TV_TYPE = 0; TV_RANK = 60; TV_TEXT = ""
}
# Returns {type, rank, text, pos} safely by using globals per call in upcmp.
function upstream_compare(a, b,    pa, pb, at, ar, ax, bt, br, bx, lowa, lowb, c) {
    pa = 1; pb = 1
    while (1) {
        up_tok(a, pa); pa = TV_POS; at = TV_TYPE; ar = TV_RANK; ax = TV_TEXT
        up_tok(b, pb); pb = TV_POS; bt = TV_TYPE; br = TV_RANK; bx = TV_TEXT
        if (at == 0 && bt == 0) break
        if (ar != br) return (ar < br) ? -1 : 1
        if (at == 2) {
            c = numeric_span_cmp(ax, bx)
            if (c != 0) return c
        } else if (at == 3) {
            lowa = tolower(ax); lowb = tolower(bx)
            if (lowa < lowb) return -1
            if (lowa > lowb) return 1
            if (length(lowa) != length(lowb)) return (length(lowa) < length(lowb)) ? -1 : 1
        } else if (at != bt) {
            return (at < bt) ? -1 : 1
        }
    }
    if (a < b) return -1
    if (a > b) return 1
    return 0
}
# Parse full versions into globals and compare: version_compare(av, bv)
function version_compare(av, bv,    ae, au, ar, be, bu, br, c) {
    if (!parse_full_version(av)) fail("invalid version '" av "'")
    ae = PV_EPOCH; au = PV_UP; ar = PV_REL
    if (!parse_full_version(bv)) fail("invalid version '" bv "'")
    be = PV_EPOCH; bu = PV_UP; br = PV_REL
    c = uint_cmp(ae, be); if (c != 0) return c
    c = upstream_compare(au, bu); if (c != 0) return c
    return uint_cmp(ar, br)
}
# Globals set by parse_constraint: PC_NAME PC_OP PC_VER PC_RAW
function parse_constraint(s,    i, n, c, name, op, ver) {
    if (s == "") return 0
    if (s ~ /[[:space:][:cntrl:]]/) return 0
    n = length(s); i = 1
    while (i <= n) {
        c = substr(s, i, 1)
        if (c ~ /[a-z0-9-]/) i++
        else break
    }
    name = substr(s, 1, i - 1)
    if (name == "" || name !~ /^[a-z0-9][a-z0-9-]*$/ || length(name) > 64) return 0
    if (i > n) { PC_NAME = name; PC_OP = ""; PC_VER = ""; PC_RAW = s; return 1 }
    c = substr(s, i, 1)
    if (c == ">") {
        if (substr(s, i + 1, 1) == "=") { op = ">="; i += 2 } else { op = ">"; i++ }
    } else if (c == "<") {
        if (substr(s, i + 1, 1) == "=") { op = "<="; i += 2 } else { op = "<"; i++ }
    } else if (c == "=") {
        op = "="; i++
    } else return 0
    ver = substr(s, i)
    if (ver == "") return 0
    if (!parse_full_version(ver)) return 0
    PC_NAME = name; PC_OP = op; PC_VER = ver; PC_RAW = s
    return 1
}
function constraint_matches(cver, op, vver,    c) {
    if (op == "") return 1
    c = version_compare(vver, cver)
    if (op == "=") return c == 0
    if (op == ">=") return c >= 0
    if (op == ">") return c > 0
    if (op == "<=") return c <= 0
    if (op == "<") return c < 0
    return 0
}
BEGIN { nr = 0; schema_seen = 0; channel_seen = 0; gen_seen = 0; pkgs_seen = 0; closed = 0; schema = 0 }
NR == 1 { if ($0 != "{") fail("first line is not an opening brace"); next }
/^"schema":/ {
    if (schema_seen) fail("duplicate schema field")
    if ($0 == "\"schema\":1,") { schema = 1; schema_seen = 1; next }
    if ($0 == "\"schema\":2,") { schema = 2; schema_seen = 1; next }
    fail("unsupported schema version")
}
/^"channel":/ {
    if (channel_seen) fail("duplicate channel field")
    if ($0 !~ /^"channel":"[a-z0-9-]+",$/) fail("invalid channel field")
    channel = value(substr($0, 1, length($0) - 1), "channel")
    if (channel != expected_channel) fail("channel " channel " does not match expected " expected_channel)
    channel_seen = 1; next
}
/^"epoch":/ {
    if (schema != 2) fail("epoch field only allowed in schema 2")
    if (epoch_seen) fail("duplicate epoch field")
    if ($0 !~ /^"epoch":[1-9][0-9]*,$/) fail("invalid epoch field")
    epoch_val = $0
    sub(/^"epoch":/, "", epoch_val)
    sub(/,$/, "", epoch_val)
    if (length(epoch_val) > 18) fail("invalid epoch field")
    epoch = epoch_val
    epoch_seen = 1; next
}
/^"generation":/ {
    if (gen_counter_seen) fail("duplicate generation field")
    if ($0 !~ /^"generation":[1-9][0-9]*,$/) fail("invalid generation field")
    gen_val = $0
    sub(/^"generation":/, "", gen_val)
    sub(/,$/, "", gen_val)
    if (length(gen_val) > 18) fail("invalid generation field")
    gen_counter = gen_val
    gen_counter_seen = 1; next
}
/^"sane_generation":/ {
    if (schema != 2) fail("sane_generation field only allowed in schema 2")
    if (sane_gen_seen) fail("duplicate sane_generation field")
    if ($0 !~ /^"sane_generation":[0-9][0-9]*,$/) fail("invalid sane_generation field")
    sgen_val = $0
    sub(/^"sane_generation":/, "", sgen_val)
    sub(/,$/, "", sgen_val)
    if (length(sgen_val) > 18) fail("invalid sane_generation field")
    sane_generation = sgen_val
    sane_gen_seen = 1; next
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
    if (schema == 2) {
        if (gsub(/":"/, "&", copy) != 10) fail("package entry has wrong field count")
        n = split("name version release epoch arch base type depends sha256 file", keys, " ")
    } else {
        if (gsub(/":"/, "&", copy) != 8) fail("package entry has wrong field count")
        n = split("name version release arch base depends sha256 file", keys, " ")
    }
    for (i = 1; i <= n; i++) {
        copy = body
        if (gsub("\"" keys[i] "\":", "&", copy) != 1) fail("missing or duplicate field " keys[i])
    }
    name = value(body, "name"); version = value(body, "version")
    release = value(body, "release"); arch = value(body, "arch")
    base = value(body, "base"); depends = value(body, "depends")
    sha = value(body, "sha256"); file = value(body, "file")
    if (schema == 2) {
        epoch_s = value(body, "epoch"); type = value(body, "type")
        if (epoch_s == "") epoch_s = "0"
        if (!canonical_uint(epoch_s)) fail("invalid epoch for " name)
        if (type != "package" && type != "meta") fail("invalid type for " name)
    } else {
        epoch_s = "0"; type = "package"
    }
    if (!valid_pkgname(name)) fail("invalid package name")
    if (version !~ /^[A-Za-z0-9.+_~-]+$/ || !valid_upstream(version)) fail("invalid version")
    if (!canonical_uint(release)) fail("invalid release")
    if (arch != "x86_64" && arch != "all") fail("invalid arch for " name)
    if (base != "true" && base != "false") fail("invalid base flag for " name)
    if (length(sha) != 64 || sha ~ /[^0-9a-f]/) fail("invalid sha256 for " name)
    if (file !~ /^packages\/[A-Za-z0-9._+-]+\.spm\.tar\.(xz|gz)$/) fail("invalid file path for " name)
    if (depends != "" && depends !~ /^[A-Za-z0-9._+~:<>=,-]+(,[A-Za-z0-9._+~:<>=,-]+)*$/) fail("invalid depends for " name)
    if (name in pkgfile) fail("duplicate package name (version conflict): " name)
    # validate every constraint syntactically now
    if (depends != "") {
        nd = split(depends, darr, ",")
        for (i = 1; i <= nd; i++) {
            if (!parse_constraint(darr[i])) fail("invalid dependency constraint for " name ": " darr[i])
        }
    }
    pkgfile[name] = file; pkgsha[name] = sha; pkgdep[name] = depends
    pkgver[name] = version "-" release
    pkgup[name] = version; pkgrel[name] = release; pkgarch[name] = arch
    if (epoch_s == "0") pkgfull[name] = version "-" release
    else pkgfull[name] = epoch_s ":" version "-" release
    nr++; next
}
{ fail("unexpected line " NR) }
function visit(name, path,    i, d, list, nd, cname, cver, targetver) {
    if (!(name in pkgfile)) fail("missing dependency or package: " name)
    if (state[name] == 2) return
    if (state[name] == 1) fail("circular dependency: " path " -> " name)
    state[name] = 1
    if (pkgdep[name] != "") {
        nd = split(pkgdep[name], list, ",")
        for (i = 1; i <= nd; i++) {
            if (!parse_constraint(list[i])) fail("invalid constraint " list[i])
            cname = PC_NAME; cver = PC_VER; cop = PC_OP
            if (!(cname in pkgfile)) fail("missing dependency: " cname " required by " name)
            if (pkgarch[cname] != "x86_64" && pkgarch[cname] != "all")
                fail("architecture mismatch for dependency " cname)
            if (cop != "") {
                targetver = pkgfull[cname]
                if (!constraint_matches(cver, cop, targetver))
                    fail("constraint not satisfied for " name " -> " list[i] " (have " targetver ")")
            }
            visit(cname, path " -> " name)
        }
    }
    state[name] = 2
    print name "\t" pkgfile[name] "\t" pkgsha[name] "\t" pkgfull[name]
}
END {
    if (failed) exit 1
    if (!schema_seen || !channel_seen || !gen_counter_seen || !expires_seen || !gen_seen || !pkgs_seen || !pk_end || !closed)
        fail("incomplete index document")
    if (schema == 2 && (!epoch_seen || !sane_gen_seen))
        fail("incomplete index document (schema 2 requires epoch and sane_generation)")
    if (nr == 0) fail("index contains no packages")
    n = split(roots, want, " ")
    for (i = 1; i <= n; i++) visit(want[i], "root")
}
