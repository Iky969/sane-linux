# Parser fuzz harness

`tests/fuzz/fuzz_parse.c` is a libFuzzer-style driver (no libFuzzer needed) for
ninit's input parsers. `scripts/fuzz-parsers.sh` builds it with
AddressSanitizer + UndefinedBehaviorSanitizer (+ LeakSanitizer) and feeds it a
fixed set of generated inputs, a deterministic mutation loop and a seed corpus.

Everything here is a test artifact: no production code is built or changed.

## Running

```sh
make fuzz                  # or: sh ./scripts/fuzz-parsers.sh
```

Exit codes: `0` pass, `1` failure, `77` skip (the compiler has no ASan/UBSan).
The default run is short and CI-friendly.

| Variable | Default | Purpose |
|---|---|---|
| `CC` | `gcc` | compiler (must support `-fsanitize=address,undefined`) |
| `MUT_SEED` | `12345` | seed of the deterministic token/corpus mutation LCG |
| `MUT_ITERS` | `2000` | token-mutation iterations |
| `MUT_START` | `0` | first token-mutation iteration (replay) |
| `CORPUS_ITERS` | `64` | byte-mutation iterations per corpus seed |
| `CORPUS_DIR` | `tests/fuzz/corpus` | seed corpus root |
| `FUZZ_REPRO` | temp dir | where the driver saves the first failing mutation input |

For a longer soak, raise the iteration counts, e.g.:

```sh
MUT_ITERS=200000 CORPUS_ITERS=2000 make fuzz
```

## Driver modes

`fuzz_parse <mode> <arg>`:

| Mode | Target |
|---|---|
| `config <file>` | `parse_config()` + `validate_dependencies()` + `sort_services()` |
| `fstab <file>` | `mount_fstab()` end-to-end (mount/mkdir/chmod are stubs) |
| `initctl <file>` | `initctl_parse_next()` against a streaming reference model |
| `readline <file>` | `read_line_checked()` against a byte-exact model |
| `mutate <seed> <iters> [start]` | token soup through every parser |
| `mutate-file <file> <seed> <iters>` | byte mutations of a corpus seed through every parser |
| `verify <unused>` | deterministic contract assertions |

`mount_fstab()` is executed for real, but the driver redirects `mount(2)`,
`mkdir(2)` and `chmod(2)` to recording stubs, so arbitrary fstab input never
touches the host. `NINIT_FUZZ` disables state-file writes for the same reason.

## Invariants

A mode does not pass just because it did not crash. The driver checks, among
others:

- config: service table bounds/termination/uniqueness, option ranges, and that
  the topological sort agrees with an independent Kahn cycle oracle and puts
  every dependency before its dependent.
- fstab: mount/skip/duplicate decisions match a model of `mount_fstab()`, the
  root mountpoint is never recorded, `g_seen_mnt` is unique, and flag tokens
  never leak into the `data` argument.
- initctl: output equals the reference model across a representative matrix of
  chunk sizes (1, 2, 3, 7, 37, 64, 1024), buffer sizes (2, 3, 16, 64,
  `MAX_LINE`) and `max_cmds` (1/3/16); overlong lines are discarded wholesale
  and never smuggle their tail; state-buffer canaries stay intact.
- readline: stored bytes, `overlong` and `has_nul` match a byte-exact model of
  the CRLF rule (a CRLF terminator is not content, a lone CR is), lines of
  exactly `size - 1` bytes are accepted, `size < 2` consumes nothing, the
  buffer canary behind `size` stays intact, and an overlong line is consumed
  wholly (its tail cannot reappear as a phantom line).

Violations print `FUZZ INVARIANT: ...` and fail the run.

## Corpus

`tests/fuzz/corpus/<mode>/<file>` holds one seed per file; the script runs each
seed through its mode and then byte-mutates it with `mutate-file`.

```
corpus/
  config/    init.conf seeds (valid, edge cases, limits, binary/overlong)
  fstab/     full fstab lines (options, duplicates, escapes, binary)
  initctl/   command streams (overflow, NULs, unterminated tail)
  readline/  mixed line lengths around MAX_LINE, NUL bytes
```

Add a seed by dropping a file in the matching directory (keep it small). Seeds
are copied and `chmod 0644`'d before parsing because ninit refuses
group/world-writable configuration files.

## Replaying a failure

When an iteration violates an invariant the driver writes that iteration's
input to `$FUZZ_REPRO` (plus a `.meta` sidecar with mode/seed/iteration), stops
the mutation loop, and the script hex-dumps the file. The path defaults to
`${TMPDIR:-/tmp}/ninit-fuzz-repro.<pid>` and may be preset by the caller (the
script's EXIT trap only removes its own work directory).

Build the driver the same way the script does, then replay the saved bytes:

```sh
gcc -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined \
    tests/fuzz/fuzz_parse.c -o /tmp/fuzz_parse

# meta says mode=mutate: replay the seed and the failing iteration
FUZZ_REPRO=./repro /tmp/fuzz_parse mutate <seed> <iteration+1> 0

# meta says mode=mutate-file: same seed file, seed and failing iteration
FUZZ_REPRO=./repro /tmp/fuzz_parse mutate-file <corpus-file> <seed> <iteration+1>
```

`scripts/fuzz-parsers.sh` can also replay token mutations directly with
`MUT_SEED=<seed> MUT_START=<iteration>`, but the driver invocation above is the
exact replay and also covers the corpus modes.

Seeds larger than `MUT_BUF - 1` bytes are truncated before mutation; the
current corpus fits.

## Extending the harness

- New invariant helper: add a `CHECK`-based function in `fuzz_parse.c` and call
  it from the matching mode runner (`run_config_file`, `run_fstab_file`,
  `run_initctl_case`, `run_readline`, ...).
- New deterministic contract: add a case to `run_verify_checks()` (it runs via
  the `verify` mode).
- New mutation grammar: extend `mut_tokens[]` (token soup) or the operators in
  `mutate_file_input()`.
- New parser target: add a mode to `main()` and a `run_case ...` line to the
  script; keep the no-side-effects rule (stub syscalls instead of calling them).
