#!/usr/bin/env bash
# scripts/test-sane-base-generations.sh
#
# Fixture G1/G2/G3 + root consistency oracle + basic generation lifecycle
# tests (see test.txt "Prinsipnya", "Fixture generation", "Dari fixture ini
# test dasarnya"):
#   - fresh install G1, world contains only sane-base
#   - upgrade G1 -> G2
#   - rollback G2 -> G1 (local-snapshot downgrade model + negative test)
#   - upgrade again G1 -> G2, then G2 -> G3
#   - adoption of an existing root (exact, world member, mismatched low/high)
#   - orphan report for removed-later distinguished from world roots and
#     packages still needed by another dependent
#   - oracle negative controls (the oracle must reject deliberate damage)
set -u

SANE_BASE_SUITE_NAME="Sane-base generation suite"
. "$(dirname "${BASH_SOURCE[0]}")/test-sane-base-lib.sh"
sb_init

FIXTURE="$SB_FIXTURE"
SPEC="$SB_SPEC"

section() { printf '\n---- %s ----\n' "$1"; }

world_lines() {
    if [ -f "$1/var/lib/spm/world" ]; then
        LC_ALL=C sort "$1/var/lib/spm/world"
    fi
}

# Print the orphan candidate lines of `spm world report` (without the
# "  none" placeholder).
orphan_report_lines() {
    printf '%s\n' "$1" | awk '/^Orphan candidates:/ { f = 1; next } f' | \
        sed '/^  none$/d' | sed '/^$/d'
}

section "0. Fixture build"
if [ -f "$SPEC" ] && \
   [ "$(ls "$FIXTURE/gen1"/*.spm.tar.xz 2>/dev/null | wc -l | tr -d ' ')" -eq 6 ] && \
   [ "$(ls "$FIXTURE/gen2"/*.spm.tar.xz 2>/dev/null | wc -l | tr -d ' ')" -eq 6 ] && \
   [ "$(ls "$FIXTURE/gen3"/*.spm.tar.xz 2>/dev/null | wc -l | tr -d ' ')" -eq 7 ] && \
   [ "$(ls "$FIXTURE/extra"/*.spm.tar.xz 2>/dev/null | wc -l | tr -d ' ')" -eq 3 ]; then
    sb_ok "fixture builds G1/G2/G3 and extra packages with spec.json"
else
    sb_bad "fixture builds G1/G2/G3 and extra packages with spec.json" \
        "$(ls -R "$FIXTURE" 2>&1 | head -30)"
fi
if tar -tJf "$FIXTURE/gen1/libx-1-1-x86_64.spm.tar.xz" 2>/dev/null | grep -q '^\./x/usr/lib/libx\.so\.1$' && \
   tar -tJf "$FIXTURE/gen1/core-a-1-1-x86_64.spm.tar.xz" 2>/dev/null | grep -q '^\./x/usr/bin/core-a-link$' && \
   tar -tJf "$FIXTURE/gen1/core-b-1-1-x86_64.spm.tar.xz" 2>/dev/null | grep -q '^\./x/usr/share/core-b/fragments/f127\.txt$'; then
    sb_ok "fixture payloads contain big file, symlinks, directories and many small files"
else
    sb_bad "fixture payloads contain big file, symlinks, directories and many small files" "archive inspection failed"
fi

# -----------------------------------------------------------------------------
# 1. Fresh install G1: world contains only sane-base
# -----------------------------------------------------------------------------
section "1. Fresh install G1"
root1="$SB_TMP/root-g1"
mapfile -t g1_archives < <(sb_gen_archives 1)
rc=0
sb_spm --root "$root1" upgrade "${g1_archives[@]}" > "$SB_TMP/g1.out" 2> "$SB_TMP/g1.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'old: none (generation 0)' "$SB_TMP/g1.out" && \
   grep -q 'target: 1-1 (generation 1)' "$SB_TMP/g1.out" && \
   grep -q 'install   sane-base 1-1' "$SB_TMP/g1.out" && \
   grep -q 'Upgrade plan finalized: sane-base - -> 1-1' "$SB_TMP/g1.out"; then
    sb_ok "fresh install G1 through the persisted planner"
else
    sb_bad "fresh install G1 through the persisted planner" "rc=$rc out=$(tail -20 "$SB_TMP/g1.out") err=$(cat "$SB_TMP/g1.err")"
fi
sb_oracle_check "oracle passes after fresh G1 install" \
    "$root1" --expect-generation 1 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
if [ "$(cat "$root1/var/lib/spm/world" 2>/dev/null)" = "sane-base" ]; then
    sb_ok "fresh install world contains only sane-base"
else
    sb_bad "fresh install world contains only sane-base" "world=$(cat "$root1/var/lib/spm/world" 2>/dev/null)"
fi
status1="$(sb_spm --root "$root1" status 2>&1 || true)"
if printf '%s\n' "$status1" | grep -q '^Sane-base: 1-1 (generation 1)$' && \
   printf '%s\n' "$status1" | grep -q '^Upgrade plan: none$' && \
   printf '%s\n' "$status1" | grep -q '^World:$' && \
   printf '%s\n' "$status1" | grep -q '^  sane-base$' && \
   printf '%s\n' "$status1" | grep -A1 '^Orphan candidates:$' | grep -q '^  none$'; then
    sb_ok "status reports sane-base generation 1, no plan, root-only world, no orphans"
else
    sb_bad "status reports sane-base generation 1, no plan, root-only world, no orphans" "$status1"
fi
out_core_a="$("$root1/usr/bin/core-a" 2>&1 || true)"
out_core_a_link="$("$root1/usr/bin/core-a-link" 2>&1 || true)"
out_libx="$("$root1/usr/bin/libx" 2>&1 || true)"
out_cfg="$("$root1/usr/bin/sane-config" 2>&1 || true)"
if [ "$out_core_a" = "core-a 1-1" ] && [ "$out_core_a_link" = "core-a 1-1" ] && \
   [ "$out_libx" = "libx 1-1" ] && [ "$out_cfg" = "config 1-1" ]; then
    sb_ok "fixture executables report the installed G1 versions (including symlink alias)"
else
    sb_bad "fixture executables report the installed G1 versions (including symlink alias)" \
        "core-a=$out_core_a link=$out_core_a_link libx=$out_libx config=$out_cfg"
fi
if [ -f "$root1/usr/share/core-a/old-layout.txt" ] && \
   [ ! -e "$root1/usr/share/core-a/new-layout" ] && \
   [ -f "$root1/usr/share/libx/v1-only.txt" ] && \
   [ ! -e "$root1/usr/share/libx/v2-only.txt" ] && \
   [ "$(cat "$root1/etc/sane/config.conf")" = "sane-config=1" ] && \
   [ "$(stat -c '%s' "$root1/usr/lib/libx.so.1")" -ge 262144 ] && \
   [ "$(ls "$root1/usr/share/core-b/fragments" | wc -l | tr -d ' ')" -eq 128 ] && \
   [ "$(readlink "$root1/usr/lib/libx.so")" = "libx.so.1" ]; then
    sb_ok "G1 payload layout: moved file, obsolete file, config v1, big file, 128 fragments, symlink"
else
    sb_bad "G1 payload layout: moved file, obsolete file, config v1, big file, 128 fragments, symlink" "layout mismatch"
fi
if [ ! -s "$root1/var/lib/spm/installed/sane-base/files.list" ] && \
   [ ! -s "$root1/var/lib/spm/installed/sane-base/sha256" ] && \
   grep -qx 'type=meta' "$root1/var/lib/spm/installed/sane-base/package" && \
   grep -qx 'generation=1' "$root1/var/lib/spm/installed/sane-base/package"; then
    sb_ok "sane-base installed record is a true meta package at generation 1"
else
    sb_bad "sane-base installed record is a true meta package at generation 1" \
        "$(cat "$root1/var/lib/spm/installed/sane-base/package" 2>/dev/null)"
fi

# -----------------------------------------------------------------------------
# 2. Upgrade G1 -> G2
# -----------------------------------------------------------------------------
section "2. Upgrade G1 -> G2"
core_b_id_before="$(stat -c '%i:%Y' "$root1/usr/bin/core-b")"
removed_later_id_before="$(stat -c '%i:%Y' "$root1/usr/bin/removed-later")"
mapfile -t g2_archives < <(sb_gen_archives 2)
rc=0
sb_spm --root "$root1" upgrade "${g2_archives[@]}" > "$SB_TMP/g2.out" 2> "$SB_TMP/g2.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'old: 1-1 (generation 1)' "$SB_TMP/g2.out" && \
   grep -q 'target: 2-1 (generation 2)' "$SB_TMP/g2.out" && \
   grep -q 'install   added 1-1' "$SB_TMP/g2.out" && \
   grep -q 'upgrade   core-a 2-1 (old 1-1)' "$SB_TMP/g2.out" && \
   grep -q 'upgrade   libx 2-1 (old 1-1)' "$SB_TMP/g2.out" && \
   grep -q 'upgrade   config 2-1 (old 1-1)' "$SB_TMP/g2.out" && \
   grep -q 'keep      core-b 1-1 (old 1-1)' "$SB_TMP/g2.out" && \
   grep -q 'removed-later 1-1 -> orphan-candidate' "$SB_TMP/g2.out" && \
   grep -q 'orphan candidates: removed-later=1-1' "$SB_TMP/g2.out"; then
    sb_ok "G1 -> G2 plan upgrades members, adds added, keeps core-b and classifies removed-later as orphan candidate"
else
    sb_bad "G1 -> G2 plan upgrades members, adds added, keeps core-b and classifies removed-later as orphan candidate" \
        "rc=$rc out=$(cat "$SB_TMP/g2.out") err=$(cat "$SB_TMP/g2.err")"
fi
sb_oracle_check "oracle passes after G1 -> G2 upgrade" \
    "$root1" --expect-generation 2 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
if [ "$(stat -c '%i:%Y' "$root1/usr/bin/core-b")" = "$core_b_id_before" ] && \
   [ "$(stat -c '%i:%Y' "$root1/usr/bin/removed-later")" = "$removed_later_id_before" ] && \
   [ "$(cat "$root1/var/lib/spm/installed/removed-later/version")" = "1-1" ] && \
   [ "$(cat "$root1/var/lib/spm/installed/added/version")" = "1-1" ]; then
    sb_ok "upgrade keeps unchanged core-b, does not auto-remove removed-later and installs added"
else
    sb_bad "upgrade keeps unchanged core-b, does not auto-remove removed-later and installs added" \
        "core-b=$(stat -c '%i:%Y' "$root1/usr/bin/core-b") was=$core_b_id_before"
fi
if [ ! -e "$root1/usr/share/core-a/old-layout.txt" ] && \
   [ -f "$root1/usr/share/core-a/new-layout/data.txt" ] && \
   [ "$(cat "$root1/usr/share/core-a/new-layout/data.txt")" = "core-a 2-1 new layout" ] && \
   [ ! -e "$root1/usr/share/libx/v1-only.txt" ] && \
   [ -f "$root1/usr/share/libx/v2-only.txt" ] && \
   [ "$(cat "$root1/etc/sane/config.conf")" = "sane-config=2" ] && \
   [ "$("$root1/usr/bin/core-a")" = "core-a 2-1" ] && \
   [ "$("$root1/usr/bin/libx")" = "libx 2-1" ] && \
   [ "$("$root1/usr/bin/added")" = "added 1-1" ] && \
   [ "$("$root1/usr/bin/sane-config")" = "config 2-1" ] && \
   [ "$("$root1/usr/bin/removed-later")" = "removed-later 1-1" ]; then
    sb_ok "G2 payload replaced moved/obsolete files, updated config and executables"
else
    sb_bad "G2 payload replaced moved/obsolete files, updated config and executables" "payload mismatch"
fi
report2="$(sb_spm --root "$root1" world report 2>&1 || true)"
orphan2="$(printf '%s\n' "$report2" | awk '/^Orphan candidates:/ { f = 1; next } f')"
if [ "$(printf '%s\n' "$orphan2" | sed '/^$/d')" = "  removed-later" ]; then
    sb_ok "world report lists only removed-later as orphan candidate after G2"
else
    sb_bad "world report lists only removed-later as orphan candidate after G2" "$report2"
fi
status2="$(sb_spm --root "$root1" status 2>&1 || true)"
if printf '%s\n' "$status2" | grep -q '^Sane-base: 2-1 (generation 2)$' && \
   printf '%s\n' "$status2" | grep -q '^Upgrade plan: none$' && \
   printf '%s\n' "$status2" | grep -q '^  removed-later$'; then
    sb_ok "status after G2 reports generation 2, no plan and removed-later orphan candidate"
else
    sb_bad "status after G2 reports generation 2, no plan and removed-later orphan candidate" "$status2"
fi

# -----------------------------------------------------------------------------
# 3. Rollback G2 -> G1 (chosen model: local-snapshot downgrade only)
# -----------------------------------------------------------------------------
section "3. Rollback G2 -> G1"
mapfile -t g1_archives < <(sb_gen_archives 1)
rc=0
sb_spm --root "$root1" upgrade "${g1_archives[@]}" > "$SB_TMP/rb-neg.out" 2> "$SB_TMP/rb-neg.err" || rc=$?
if [ "$rc" -ne 0 ] && \
   cat "$SB_TMP/rb-neg.out" "$SB_TMP/rb-neg.err" | grep -q 'requires --allow-downgrade' && \
   cat "$SB_TMP/rb-neg.out" "$SB_TMP/rb-neg.err" | grep -q 'core-a:2-1->1-1' && \
   [ "$(cat "$root1/var/lib/spm/installed/core-a/version")" = "2-1" ] && \
   [ "$(cat "$root1/etc/sane/config.conf")" = "sane-config=2" ] && \
   [ ! -d "$root1/var/lib/spm/plan" ]; then
    sb_ok "rollback without --allow-downgrade fails cleanly and changes nothing"
else
    sb_bad "rollback without --allow-downgrade fails cleanly and changes nothing" \
        "rc=$rc out=$(cat "$SB_TMP/rb-neg.out") err=$(cat "$SB_TMP/rb-neg.err")"
fi
sb_oracle_check "oracle still passes in G2 after rejected rollback" \
    "$root1" --expect-generation 2 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
rc=0
sb_spm --root "$root1" --allow-downgrade upgrade "${g1_archives[@]}" > "$SB_TMP/rb.out" 2> "$SB_TMP/rb.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'old: 2-1 (generation 2)' "$SB_TMP/rb.out" && \
   grep -q 'target: 1-1 (generation 1)' "$SB_TMP/rb.out" && \
   grep -q 'downgrade core-a 1-1 (old 2-1)' "$SB_TMP/rb.out" && \
   grep -q 'added 1-1 -> orphan-candidate' "$SB_TMP/rb.out"; then
    sb_ok "explicit --allow-downgrade rollback to G1 local snapshot"
else
    sb_bad "explicit --allow-downgrade rollback to G1 local snapshot" \
        "rc=$rc out=$(cat "$SB_TMP/rb.out") err=$(cat "$SB_TMP/rb.err")"
fi
sb_oracle_check "oracle passes after rollback to G1" \
    "$root1" --expect-generation 1 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
if [ -f "$root1/usr/share/core-a/old-layout.txt" ] && \
   [ ! -e "$root1/usr/share/core-a/new-layout" ] && \
   [ -f "$root1/usr/share/libx/v1-only.txt" ] && \
   [ ! -e "$root1/usr/share/libx/v2-only.txt" ] && \
   [ "$(cat "$root1/etc/sane/config.conf")" = "sane-config=1" ] && \
   [ "$("$root1/usr/bin/core-a")" = "core-a 1-1" ] && \
   [ "$("$root1/usr/bin/libx")" = "libx 1-1" ] && \
   [ "$("$root1/usr/bin/sane-config")" = "config 1-1" ] && \
   [ "$("$root1/usr/bin/added")" = "added 1-1" ]; then
    sb_ok "rollback restored G1 payload and kept added without auto-removal"
else
    sb_bad "rollback restored G1 payload and kept added without auto-removal" "payload mismatch"
fi
report_rb="$(sb_spm --root "$root1" world report 2>&1 || true)"
orphan_rb="$(printf '%s\n' "$report_rb" | awk '/^Orphan candidates:/ { f = 1; next } f')"
if [ "$(printf '%s\n' "$orphan_rb" | sed '/^$/d')" = "  added" ]; then
    sb_ok "world report after rollback lists the retained G2-only package as orphan candidate"
else
    sb_bad "world report after rollback lists the retained G2-only package as orphan candidate" "$report_rb"
fi

# -----------------------------------------------------------------------------
# 4. Upgrade again G1 -> G2, then G2 -> G3
# -----------------------------------------------------------------------------
section "4. Upgrade again G1 -> G2 -> G3"
rc=0
sb_spm --root "$root1" upgrade "${g2_archives[@]}" > "$SB_TMP/g2b.out" 2> "$SB_TMP/g2b.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'old: 1-1 (generation 1)' "$SB_TMP/g2b.out" && \
   grep -q 'target: 2-1 (generation 2)' "$SB_TMP/g2b.out"; then
    sb_ok "second G1 -> G2 upgrade"
else
    sb_bad "second G1 -> G2 upgrade" "rc=$rc out=$(cat "$SB_TMP/g2b.out") err=$(cat "$SB_TMP/g2b.err")"
fi
sb_oracle_check "oracle passes after the second G1 -> G2 upgrade" \
    "$root1" --expect-generation 2 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
mapfile -t g3_archives < <(sb_gen_archives 3)
rc=0
sb_spm --root "$root1" upgrade "${g3_archives[@]}" > "$SB_TMP/g3.out" 2> "$SB_TMP/g3.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'old: 2-1 (generation 2)' "$SB_TMP/g3.out" && \
   grep -q 'target: 3-1 (generation 3)' "$SB_TMP/g3.out" && \
   grep -q 'upgrade   added 2-1 (old 1-1)' "$SB_TMP/g3.out" && \
   grep -q 'upgrade   removed-later 2-1 (old 1-1)' "$SB_TMP/g3.out" && \
   grep -q 'upgrade   core-a 3-1 (old 2-1)' "$SB_TMP/g3.out" && \
   grep -q 'upgrade   config 3-1 (old 2-1)' "$SB_TMP/g3.out" && \
   grep -q 'keep      libx 2-1 (old 2-1)' "$SB_TMP/g3.out" && \
   grep -q 'keep      core-b 1-1 (old 1-1)' "$SB_TMP/g3.out"; then
    sb_ok "G2 -> G3 plan upgrades added, removed-later, core-a and config and keeps libx/core-b"
else
    sb_bad "G2 -> G3 plan upgrades added, removed-later, core-a and config and keeps libx/core-b" \
        "rc=$rc out=$(cat "$SB_TMP/g3.out") err=$(cat "$SB_TMP/g3.err")"
fi
sb_oracle_check "oracle passes after G2 -> G3 upgrade" \
    "$root1" --expect-generation 3 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"
if [ -f "$root1/usr/share/added/v2.txt" ] && \
   [ -f "$root1/usr/share/removed-later/v2.txt" ] && \
   [ "$(cat "$root1/etc/sane/config.conf")" = "sane-config=3" ] && \
   [ "$("$root1/usr/bin/core-a")" = "core-a 3-1" ] && \
   [ "$("$root1/usr/bin/added")" = "added 2-1" ] && \
   [ "$("$root1/usr/bin/removed-later")" = "removed-later 2-1" ] && \
   [ "$("$root1/usr/bin/libx")" = "libx 2-1" ] && \
   [ "$("$root1/usr/bin/sane-config")" = "config 3-1" ]; then
    sb_ok "G3 payload and executables report G3 versions"
else
    sb_bad "G3 payload and executables report G3 versions" "payload mismatch"
fi
status3="$(sb_spm --root "$root1" status 2>&1 || true)"
if printf '%s\n' "$status3" | grep -q '^Sane-base: 3-1 (generation 3)$' && \
   printf '%s\n' "$status3" | grep -A1 '^Orphan candidates:$' | grep -q '^  none$'; then
    sb_ok "status after G3 reports generation 3 and no orphan candidates"
else
    sb_bad "status after G3 reports generation 3 and no orphan candidates" "$status3"
fi

# -----------------------------------------------------------------------------
# 5. Adoption of an existing root
# -----------------------------------------------------------------------------
section "5. Adoption of an existing root"
install_members_only() {
    local root="$1" gen="$2"
    local -a archives=()
    local f
    for f in "$FIXTURE/gen$gen"/*.spm.tar.xz; do
        case "${f##*/}" in sane-base-*) continue ;; esac
        archives+=("$f")
    done
    sb_spm --root "$root" install "${archives[@]}"
}

# 5a exact versions, all members explicit world roots
adopt_exact="$SB_TMP/adopt-exact"
rc=0
install_members_only "$adopt_exact" 1 > "$SB_TMP/adopt-exact-install.out" 2> "$SB_TMP/adopt-exact-install.err" || rc=$?
if [ "$rc" -eq 0 ] && [ ! -d "$adopt_exact/var/lib/spm/installed/sane-base" ] && \
   [ "$(world_lines "$adopt_exact")" = "$(printf 'config\ncore-a\ncore-b\nlibx\nremoved-later')" ]; then
    sb_ok "existing root prepared with exact G1 members and no sane-base"
else
    sb_bad "existing root prepared with exact G1 members and no sane-base" \
        "rc=$rc world=$(world_lines "$adopt_exact" | tr '\n' ',') err=$(cat "$SB_TMP/adopt-exact-install.err")"
fi
core_a_id="$(stat -c '%i:%Y' "$adopt_exact/usr/bin/core-a")"
libx_big_id="$(stat -c '%i:%Y' "$adopt_exact/usr/lib/libx.so.1")"
mapfile -t g1_archives < <(sb_gen_archives 1)
rc=0
sb_spm --root "$adopt_exact" upgrade "${g1_archives[@]}" > "$SB_TMP/adopt-exact.out" 2> "$SB_TMP/adopt-exact.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'keep      core-a 1-1' "$SB_TMP/adopt-exact.out" && \
   grep -q 'keep      libx 1-1' "$SB_TMP/adopt-exact.out" && \
   grep -q "SUCCESS: Installed package 'sane-base' (1-1)" "$SB_TMP/adopt-exact.out" && \
   grep -q "Existing explicit world entry 'core-a' is a sane-base closure member; preserving it" "$SB_TMP/adopt-exact.err" && \
   [ "$(stat -c '%i:%Y' "$adopt_exact/usr/bin/core-a")" = "$core_a_id" ] && \
   [ "$(stat -c '%i:%Y' "$adopt_exact/usr/lib/libx.so.1")" = "$libx_big_id" ]; then
    sb_ok "adoption keeps exact members un-reinstalled, installs only sane-base and reports existing world entries"
else
    sb_bad "adoption keeps exact members un-reinstalled, installs only sane-base and reports existing world entries" \
        "rc=$rc out=$(tail -20 "$SB_TMP/adopt-exact.out") err=$(cat "$SB_TMP/adopt-exact.err")"
fi
sb_oracle_check "oracle passes after adoption of an exact root" \
    "$adopt_exact" --expect-generation 1 --expect-plan none \
    --expect-world config,core-a,core-b,libx,removed-later,sane-base \
    --check-host-tmp "$SB_HOST_TMP"
if [ "$(world_lines "$adopt_exact")" = "$(printf 'config\ncore-a\ncore-b\nlibx\nremoved-later\nsane-base')" ]; then
    sb_ok "adoption preserves the pre-existing world entries and adds sane-base"
else
    sb_bad "adoption preserves the pre-existing world entries and adds sane-base" \
        "world=$(world_lines "$adopt_exact" | tr '\n' ',')"
fi

# 5b exact versions, only one member explicitly in world
adopt_world="$SB_TMP/adopt-world"
install_members_only "$adopt_world" 1 >/dev/null 2>&1 || sb_bad "prepare adopt-world root" "install failed"
for m in config core-a libx removed-later; do
    sb_spm --root "$adopt_world" world remove "$m" >/dev/null 2>&1 || sb_bad "world remove $m" "failed"
done
rc=0
sb_spm --root "$adopt_world" upgrade "${g1_archives[@]}" > "$SB_TMP/adopt-world.out" 2> "$SB_TMP/adopt-world.err" || rc=$?
if [ "$rc" -eq 0 ] && \
   grep -q "Existing explicit world entry 'core-b' is a sane-base closure member; preserving it" "$SB_TMP/adopt-world.err" && \
   [ "$(world_lines "$adopt_world")" = "$(printf 'core-b\nsane-base')" ] && \
   grep -q 'keep      core-b 1-1' "$SB_TMP/adopt-world.out"; then
    sb_ok "adoption preserves a member that is already an explicit world root"
else
    sb_bad "adoption preserves a member that is already an explicit world root" \
        "rc=$rc world=$(world_lines "$adopt_world" | tr '\n' ',') err=$(cat "$SB_TMP/adopt-world.err")"
fi
sb_oracle_check "oracle passes after adoption with a world member" \
    "$adopt_world" --expect-generation 1 --expect-plan none \
    --expect-world core-b,sane-base --check-host-tmp "$SB_HOST_TMP"

# 5c mismatched version below target (core-a 0.9-1)
adopt_low="$SB_TMP/adopt-low"
{
    member_archives=()
    for f in "$FIXTURE/gen1"/*.spm.tar.xz; do
        case "${f##*/}" in core-a-*|sane-base-*) continue ;; esac
        member_archives+=("$f")
    done
    sb_spm --root "$adopt_low" install "${member_archives[@]}" "$FIXTURE/extra/core-a-0.9-1-x86_64.spm.tar.xz"
} >/dev/null 2>&1 || sb_bad "prepare adopt-low root" "install failed"
rc=0
sb_spm --root "$adopt_low" upgrade "${g1_archives[@]}" > "$SB_TMP/adopt-low.out" 2> "$SB_TMP/adopt-low.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'upgrade   core-a 1-1 (old 0.9-1)' "$SB_TMP/adopt-low.out" && \
   [ "$("$adopt_low/usr/bin/core-a")" = "core-a 1-1" ] && \
   [ "$("$adopt_low/usr/bin/libx")" = "libx 1-1" ]; then
    sb_ok "adoption upgrades a mismatched older member to the exact pin"
else
    sb_bad "adoption upgrades a mismatched older member to the exact pin" \
        "rc=$rc out=$(cat "$SB_TMP/adopt-low.out") err=$(cat "$SB_TMP/adopt-low.err")"
fi
sb_oracle_check "oracle passes after adopting a root with an older mismatched member" \
    "$adopt_low" --expect-generation 1 --expect-plan none \
    --expect-world config,core-a,core-b,libx,removed-later,sane-base \
    --check-host-tmp "$SB_HOST_TMP"

# 5d mismatched version above target (core-a 2-1 + libx 2-1)
adopt_high="$SB_TMP/adopt-high"
{
    member_archives=()
    for f in "$FIXTURE/gen1"/*.spm.tar.xz; do
        case "${f##*/}" in core-a-*|libx-*|sane-base-*) continue ;; esac
        member_archives+=("$f")
    done
    sb_spm --root "$adopt_high" install "${member_archives[@]}" \
        "$FIXTURE/gen2/libx-2-1-x86_64.spm.tar.xz" \
        "$FIXTURE/gen2/core-a-2-1-x86_64.spm.tar.xz"
} >/dev/null 2>&1 || sb_bad "prepare adopt-high root" "install failed"
core_a_high_sha="$(sha256sum "$adopt_high/usr/bin/core-a" | cut -d' ' -f1)"
rc=0
sb_spm --root "$adopt_high" upgrade "${g1_archives[@]}" > "$SB_TMP/adopt-high-neg.out" 2> "$SB_TMP/adopt-high-neg.err" || rc=$?
if [ "$rc" -ne 0 ] && \
   cat "$SB_TMP/adopt-high-neg.out" "$SB_TMP/adopt-high-neg.err" | grep -q 'requires --allow-downgrade' && \
   [ ! -d "$adopt_high/var/lib/spm/installed/sane-base" ] && \
   [ ! -d "$adopt_high/var/lib/spm/plan" ] && \
   [ "$(sha256sum "$adopt_high/usr/bin/core-a" | cut -d' ' -f1)" = "$core_a_high_sha" ] && \
   [ "$(cat "$adopt_high/var/lib/spm/installed/core-a/version")" = "2-1" ]; then
    sb_ok "adoption of a root with a newer mismatched member requires --allow-downgrade and changes nothing on refusal"
else
    sb_bad "adoption of a root with a newer mismatched member requires --allow-downgrade and changes nothing on refusal" \
        "rc=$rc out=$(cat "$SB_TMP/adopt-high-neg.out") err=$(cat "$SB_TMP/adopt-high-neg.err")"
fi
rc=0
sb_spm --root "$adopt_high" --allow-downgrade upgrade "${g1_archives[@]}" \
    > "$SB_TMP/adopt-high.out" 2> "$SB_TMP/adopt-high.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'downgrade core-a 1-1 (old 2-1)' "$SB_TMP/adopt-high.out" && \
   grep -q 'downgrade libx 1-1 (old 2-1)' "$SB_TMP/adopt-high.out" && \
   [ "$("$adopt_high/usr/bin/core-a")" = "core-a 1-1" ] && \
   [ "$("$adopt_high/usr/bin/libx")" = "libx 1-1" ]; then
    sb_ok "adoption with --allow-downgrade brings a mismatched newer member to the exact pin"
else
    sb_bad "adoption with --allow-downgrade brings a mismatched newer member to the exact pin" \
        "rc=$rc out=$(cat "$SB_TMP/adopt-high.out") err=$(cat "$SB_TMP/adopt-high.err")"
fi
sb_oracle_check "oracle passes after adopting a root with a newer mismatched member" \
    "$adopt_high" --expect-generation 1 --expect-plan none \
    --expect-world config,core-a,core-b,libx,removed-later,sane-base \
    --check-host-tmp "$SB_HOST_TMP"

# -----------------------------------------------------------------------------
# 6. Orphan report for removed-later vs world vs dependent
# -----------------------------------------------------------------------------
section "6. Orphan classification"
# 6a: removed-later still required by a non-base dependent package
orph_dep="$SB_TMP/orphan-dep"
sb_install_gen "$orph_dep" 1 >/dev/null 2>&1 || sb_bad "install G1 for orphan-dep" "failed"
sb_spm --root "$orph_dep" install "$FIXTURE/extra/user-removed-1-1-x86_64.spm.tar.xz" \
    >/dev/null 2>&1 || sb_bad "install user-removed" "failed"
mapfile -t g2_archives < <(sb_gen_archives 2)
rc=0
sb_spm --root "$orph_dep" plan "${g2_archives[@]}" > "$SB_TMP/orph-dep-plan.out" 2> "$SB_TMP/orph-dep-plan.err" || rc=$?
if [ "$rc" -eq 0 ] && \
   grep -q 'removed-later 1-1 -> retained: required by installed package(s): user-removed' "$SB_TMP/orph-dep-plan.out" && \
   [ ! -d "$orph_dep/var/lib/spm/plan" ]; then
    sb_ok "plan preview classifies removed-later as retained because user-removed depends on it (read-only)"
else
    sb_bad "plan preview classifies removed-later as retained because user-removed depends on it (read-only)" \
        "rc=$rc out=$(cat "$SB_TMP/orph-dep-plan.out") err=$(cat "$SB_TMP/orph-dep-plan.err")"
fi
rc=0
sb_spm --root "$orph_dep" upgrade "${g2_archives[@]}" > "$SB_TMP/orph-dep-up.out" 2> "$SB_TMP/orph-dep-up.err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$("$orph_dep/usr/bin/removed-later")" = "removed-later 1-1" ] && \
   [ "$("$orph_dep/usr/bin/user-removed")" = "user-removed 1-1" ]; then
    sb_ok "G2 upgrade keeps removed-later when a user package depends on it"
else
    sb_bad "G2 upgrade keeps removed-later when a user package depends on it" \
        "rc=$rc out=$(cat "$SB_TMP/orph-dep-up.out") err=$(cat "$SB_TMP/orph-dep-up.err")"
fi
sb_oracle_check "oracle passes after G2 with user-removed depending on removed-later" \
    "$orph_dep" --expect-generation 2 --expect-plan none \
    --expect-world sane-base,user-removed --check-host-tmp "$SB_HOST_TMP"
report_od="$(sb_spm --root "$orph_dep" world report 2>&1 || true)"
if [ -z "$(orphan_report_lines "$report_od")" ] && \
   printf '%s\n' "$report_od" | grep -q '^Orphan candidates:$'; then
    sb_ok "world report has no orphan candidate when removed-later is retained by a dependent"
else
    sb_bad "world report has no orphan candidate when removed-later is retained by a dependent" "$report_od"
fi

# 6b: removed-later explicitly listed in world
orph_world="$SB_TMP/orphan-world"
sb_install_gen "$orph_world" 1 >/dev/null 2>&1 || sb_bad "install G1 for orphan-world" "failed"
sb_spm --root "$orph_world" world add removed-later >/dev/null 2>&1 || \
    sb_bad "world add removed-later" "failed"
rc=0
sb_spm --root "$orph_world" plan "${g2_archives[@]}" > "$SB_TMP/orph-world-plan.out" 2> "$SB_TMP/orph-world-plan.err" || rc=$?
if [ "$rc" -eq 0 ] && \
   grep -q 'removed-later 1-1 -> retained: explicitly listed in world' "$SB_TMP/orph-world-plan.out"; then
    sb_ok "plan preview classifies removed-later as retained when it is an explicit world root"
else
    sb_bad "plan preview classifies removed-later as retained when it is an explicit world root" \
        "rc=$rc out=$(cat "$SB_TMP/orph-world-plan.out") err=$(cat "$SB_TMP/orph-world-plan.err")"
fi
sb_spm --root "$orph_world" upgrade "${g2_archives[@]}" >/dev/null 2>&1 || \
    sb_bad "upgrade orphan-world to G2" "failed"
sb_oracle_check "oracle passes after G2 with removed-later in world" \
    "$orph_world" --expect-generation 2 --expect-plan none \
    --expect-world removed-later,sane-base --check-host-tmp "$SB_HOST_TMP"
report_ow="$(sb_spm --root "$orph_world" world report 2>&1 || true)"
if [ -z "$(orphan_report_lines "$report_ow")" ] && \
   printf '%s\n' "$report_ow" | grep -q '^Orphan candidates:$'; then
    sb_ok "world report has no orphan candidate when removed-later is an explicit world root"
else
    sb_bad "world report has no orphan candidate when removed-later is an explicit world root" "$report_ow"
fi

# 6c: user package depending on a remaining member (libx)
orph_libx="$SB_TMP/orphan-libx"
sb_install_gen "$orph_libx" 1 >/dev/null 2>&1 || sb_bad "install G1 for orphan-libx" "failed"
sb_spm --root "$orph_libx" install "$FIXTURE/extra/user-libx-1-1-x86_64.spm.tar.xz" \
    >/dev/null 2>&1 || sb_bad "install user-libx" "failed"
sb_spm --root "$orph_libx" upgrade "${g2_archives[@]}" >/dev/null 2>&1 || \
    sb_bad "upgrade orphan-libx to G2" "failed"
sb_oracle_check "oracle passes after G2 with user-libx depending on libx" \
    "$orph_libx" --expect-generation 2 --expect-plan none \
    --expect-world sane-base,user-libx --check-host-tmp "$SB_HOST_TMP"
report_ol="$(sb_spm --root "$orph_libx" world report 2>&1 || true)"
orphan_ol="$(printf '%s\n' "$report_ol" | awk '/^Orphan candidates:/ { f = 1; next } f')"
if [ "$(printf '%s\n' "$orphan_ol" | sed '/^$/d')" = "  removed-later" ] && \
   [ "$("$orph_libx/usr/bin/user-libx")" = "user-libx 1-1" ] && \
   [ "$("$orph_libx/usr/bin/libx")" = "libx 2-1" ]; then
    sb_ok "world report lists only removed-later as orphan; libx stays needed by user-libx"
else
    sb_bad "world report lists only removed-later as orphan; libx stays needed by user-libx" "$report_ol"
fi

# -----------------------------------------------------------------------------
# 7. Oracle negative controls: deliberate damage must be detected
# -----------------------------------------------------------------------------
section "7. Oracle negative controls"
oracle_base="$SB_TMP/oracle-base"
sb_install_gen "$oracle_base" 1 >/dev/null 2>&1 || sb_bad "prepare oracle base root" "failed"
sb_oracle_check "oracle passes on the untouched base root" \
    "$oracle_base" --expect-generation 1 --expect-world sane-base --expect-plan none \
    --check-host-tmp "$SB_HOST_TMP"

neg_case() {
    local label="$1" pattern="$2" mutate="$3"
    local dir="$SB_TMP/neg-$label"
    rm -rf "$dir"
    cp -a "$oracle_base" "$dir"
    if ! (cd "$dir" && eval "$mutate"); then
        sb_bad "oracle detects $label (mutation failed)" "$pattern"
        return
    fi
    local out rc=0
    out="$(sb_oracle "$dir" --expect-generation 1 --expect-world sane-base --expect-plan none 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qF "$pattern"; then
        sb_ok "oracle detects $label"
    else
        sb_bad "oracle detects $label" "rc=$rc missing='$pattern' out=$(printf '%s\n' "$out" | tail -8)"
    fi
}

neg_case "tampered file content" "content hash mismatch" \
    "printf 'tampered\\n' > usr/bin/core-a"
neg_case "missing owned file" "owned path missing on disk" \
    "rm -f usr/share/libx/data.txt"
neg_case "wrong file mode" "mode mismatch" \
    "chmod 600 usr/bin/core-a"
neg_case "wrong symlink target" "symlink target mismatch" \
    "ln -sfn core-b usr/bin/core-a-link"
neg_case "missing providers entry" "owned file missing from providers" \
    "grep -v -F '/usr/share/core-a/old-layout.txt' var/lib/spm/providers > var/lib/spm/providers.new && mv var/lib/spm/providers.new var/lib/spm/providers"
neg_case "duplicate providers owner" "providers path has exactly one owner" \
    "printf '/usr/bin/core-a\\tlibx\\n' >> var/lib/spm/providers"
neg_case "stale rdeps entry" "rdeps does not match rebuilt dependency index" \
    "printf 'ghost\\tlibx\\n' > var/lib/spm/rdeps/ghost"
neg_case "world changed" "world contains exactly the expected explicit roots" \
    "printf 'core-b\\n' >> var/lib/spm/world"
neg_case "stale staging dir" "staging is empty" \
    "mkdir -p var/lib/spm/staging/tx-fake-1"
neg_case "stray temp file in db" "no temp/stray entries in db directory" \
    "touch var/lib/spm/.plan.new.123"
neg_case "broken dependency constraint" "installed dependency constraints are satisfied" \
    "sed -i 's/^libx>=1-1\$/libx>=3-1/' var/lib/spm/installed/core-a/depends"
neg_case "tampered installed sha256" "content hash mismatch vs installed record" \
    "sed -i 's/^[0-9a-f]\\{64\\}  usr\\/bin\\/core-a\$/0000000000000000000000000000000000000000000000000000000000000000  usr\\/bin\\/core-a/' var/lib/spm/installed/core-a/sha256"
neg_case "files.list drift" "files.list does not match fixture payload" \
    "printf '/usr/bin/ghost\\n' >> var/lib/spm/installed/core-a/files.list"

sb_summary
