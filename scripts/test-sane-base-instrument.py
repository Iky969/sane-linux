#!/usr/bin/env python3
"""Build a test-only instrumented copy of scripts/spm with crash hooks.

Production scripts/spm must never contain the SPM_TEST_CRASH_* environment
hooks: an inherited environment variable in another process could otherwise
abort a real transaction. The crash matrix instead generates an instrumented
copy in the suite's temporary directory. Generation is fail-closed: every
insertion anchor must exist exactly as expected, otherwise it exits nonzero.

Usage:
  python3 scripts/test-sane-base-instrument.py --src scripts/spm --out FILE
  python3 scripts/test-sane-base-instrument.py --check-clean --src scripts/spm
"""
from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

HOOK_FUNCTION = '''# Recover leftover journals from interrupted power cuts or crashes
# %%% TEST-ONLY INSTRUMENTATION START %%%
# Deterministic crash point for tests (no effect unless SPM_TEST_CRASH_AT is
# set): lets the suite kill a transaction exactly at a phase boundary.
spm_test_crash() {
    [ "${SPM_TEST_CRASH_AT:-}" = "$1" ] || return 0
    # Only a test rootfs may trigger this: a normal installation has no marker.
    [ -f "${TARGET_ROOT}/.spm-test-root" ] || return 0
    case "${SPM_TEST_CRASH_MODE:-exit}" in
        kill) kill -KILL $$ ;;
        int) kill -INT $$ ;;
        term) kill -TERM $$ ;;
        pause)
            log "SPM_TEST_CRASH pause at $1; waiting for power loss"
            sleep 300
            ;;
    esac
    exit 137
}
# %%% TEST-ONLY INSTRUMENTATION END %%%
'''

FUNC_ANCHOR = "# Recover leftover journals from interrupted power cuts or crashes\n"

# Hooks inserted before or after an exact, unique line.
INSERT_AFTER_LINE = [
    ('        phase="applying"', '        spm_test_crash upgrade-phase-applying'),
    ('            plan_reboot_entry_for_action "$action" "$name" "$full" "$old_full"', '            spm_test_crash "upgrade-after-$name"'),
    ('    # sane-base is always applied last and is the generation commit record.', '    spm_test_crash upgrade-before-sane-base'),
    ('        plan_reboot_entry_for_action "$sb_action" "$sb_name" "$sb_full" "$sb_old"', '        spm_test_crash upgrade-after-sane-base'),
    ('    plan_set_or_die phase sane-base-recorded', '    spm_test_crash upgrade-phase-sane-base-recorded'),
    ('    plan_set_or_die phase "done"', '    spm_test_crash upgrade-phase-done'),
    ('    fsync_exec_paths "$SPM_DB_DIR" >/dev/null 2>&1 || warn "finalized plan cleanup durability barrier failed"', '    spm_test_crash upgrade-after-plan-cleanup'),
    ('    commit_plan_dir "$BUILD_WORK_DIR"', '    spm_test_crash upgrade-planned'),
    ('    tar -C "$STAGING_DIR" --no-same-owner -xf "$archive_file"', '    spm_test_crash apply-post-extract'),
    ('        file_commit_idx=$((file_commit_idx + 1))', '        spm_test_crash "apply-file-${pkg_name}-${file_commit_idx}"'),
    ('    log "Step 6/6: Committing metadata to database..."', '    spm_test_crash post-files'),
    ('    fsync_list_add "$INSTALLED_DIR" || durability_abort "database switch"', '    spm_test_crash post-installed-record'),
    ('    fsync_list_flush_require "removal journal preparation"', '    spm_test_crash remove-prep'),
    ('    fsync_list_flush_require "removal database detach"', '    spm_test_crash remove-post-detach'),
    ('                moved=$((moved + 1))', '                spm_test_crash "remove-trash-$moved"'),
]

INSERT_BEFORE_LINE = [
    ('    tar -C "$STAGING_DIR" --no-same-owner -xf "$archive_file"', '    spm_test_crash apply-pre-extract'),
    ('    rm -rf "$pkg_installed_dir" || rollback_transaction', '    spm_test_crash remove-mid-detach'),
]

# Exact-text replacements (each old block must occur exactly once).
REPLACE_EXACT = [
    (
        '''                    warn "rollback replay preserved externally modified path: $r_rdst"
                    ROLLBACK_INCOMPLETE=true
                    rloop_rc=1
                    continue
''',
        '''                    warn "rollback replay preserved externally modified path: $r_rdst"
                    ROLLBACK_INCOMPLETE=true
                    spm_test_crash rollback-mid
                    rloop_rc=1
                    continue
''',
    ),
    (
        '''                    if [ ! -L "$r_rdst" ] && [ -f "$r_rdst" ]; then
                        fsync_list_add "$r_rdst" || {
                            rollback_fail "$r_brel"
                            rloop_rc=1
                        }
                    fi
                fi
''',
        '''                    if [ ! -L "$r_rdst" ] && [ -f "$r_rdst" ]; then
                        fsync_list_add "$r_rdst" || {
                            rollback_fail "$r_brel"
                            rloop_rc=1
                        }
                    fi
                    spm_test_crash rollback-mid
                fi
''',
    ),
    (
        '''    abort_if_lock_lost "install commit sentinel"
    IN_TRANSACTION=false

    # Mark the commit decision unresolved BEFORE publishing .committed. If
''',
        '''    abort_if_lock_lost "install commit sentinel"
    IN_TRANSACTION=false
    spm_test_crash post-db

    # Mark the commit decision unresolved BEFORE publishing .committed. If
''',
    ),
    (
        '''        leave_for_recovery "cannot persist commit-uncertain marker"
    fi
    abort_if_lock_lost "install commit sentinel"
''',
        '''        leave_for_recovery "cannot persist commit-uncertain marker"
    fi
    spm_test_crash commit-marker
    abort_if_lock_lost "install commit sentinel"
''',
    ),
    (
        '''        leave_for_recovery "cannot persist removal commit-uncertain marker"
    fi
    abort_if_lock_lost "removal commit sentinel"
''',
        '''        leave_for_recovery "cannot persist removal commit-uncertain marker"
    fi
    spm_test_crash commit-marker
    abort_if_lock_lost "removal commit sentinel"
''',
    ),
    (
        '''        leave_for_recovery "cannot create commit sentinel"
    fi
    # The sentinel decides commit. If its fsync fails, revert it to a live
''',
        '''        leave_for_recovery "cannot create commit sentinel"
    fi
    spm_test_crash commit-sentinel
    # The sentinel decides commit. If its fsync fails, revert it to a live
''',
    ),
    (
        '''        leave_for_recovery "cannot create removal commit sentinel"
    fi
    if ! fsync_exec_paths "$STAGING_DIR/.committed" "$STAGING_DIR"; then
''',
        '''        leave_for_recovery "cannot create removal commit sentinel"
    fi
    spm_test_crash commit-sentinel
    if ! fsync_exec_paths "$STAGING_DIR/.committed" "$STAGING_DIR"; then
''',
    ),
    (
        '''    rm -f "$STAGING_DIR/.commit-uncertain" 2>/dev/null || true

    # Record reboot-required BEFORE cleanup removes the staging tree (see the
''',
        '''    rm -f "$STAGING_DIR/.commit-uncertain" 2>/dev/null || true
    spm_test_crash remove-post-commit

    # Record reboot-required BEFORE cleanup removes the staging tree (see the
''',
    ),
    (
        '''    mv -fT "${tmp_providers}.sorted" "$PROVIDERS_FILE" || rollback_transaction
    fsync_list_add "$SPM_DB_DIR" || durability_abort "database switch"
''',
        '''    mv -fT "${tmp_providers}.sorted" "$PROVIDERS_FILE" || rollback_transaction
    fsync_list_add "$SPM_DB_DIR" || durability_abort "database switch"
    spm_test_crash post-providers
''',
    ),
    (
        '''        fsync_list_flush_require "trash payload removal"
        rm -f "$tmp_sorted_rem"
    fi


    # Persist the reboot intent for the removed version inside the transaction
''',
        '''        fsync_list_flush_require "trash payload removal"
        rm -f "$tmp_sorted_rem"
    fi

    spm_test_crash remove-post-trash

    # Persist the reboot intent for the removed version inside the transaction
''',
    ),
]

def replace_exact(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise SystemExit(
            f"instrument: {label} matched {count} times (expected 1)"
        )
    return text.replace(old, new, 1)


def insert_line(text: str, line: str, hook: str, before: bool, label: str) -> str:
    # Match the exact line including its trailing newline.
    needle = line + "\n"
    lines = text.splitlines(keepends=True)
    matches = [i for i, ln in enumerate(lines) if ln == needle]
    if len(matches) != 1:
        raise SystemExit(
            f"instrument: {label} line matched {len(matches)} times (expected 1): {line!r}"
        )
    idx = matches[0]
    if before:
        lines.insert(idx, hook + "\n")
    else:
        lines.insert(idx + 1, hook + "\n")
    return "".join(lines)


def instrument(src: str) -> str:
    out = src
    if out.count(FUNC_ANCHOR) != 1:
        raise SystemExit("instrument: function anchor not found exactly once")
    out = out.replace(FUNC_ANCHOR, HOOK_FUNCTION, 1)
    for i, (line, hook) in enumerate(INSERT_BEFORE_LINE):
        out = insert_line(out, line, hook, True, f"before[{i}]")
    for i, (line, hook) in enumerate(INSERT_AFTER_LINE):
        out = insert_line(out, line, hook, False, f"after[{i}]")
    for i, (old, new) in enumerate(REPLACE_EXACT):
        out = replace_exact(out, old, new, f"replace[{i}]")
    hook_calls = sum(
        1 for ln in out.splitlines() if ln.strip().startswith("spm_test_crash ")
    )
    if hook_calls < 20:
        raise SystemExit(f"instrument: only {hook_calls} hook calls inserted")
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default=str(Path(__file__).resolve().parent / "spm"))
    ap.add_argument("--out", default="")
    ap.add_argument("--check-clean", action="store_true")
    args = ap.parse_args()
    src = Path(args.src).read_text()
    if args.check_clean:
        forbidden = ("SPM_TEST_CRASH", "spm_test_crash", ".spm-test-root")
        found = [tok for tok in forbidden if tok in src]
        if found:
            print(
                "ERROR: production spm contains test-only crash hooks: "
                + ", ".join(found),
                file=sys.stderr,
            )
            return 1
        print("OK: production spm contains no crash hooks")
        return 0
    if not args.out:
        ap.error("--out is required unless --check-clean is used")
    inst = instrument(src)
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(inst)
    os.chmod(out_path, 0o755)
    calls = [ln.strip() for ln in inst.splitlines() if ln.strip().startswith("spm_test_crash ")]
    print(f"instrumented spm written to {out_path} ({len(calls)} hook calls)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
