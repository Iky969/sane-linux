# ninit -- minimal init system (PID 1)
#
#   make            build static binary ./ninit  (flags from scripts/ninit-cflags.sh:
#                   -static -O2 -Wall -Wextra -Werror -fstack-protector-strong
#                   -Wformat=2 -D_FORTIFY_SOURCE=2)
#   make ninit-test build the test binary (production flags + -DNINIT_TESTING)
#   make static-pie build the opt-in static-PIE binary ./ninit-static-pie
#                   (-static-pie -fPIE; the toolchain is probed and an
#                   unsupported one fails with a clear message)
#   make test       test PID 1 in temporary chroot with ./ninit-test: all 13
#                   TEST_SCRIPTS suites (8 root-required + 5 unprivileged)
#   make rootfs     build minimal distro rootfs + initramfs (static busybox,
#                   ninit as /sbin/init; see doc/distro-builder.md)
#   make qemu       boot rootfs in QEMU (requires qemu-system-x86)
#   make integration  cross-layer integration test fstab<->kernel<->services
#                   via one real QEMU boot (requires root + qemu-system-x86)
#   make test-panic  kernel-panic regression suite (QEMU; requires root + qemu)
#   make test-lifecycle  boot/account lifecycle scenarios in QEMU (requires
#                   root, QEMU, losetup and a built disk image)
#   make fuzz       ASan+UBSan fuzz harness for config/fstab/initctl parsers
#   make lint       run pattern/format linters + ShellCheck production-script gate
#                   (SC3043 local and SC3013 -ef are documented exclusions;
#                    info/style severities are not gated)
#   make packages   build all base S.A.N.E distro packages (.spm.tar.xz)
#   make test-pkg   run package builder test suite
#   make clean      remove built binary
#   make clean-distro remove distro build artifacts
#
# Requires: build-essential + busybox-static (busybox used as /bin/sh in test rootfs).
# CC=musl-gcc is rejected by the hardening probe: musl accepts
# -D_FORTIFY_SOURCE but does not implement it, and this build refuses to
# silently drop hardening. Use a glibc toolchain for release binaries.
# Zero-warning gate: -Werror is enabled alongside -Wall/-Wextra and every
# hardening flag; scripts/ninit-cflags.sh is the single source for both this
# Makefile and packages/ninit/build.sh.

CC     = gcc
# Both CFLAGS and NINIT_CFLAGS are fixed with override: even
# `make CFLAGS=...` or `make NINIT_CFLAGS=...` cannot replace the canonical set,
# so a successful hardening probe always describes the binary that is actually
# built. The shared script is the only place flags live. EXTRA_CFLAGS is
# deliberately not honoured: an appended flag could silently undo hardening
# (e.g. -fno-stack-protector). For local additions use `make CC="gcc -g"`.
override NINIT_CFLAGS := $(shell sh ./scripts/ninit-cflags.sh)
override CFLAGS := $(NINIT_CFLAGS)
BIN    ?= ninit
TESTBIN ?= ninit-test
STATIC_PIEBIN ?= ninit-static-pie
# Recursive (=) so the flags are only produced when the target is used and the
# default build never depends on the static-PIE mode. override for the same
# reason as NINIT_CFLAGS: a command-line STATIC_PIE_CFLAGS= must not replace the
# canonical set while the probe still validates it.
override STATIC_PIE_CFLAGS = $(shell sh ./scripts/ninit-cflags.sh --static-pie)
SRC    ?= ninit.c
# Unity-phase modules are included by $(SRC); list them so edits to a module
# still trigger a rebuild instead of leaving a stale binary behind.
MODULES := $(wildcard ninit_*.c)

all: $(BIN)

$(BIN): $(SRC) $(MODULES) scripts/ninit-cflags.sh Makefile
	@sh ./scripts/ninit-cflags.sh --check $(CC) >/dev/null
	$(CC) $(CFLAGS) -MMD -MP -MF $(basename $@).d -o $@ $<

# Test binary. -DNINIT_TESTING compiles in the NINIT_CGROUP_BASE override so each
# suite can isolate its cgroups in a per-run subtree instead of the host's
# /sys/fs/cgroup/ninit. The override is deliberately ABSENT from the production
# binary ($(BIN)): an exported environment variable must not be able to redirect
# PID 1's cgroup operations. Every suite run by `make test` therefore uses this
# binary via BIN=./$(TESTBIN); a suite handed the production binary would lose
# isolation, which the cgroup guard at the end of `test` catches.
$(TESTBIN): $(SRC) $(MODULES) scripts/ninit-cflags.sh Makefile
	@sh ./scripts/ninit-cflags.sh --check $(CC) >/dev/null
	$(CC) $(CFLAGS) -MMD -MP -MF $(basename $@).d -DNINIT_TESTING -o $@ $<

# Opt-in static PIE build. The default `make` and `make ninit-test` keep the
# plain -static flags. The probe runs first: a toolchain that cannot produce a
# hardened static PIE fails with a clear message instead of silently linking
# something else.
static-pie: $(STATIC_PIEBIN)

$(STATIC_PIEBIN): $(SRC) $(MODULES) scripts/ninit-cflags.sh Makefile
	@sh ./scripts/ninit-cflags.sh --check-static-pie $(CC) >/dev/null
	$(CC) $(STATIC_PIE_CFLAGS) -MMD -MP -MF $(basename $@).d -o $@ $<

# Static UBSan build. Static linking is required: the chroot-based suites copy
# this binary into a minimal rootfs that has no sanitizer runtime libraries.
# ASan cannot be used here for that reason; see scripts/test-ubsan.sh.
UBSANBIN ?= ninit-ubsan
ubsan: $(SRC) $(MODULES)
	$(CC) -static -O1 -g -Wall -Werror -fsanitize=undefined \
		-fno-omit-frame-pointer -DNINIT_TESTING -MMD -MP \
		-MF $(UBSANBIN).d -o $(UBSANBIN) $<

DEPS := $(basename $(BIN)).d $(basename $(TESTBIN)).d $(basename $(UBSANBIN)).d $(basename $(STATIC_PIEBIN)).d
-include $(DEPS)

TEST_SCRIPTS := scripts/smoke-test.sh scripts/test-sigterm.sh scripts/test-config.sh \
                scripts/test-init-conf.sh \
                scripts/test-qemu-report.sh scripts/test-spawn-failure.sh \
                scripts/test-cgroup-limits.sh scripts/test-respawn-cleanup.sh \
                scripts/test-state-machine.sh scripts/test-accounts.sh \
                scripts/test-network.sh scripts/test-network-fault.sh \
                scripts/test-reliability.sh scripts/test-zombie-reap-500.sh

test: prebuilt $(TESTBIN)
	@PRE_CGROUPS=$$(ls -d /sys/fs/cgroup/ninit* 2>/dev/null || true); \
	for t in $(TEST_SCRIPTS); do BIN=./$(TESTBIN) sh ./$$t || exit 1; done; \
	POST_CGROUPS=$$(ls -d /sys/fs/cgroup/ninit* 2>/dev/null || true); \
	if [ "$$PRE_CGROUPS" != "$$POST_CGROUPS" ]; then \
		echo "FAIL: new lingering cgroups detected in /sys/fs/cgroup/ninit*:" >&2; \
		echo "Before: $$PRE_CGROUPS" >&2; \
		echo "After : $$POST_CGROUPS" >&2; \
		exit 1; \
	fi

rootfs: prebuilt
	sh ./scripts/build-rootfs.sh

qemu: rootfs
	sh ./scripts/run-qemu.sh

integration: $(BIN)
	sh ./scripts/test-integration.sh

test-panic: $(BIN) $(TESTBIN)
	@rc=0; BIN=./$(TESTBIN) sh ./scripts/test-kernel-panic-specific.sh || rc=$$?; \
	if [ $$rc -eq 77 ]; then \
		if [ "$${CI:-}" = "true" ] || [ "$${CI:-}" = "1" ]; then \
			echo "FAIL: test-panic skipped in CI (exit 77 forbidden)" >&2; exit 1; \
		fi; \
		echo "SKIP: test-panic (no QEMU/kernel/initramfs)"; exit 0; \
	fi; \
	exit $$rc

fuzz test-fuzz:
	@rc=0; sh ./scripts/fuzz-parsers.sh || rc=$$?; \
	if [ $$rc -eq 77 ]; then \
		if [ "$${CI:-}" = "true" ] || [ "$${CI:-}" = "1" ]; then \
			echo "FAIL: fuzz skipped in CI (exit 77 forbidden)" >&2; exit 1; \
		fi; \
		echo "SKIP: fuzz-parsers (sanitizer unsupported)"; exit 0; \
	fi; \
	exit $$rc

clean:
	rm -f $(BIN) $(TESTBIN) $(UBSANBIN) $(STATIC_PIEBIN) $(DEPS)

clean-distro:
	rm -rf distro/rootfs distro/build distro/cache distro/packages distro/initramfs.cpio.gz \
	       distro/sane.img distro/qemu-console.log distro/qemu.log distro/qemu-image*.log

lint:
	python3 ./scripts/lint-log-patterns.py
	python3 ./scripts/verify-format-strings.py
	python3 ./scripts/check-tracked-binaries.py
	sh ./scripts/check-ninit-hardening-flags.sh
	$(MAKE) lint-shell

# Real, failing gate over the 13 production shell scripts. Test, smoke, fuzz
# and Python helpers are intentionally NOT included. -S warning gates warnings
# only (info/style are not gated). SC3043 (local) and SC3013 (-ef) are excluded
# because they are undefined in strict POSIX sh yet supported by every target
# shell: dash, ash and BusyBox sh. Any other warning must fail the build.
lint-shell:
	shellcheck -S warning -e SC3043,SC3013 \
		scripts/build-package.sh scripts/build-rootfs.sh scripts/make-image.sh \
		scripts/provision-accounts.sh scripts/run-qemu.sh scripts/sane-account-recovery \
		scripts/sane-accounts scripts/sane-firstboot scripts/sane-install.sh \
		scripts/sane-reliability scripts/sane-base-gen.sh scripts/spm \
		scripts/publish-repo.sh \
		packages/ninit/x/usr/bin/sane-net packages/ninit/x/usr/bin/sane-ctl

prebuilt:
	sh ./scripts/fetch-prebuilt-packages.sh

packages: prebuilt $(BIN)
	bash ./packages/build-all.sh

clawrza:
	bash ./packages/clawrza-build-all.sh

test-accounts: prebuilt
	sh ./scripts/test-accounts.sh

test-pkg: prebuilt
	bash ./scripts/test-build-package.sh

test-network: prebuilt
	sh ./scripts/test-network.sh

test-reliability: prebuilt
	sh ./scripts/test-reliability.sh

test-network-fault: prebuilt
	sh ./scripts/test-network-fault.sh

test-build-rootfs: prebuilt
	sh ./scripts/test-build-rootfs.sh

test-spm: prebuilt
	bash ./scripts/test-spm.sh

test-spm-deps:
	bash ./scripts/test-spm-deps.sh

test-repo:
	sh ./scripts/test-repo.sh

# Explicit setup for the sane-base suites: prebuilt payloads + local
# distro/packages snapshot. Required on a clean checkout (also run in CI).
sane-base-test-setup: prebuilt
	bash ./scripts/test-sane-base-setup.sh

test-sane-base: sane-base-test-setup
	bash ./scripts/test-sane-base.sh

test-sane-base-harness: sane-base-test-setup
	bash ./scripts/test-sane-base-harness.sh

test-sane-base-userland: sane-base-test-setup
	bash ./scripts/test-sane-base-sane-userland.sh

image: packages
	sudo bash ./scripts/make-image.sh

test-image:
	bash ./scripts/test-image-boot.sh

test-image-bios:
	bash ./scripts/test-image-boot.sh --bios

test-image-uefi:
	bash ./scripts/test-image-boot.sh --uefi

test-lifecycle:
	@rc=0; sh ./scripts/test-boot-lifecycle.sh || rc=$$?; \
	if [ $$rc -eq 77 ]; then \
		if [ "$${CI:-}" = "true" ] || [ "$${CI:-}" = "1" ]; then \
			echo "FAIL: test-lifecycle skipped in CI (exit 77 forbidden)" >&2; exit 1; \
		fi; \
		echo "SKIP: test-lifecycle (needs root, QEMU, losetup and 'make image')"; exit 0; \
	fi; \
	exit $$rc

test-installer installer-test: packages
	sudo bash ./scripts/test-installer.sh

.PHONY: all test prebuilt test-panic fuzz rootfs qemu integration clean clean-distro lint lint-shell packages clawrza test-pkg test-spm test-spm-deps test-repo sane-base-test-setup test-sane-base test-sane-base-harness test-sane-base-userland image test-image test-image-bios test-image-uefi test-installer installer-test test-lifecycle test-accounts test-network test-network-fault test-build-rootfs test-reliability ubsan static-pie
