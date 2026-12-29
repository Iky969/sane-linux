#!/bin/sh
# build-rootfs.sh -- minimal S.A.N.E distro rootfs: static busybox + ninit as
# /sbin/init, packed into a cpio.gz initramfs ready to boot in QEMU
# (see scripts/run-qemu.sh).
#
# Pemakaian:
#   sh ./scripts/build-rootfs.sh
#   BUSYBOX_MODE=prebuilt sh ./scripts/build-rootfs.sh   # use /bin/busybox (fast)
#   BUSYBOX_FORCE=1 JOBS=4 sh ./scripts/build-rootfs.sh  # force a rebuild
#
# Variabel:
#   DISTRO_DIR=distro        working directory (build/, rootfs/, initramfs)
#   CACHE_DIR=$REPO_ROOT/distro/cache   download cache (busybox tarball, kernel modules)
#   ROOTFS=$DISTRO_DIR/rootfs
#   BB_VERSION=1.36.1        busybox source version
#   BB_SHA256=<hash>         official tarball checksum (required; an empty
#                            value fails the build)
#   BUSYBOX_MODE=auto        auto | source | prebuilt
#   BUSYBOX_PREBUILT=/bin/busybox   fallback static busybox (busybox-static)
#   NINIT=./ninit            binary installed as /sbin/init
#   JOBS=$(nproc)            number of make jobs
#   EXTRA_INIT_CONF=<file>   file contents appended to the resulting /etc/init.conf
#   EXTRA_FSTAB=<file>       file contents appended to the resulting /etc/fstab
#                            (both for scripts/test-integration.sh)
#
# Ownership: a root build leaves the rootfs root-owned (doas keeps 4755) and
# hands only initramfs/vmlinuz back to SUDO_USER. A non-root build completes
# with a warning; rebuild as root (and use sudo for clean-distro) before
# deploying the image.
#
# Requires: gcc + static libc, curl, tar, bzip2, cpio; root for mknod /dev.
#
# Note: the busybox steps are requested explicitly (make defconfig, make
# LDFLAGS=-static, make install). Because busybox's defconfig does not enable
# CONFIG_STATIC, the script also sets it so the result is guaranteed static even
# if some link stage ignores LDFLAGS. CONFIG_TC is disabled: tc.c still uses CBQ
# definitions that no longer exist in recent kernel headers, and that applet is
# not used by this rootfs. With BUSYBOX_MODE=auto, a failure of the source build
# (download, compile, install) drops the script back to the fallback busybox;
# BUSYBOX_MODE=source demands success.

set -eu

# CDPATH= is an intentional env-prefix: it stops CDPATH from redirecting cd.
# shellcheck disable=SC1007
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# CDPATH= is an intentional env-prefix: it stops CDPATH from redirecting cd.
# shellcheck disable=SC1007
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

DISTRO_DIR=${DISTRO_DIR:-$REPO_ROOT/distro}
# The download cache is shared repo state (busybox tarball, storage modules),
# the same distro/cache the other builders use: keep it anchored at the repo
# even when DISTRO_DIR points at an isolated build tree (tests, QEMU scenarios).
CACHE_DIR=${CACHE_DIR:-$REPO_ROOT/distro/cache}
BUILD_DIR=${BUILD_DIR:-$DISTRO_DIR/build}
ROOTFS=${ROOTFS:-$DISTRO_DIR/rootfs}
INITRAMFS=${INITRAMFS:-$DISTRO_DIR/initramfs.cpio.gz}
PKG_INSTALL=$BUILD_DIR/busybox-install

BB_VERSION=${BB_VERSION:-1.36.1}
BB_URL=${BB_URL:-https://busybox.net/downloads/busybox-$BB_VERSION.tar.bz2}
# An unset checksum selects the pinned default; an explicitly empty one is
# invalid and must not fall back to that default.
BB_SHA256=${BB_SHA256-b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314}
die()  { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
# BB_VERSION is embedded in $BUILD_DIR/busybox-$BB_VERSION (removed with
# rm -rf) and in the tarball/cache paths: a '/' or '..' escapes those dirs.
case "$BB_VERSION" in
	''|*/*|*..*)
		die "BB_VERSION must be a plain version string without '/' or '..': '$BB_VERSION'" ;;
esac
# R1: BusyBox must come over https and its checksum is mandatory; an empty
# BB_SHA256 used to silently skip verification.
case "$BB_URL" in
	https://*) ;;
	*) die "BB_URL must use https: $BB_URL" ;;
esac
if ! printf '%s' "$BB_SHA256" | grep -qE '^[0-9a-fA-F]{64}$'; then
	die "BB_SHA256 must be a 64-digit hex checksum (empty value is not allowed)"
fi

# Package payloads are build outputs and live in a release asset. The rootfs
# needs the prebuilt doas/wpa_supplicant payloads when available; source builds
# remain possible with SANE_PREBUILT_MODE=none. Skip this when the script is
# sourced for its library functions (the test harness sets this flag), and
# fetch only after the BB_* inputs above were validated: a bad checksum must
# fail before any download is attempted.
if [ "${BUILD_ROOTFS_LIB_ONLY:-0}" != "1" ]; then
	sh "$REPO_ROOT/scripts/fetch-prebuilt-packages.sh"
fi

BUSYBOX_MODE=${BUSYBOX_MODE:-auto}
BUSYBOX_PREBUILT=${BUSYBOX_PREBUILT:-/bin/busybox}
BUSYBOX_FORCE=${BUSYBOX_FORCE:-0}
NINIT=${NINIT:-$REPO_ROOT/ninit}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 1)}
HOSTNAME_NAME=${HOSTNAME_NAME:-S.A.N.E}

log()  { printf '== %s\n' "$1"; }
info() { printf '   %s\n' "$1"; }
# A failure inside build_busybox_source(): reported as-is and then returns 1,
# so BUSYBOX_MODE=auto can still fall back to the fallback busybox.
# BUSYBOX_MODE=source demands it hard (see resolve_busybox).
bb_fail() { printf '   busybox source build failed: %s\n' "$1" >&2; return 1; }
need() {
	command -v "$1" >/dev/null 2>&1 || die "tool '$1' not found${2:+ ($2)}"
}
is_static() {
	# A static binary has no INTERP segment (it needs a dynamic loader).
	! readelf -l "$1" 2>/dev/null | grep -q INTERP
}

download() { # $1 = url, $2 = destination
	mkdir -p "$(dirname -- "$2")"
	if [ -s "$2" ] && [ "$BUSYBOX_FORCE" != 1 ]; then
		info "using existing file: $2"
		return 0
	fi
	info "download $1"
	if ! curl -fL --retry 3 --connect-timeout 15 -o "$2.part" "$1"; then
		rm -f "$2.part"
		info "download failed: $1"
		return 1
	fi
	mv "$2.part" "$2"
}

# Write one BusyBox .config option: $2 = y enables it, n disables it. Other
# options that depend on it are tidied by `make oldconfig` afterwards.
set_bb_config() { # $1 = .config file, $2 = CONFIG_*, $3 = y | n
	sed -i -e "/^$2=y\$/d" -e "/^# $2 is not set\$/d" "$1"
	if [ "$3" = y ]; then
		printf '%s=y\n' "$2" >> "$1"
	else
		printf '# %s is not set\n' "$2" >> "$1"
	fi
}

# --------------------------------------------------------------- busybox
build_busybox_source() {
	src=$BUILD_DIR/busybox-$BB_VERSION
	tarball=$CACHE_DIR/busybox-$BB_VERSION.tar.bz2

	download "$BB_URL" "$tarball" || return 1
	if [ -n "$BB_SHA256" ]; then
		# The validation above accepts A-F, but sha256sum always prints
		# lowercase: compare normalized values.
		expected_bb_sha=$(printf '%s' "$BB_SHA256" | tr 'A-F' 'a-f')
		actual=$(sha256sum "$tarball" | cut -d' ' -f1 | tr 'A-F' 'a-f')
		[ "$actual" = "$expected_bb_sha" ] || die "busybox checksum mismatch:
  expected $expected_bb_sha
  got      $actual"
		info "tarball checksum matches (sha256)"
	else
		die "BB_SHA256 is empty; refusing to build BusyBox without checksum verification"
	fi

	if [ ! -d "$src" ] || [ "$BUSYBOX_FORCE" = 1 ]; then
		mkdir -p "$BUILD_DIR"
		rm -rf "$src"
		info "extracting tarball into $BUILD_DIR"
		tar -xjf "$tarball" -C "$BUILD_DIR" || { bb_fail "tarball extraction failed"; return 1; }
	fi

	if [ ! -f "$src/.config" ]; then
		if [ -f "$REPO_ROOT/packages/busybox/config-$BB_VERSION" ]; then
			info "using committed config-$BB_VERSION"
			cp "$REPO_ROOT/packages/busybox/config-$BB_VERSION" "$src/.config"
		else
			info "make defconfig"
			( cd "$src" && make defconfig >/dev/null ) || { bb_fail "make defconfig failed"; return 1; }
		fi
	fi

	# This option is written on every run, not only when .config is created, so a
	# rebuild from a previous run's tree is fixed too.
	# - CONFIG_STATIC: defconfig does not enable it; without this the result is dynamic.
	# - CONFIG_TC is disabled because networking/tc.c still uses CBQ definitions
	#   (TCA_CBQ_*, struct tc_cbq_*) that no longer exist in recent kernel headers;
	#   on Ubuntu 24.04 the defconfig build fails completely because of this. The
	#   `tc` applet is not used by this rootfs.
	[ -f "$src/.config" ] || { bb_fail "make defconfig did not produce a .config"; return 1; }
	set_bb_config "$src/.config" CONFIG_STATIC y
	set_bb_config "$src/.config" CONFIG_TC n
	# spm serializes all DB access with flock(2) (via the flock applet); the
	# base/live rootfs must never fall back to an unlocked or mkdir lock.
	set_bb_config "$src/.config" CONFIG_FLOCK y
	( cd "$src" && make oldconfig >/dev/null 2>&1 </dev/null ) || true
	grep -q '^CONFIG_STATIC=y' "$src/.config" \
		|| { bb_fail "CONFIG_STATIC could not be enabled in the busybox .config"; return 1; }
	grep -q '^CONFIG_FLOCK=y' "$src/.config" \
		|| { bb_fail "CONFIG_FLOCK could not be enabled in the busybox .config"; return 1; }

	info "compiling busybox $BB_VERSION statically with $JOBS jobs (1-3 minutes)..."
	( cd "$src" && make -j"$JOBS" LDFLAGS="-static" ) \
		|| { bb_fail "busybox compilation failed (see the make output above)"; return 1; }
	[ -x "$src/busybox" ] || { bb_fail "busybox binary was not produced"; return 1; }
	"$src/busybox" --list 2>/dev/null | grep -qx flock \
		|| { bb_fail "compiled busybox is missing the flock applet required by spm"; return 1; }

	if ! is_static "$src/busybox"; then
		info "WARNING: the compiled busybox is not static"
		return 1
	fi

	info "make install -> $PKG_INSTALL"
	rm -rf "$PKG_INSTALL"
	( cd "$src" && make CONFIG_PREFIX="$PKG_INSTALL" install >/dev/null ) \
		|| { bb_fail "make install busybox failed"; return 1; }
	BUSYBOX_BIN=$src/busybox
	return 0
}

use_prebuilt_busybox() {
	[ -x "$BUSYBOX_PREBUILT" ] || die "fallback busybox '$BUSYBOX_PREBUILT' not found"
	is_static "$BUSYBOX_PREBUILT" \
		|| die "fallback busybox '$BUSYBOX_PREBUILT' is not static (install the busybox-static package)"
	# spm requires the flock applet for every locking command. The source build
	# forces and verifies CONFIG_FLOCK; the prebuilt path must prove it too
	# instead of silently leaving /bin/flock out of the rootfs.
	if ! "$BUSYBOX_PREBUILT" --list 2>/dev/null | grep -qx flock; then
		die "prebuilt BusyBox '$BUSYBOX_PREBUILT' lacks the flock applet required by spm"
	fi
	# A previous run's `make install` tree is not part of the fallback busybox.
	# Without this, install_busybox() would silently install the stale source build
	# in $BUILD_DIR even though this run uses BUSYBOX_PREBUILT.
	PKG_INSTALL=
	BUSYBOX_BIN=$BUSYBOX_PREBUILT
	info "using existing static busybox: $BUSYBOX_BIN"
}

resolve_busybox() {
	case $BUSYBOX_MODE in
	source)
		build_busybox_source \
			|| die "BUSYBOX_MODE=source: the source build failed and there is no fallback" ;;
	prebuilt)
		use_prebuilt_busybox ;;
	auto)
		if build_busybox_source; then :; else
			info "source build failed, falling back to the prebuilt busybox"
			use_prebuilt_busybox
		fi ;;
	*)
		die "BUSYBOX_MODE='$BUSYBOX_MODE' unknown (auto|source|prebuilt)" ;;
	esac
	info "busybox: $BUSYBOX_BIN ($(du -h "$BUSYBOX_BIN" | cut -f1))"
}

install_busybox() {
	if [ -n "${PKG_INSTALL:-}" ] && [ -d "$PKG_INSTALL" ]; then
		# Result of `make install`: a complete bin/sbin/usr tree with applet symlinks.
		cp -a "$PKG_INSTALL"/. "$ROOTFS"/
	else
		cp "$BUSYBOX_BIN" "$ROOTFS/bin/busybox"
	fi
	[ -x "$ROOTFS/bin/busybox" ] || die "/bin/busybox is not installed in the rootfs"
	APPLET_LIST=$("$ROOTFS/bin/busybox" --list 2>/dev/null || true)
	printf '%s\n' "$APPLET_LIST" | grep -qx flock \
		|| die "BusyBox '$BUSYBOX_BIN' lacks the flock applet required by spm"

	# Standard symlinks that must exist; skip applets that were not compiled.
	for a in sh ash awk cat chmod chown cp cttyhack cut date dd df dirname dmesg \
	         du echo env expr false find flock grep gzip head hostname id kill \
	         ln login ls mkdir mknod mktemp more mount mountpoint mv od passwd printf ps pwd readlink \
	         realpath rm rmdir sed seq sha256sum sleep sort stat stty sync tail tar tee \
	         touch tr true umount uname uniq wc wget whoami xargs; do
		link_applet bin "$a"
	done
	for a in fdisk getty halt ifconfig ip login mdev mkswap modprobe \
	         insmod lsmod poweroff reboot route switch_root sysctl udhcpc; do
		link_applet sbin "$a"
	done
	# kbd's unicode_start/unicode_stop call /usr/bin/tty by absolute path.
	# Both links come from the same applet guard so a busybox build without
	# CONFIG_TTY ships neither.
	link_applet bin tty
	case " $APPLET_LIST " in
		*" tty "*)
			mkdir -p "$ROOTFS/usr/bin"
			[ -e "$ROOTFS/usr/bin/tty" ] || [ -L "$ROOTFS/usr/bin/tty" ] || \
				ln -s /bin/busybox "$ROOTFS/usr/bin/tty" ;;
	esac
	# /bin/sh is required: ninit executes every service command through /bin/sh -c.
	# The link targets the guest's /bin/busybox and may be dangling on the build
	# host, so detect it with -L too and never recreate an existing link.
	[ -e "$ROOTFS/bin/sh" ] || [ -L "$ROOTFS/bin/sh" ] || ln -s /bin/busybox "$ROOTFS/bin/sh"
	ensure_sh_link
}

ensure_sh_link() {
	# Validate that /bin/sh will actually run in the guest. A host-resolvable
	# executable is fine; otherwise the link must point at the guest's
	# /bin/busybox and that busybox must be installed and executable. This does
	# not dereference the (possibly dangling) link on the build host, and it is
	# not satisfied by a link to an arbitrary absent target.
	[ -x "$ROOTFS/bin/sh" ] && return 0
	if [ -L "$ROOTFS/bin/sh" ] && [ -x "$ROOTFS/bin/busybox" ] &&
		[ "$(readlink "$ROOTFS/bin/sh")" = "/bin/busybox" ]; then
		return 0
	fi
	die "/bin/sh is missing or not a usable busybox link in the rootfs"
}

link_applet() { # $1 = bin|sbin, $2 = applet name
	d=$ROOTFS/$1
	a=$2
	# -L as well as -e: applet symlinks point at the guest's /bin/busybox,
	# which need not resolve on the build host; an existing (even dangling)
	# symlink must not be recreated.
	{ [ -e "$d/$a" ] || [ -L "$d/$a" ]; } && return 0
	if [ -n "${APPLET_LIST:-}" ] \
	   && ! printf '%s\n' "$APPLET_LIST" | grep -qx "$a"; then
		return 0   # applet is absent from this build
	fi
	ln -s /bin/busybox "$d/$a"
}

# --------------------------------------------------------------- rootfs
make_dirs() {
	log "preparing the rootfs directory structure"
	mkdir -p "$ROOTFS/bin" "$ROOTFS/sbin" "$ROOTFS/etc" \
	         "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/dev" \
	         "$ROOTFS/tmp" "$ROOTFS/var/log" \
	         "$ROOTFS/usr/bin" "$ROOTFS/usr/sbin" \
	         "$ROOTFS/home/sane"
	# /run is required: ninit mounts its tmpfs there and creates the control FIFOs.
	# /root is only for the root user's home directory in /etc/passwd.
	chmod 1777 "$ROOTFS/tmp"
	mkdir -p "$ROOTFS/run" "$ROOTFS/root"
	chmod 0750 "$ROOTFS/home/sane"
	chown 1000:1000 "$ROOTFS/home/sane" 2>/dev/null || true
}

make_dev_nodes() {
	if [ "$(id -u)" != 0 ]; then
		info "not root: /dev/{console,null,tty} skipped (devtmpfs is still mounted by ninit)"
		return 0
	fi
	# Initial nodes so the kernel console and ninit have /dev/console from the very
	# first second, before setup_pseudo_fs() mounts devtmpfs.
	[ -e "$ROOTFS/dev/console" ] || mknod -m 0600 "$ROOTFS/dev/console" c 5 1
	[ -e "$ROOTFS/dev/null" ]    || mknod -m 0666 "$ROOTFS/dev/null"    c 1 3
	[ -e "$ROOTFS/dev/tty" ]     || mknod -m 0666 "$ROOTFS/dev/tty"     c 5 0
}

install_wrappers() {
	log "installing /sbin/{poweroff,reboot,halt} wrappers -> /run/initctl"
	# IMPORTANT: in the rootfs, /sbin/poweroff (and reboot/halt) is a SYMLINK to
	# ../bin/busybox. Without an rm -f first, `cat > file` would write THROUGH
	# that symlink and corrupt the busybox binary. Remove the symlink first, then
	# write the real file.
	for a in poweroff reboot halt; do
		rm -f "$ROOTFS/sbin/$a"
	done

	# The BusyBox applet sends SIGUSR1/SIGUSR2/SIGTERM, while ninit's signal table
	# maps SIGUSR2 -> force reboot. So BusyBox's built-in `poweroff` actually
	# reboots the machine. This wrapper goes through the official /run/initctl path
	# so the semantics match the command name.
	cat > "$ROOTFS/sbin/poweroff" <<'EOF'
#!/bin/sh
# Shut the machine down cleanly (5 second grace) through /run/initctl.
echo poweroff > /run/initctl
EOF

	cat > "$ROOTFS/sbin/reboot" <<'EOF'
#!/bin/sh
# Reboot the machine cleanly through /run/initctl.
echo reboot > /run/initctl
EOF

	cat > "$ROOTFS/sbin/halt" <<'EOF'
#!/bin/sh
# Stop the machine immediately (force poweroff, services are SIGKILLed at once).
echo force-poweroff > /run/initctl
EOF

	chmod 0755 "$ROOTFS/sbin/poweroff" "$ROOTFS/sbin/reboot" "$ROOTFS/sbin/halt"
	for a in poweroff reboot halt; do
		[ -x "$ROOTFS/sbin/$a" ] || die "wrapper /sbin/$a is not executable"
	done

	# BusyBox applet aliases in other PATH directories would win over the /sbin
	# wrapper if the PATH order changed: remove them so only the wrapper is used.
	for d in bin usr/bin usr/sbin; do
		for a in poweroff reboot halt; do
			if [ -e "$ROOTFS/$d/$a" ]; then
				info "removing busybox alias $d/$a (replaced by the /sbin/$a wrapper)"
				rm -f "$ROOTFS/$d/$a"
			fi
		done
	done
	info "poweroff -> poweroff | reboot -> reboot | halt -> force-poweroff"
}

install_ninit() {
	log "installing ninit as /sbin/init"
	[ -x "$NINIT" ] || ( cd "$REPO_ROOT" && make ) \
		|| die "the ninit binary is missing and the build failed (run: make)"
	[ -x "$NINIT" ] || die "'$NINIT' is not executable"
	install -m 0755 "$NINIT" "$ROOTFS/sbin/init"
	if ! is_static "$NINIT"; then
		info "WARNING: $NINIT is not static; in an initramfs it needs a dynamic loader"
	fi
}

verify_ca_bundle() {
	local bundle="$1" actual
	command -v sha256sum >/dev/null 2>&1 || \
		die "sha256sum is required to verify the ca-certificates bundle"
	actual=$(sha256sum "$bundle" | cut -d' ' -f1)
	if [ "$actual" != "a9bdea6ecf3eea678a2a25ec45b6167abd5fe18c2caef26380186bceff2a5fdd" ]; then
		die "ca-certificates bundle checksum mismatch for $bundle: expected a9bdea6ecf3eea678a2a25ec45b6167abd5fe18c2caef26380186bceff2a5fdd (Ubuntu ca-certificates 20260816ubuntu0.26.04.2), got $actual"
	fi
}

install_networking() {
	log "installing networking, Wi-Fi and TLS packages (ca-certificates, curl, wpa-supplicant)"
	# ca-certificates: verify the source bundle before copying it into the
	# rootfs so a checksum mismatch never leaves rejected bytes behind.
	if [ -f "$REPO_ROOT/packages/ca-certificates/x/etc/ssl/certs/ca-certificates.crt" ]; then
		verify_ca_bundle "$REPO_ROOT/packages/ca-certificates/x/etc/ssl/certs/ca-certificates.crt"
		mkdir -p "$ROOTFS/etc/ssl/certs"
		cp -a "$REPO_ROOT/packages/ca-certificates/x/etc/ssl/certs/ca-certificates.crt" "$ROOTFS/etc/ssl/certs/"
		verify_ca_bundle "$ROOTFS/etc/ssl/certs/ca-certificates.crt"
		ln -sf certs/ca-certificates.crt "$ROOTFS/etc/ssl/cert.pem"
	elif [ -f "/etc/ssl/certs/ca-certificates.crt" ]; then
		verify_ca_bundle "/etc/ssl/certs/ca-certificates.crt"
		mkdir -p "$ROOTFS/etc/ssl/certs"
		cp -a "/etc/ssl/certs/ca-certificates.crt" "$ROOTFS/etc/ssl/certs/"
		verify_ca_bundle "$ROOTFS/etc/ssl/certs/ca-certificates.crt"
		ln -sf certs/ca-certificates.crt "$ROOTFS/etc/ssl/cert.pem"
	fi

	# curl
	if [ ! -x "$REPO_ROOT/packages/curl/x/usr/bin/curl" ] && [ -x "$REPO_ROOT/packages/curl/build.sh" ]; then
		info "building curl package..."
		"$REPO_ROOT/packages/curl/build.sh" "$DISTRO_DIR/packages"
	fi
	if [ -x "$REPO_ROOT/packages/curl/x/usr/bin/curl" ]; then
		mkdir -p "$ROOTFS/usr/bin"
		install -m 0755 "$REPO_ROOT/packages/curl/x/usr/bin/curl" "$ROOTFS/usr/bin/curl"
		if ! is_static "$ROOTFS/usr/bin/curl"; then
			info "WARNING: $ROOTFS/usr/bin/curl is not static; in an initramfs it needs a dynamic loader"
		fi
	fi

	# doas
	if [ ! -x "$REPO_ROOT/packages/doas/x/usr/bin/doas" ] && [ -x "$REPO_ROOT/packages/doas/build.sh" ]; then
		info "building doas package..."
		"$REPO_ROOT/packages/doas/build.sh" "$DISTRO_DIR/packages"
	fi
	if [ -x "$REPO_ROOT/packages/doas/x/usr/bin/doas" ]; then
		mkdir -p "$ROOTFS/usr/bin"
		install -m 0755 "$REPO_ROOT/packages/doas/x/usr/bin/doas" "$ROOTFS/usr/bin/doas"
		if ! is_static "$ROOTFS/usr/bin/doas"; then
			info "WARNING: $ROOTFS/usr/bin/doas is not static; in an initramfs it needs a dynamic loader"
		fi
	fi

	# openssl (for sane-accounts password hashing in the guest rootfs)
	if [ -x "$REPO_ROOT/packages/libressl/x/usr/bin/openssl" ]; then
		mkdir -p "$ROOTFS/usr/bin"
		install -m 0755 "$REPO_ROOT/packages/libressl/x/usr/bin/openssl" "$ROOTFS/usr/bin/openssl"
		if ! is_static "$ROOTFS/usr/bin/openssl"; then
			info "WARNING: $ROOTFS/usr/bin/openssl is not static; in an initramfs it needs a dynamic loader"
		fi
	fi

	# ninit network CLI applets used by the network:once service
	mkdir -p "$ROOTFS/usr/bin"
	install -m 0755 "$REPO_ROOT/packages/ninit/x/usr/bin/sane-net" "$ROOTFS/usr/bin/sane-net"
	install -m 0755 "$REPO_ROOT/packages/ninit/x/usr/bin/sane-ctl" "$ROOTFS/usr/bin/sane-ctl"

	# wpa-supplicant (Wi-Fi)
	WPA_DIR="$REPO_ROOT/packages/wpa-supplicant"
	if [ ! -x "$WPA_DIR/x/usr/bin/wpa_supplicant" ] && [ -x "$WPA_DIR/build.sh" ]; then
		info "building wpa-supplicant package..."
		"$WPA_DIR/build.sh" "$DISTRO_DIR/packages"
	fi
	if [ -x "$WPA_DIR/x/usr/bin/wpa_supplicant" ]; then
		mkdir -p "$ROOTFS/usr/bin" "$ROOTFS/etc"
		install -m 0755 "$WPA_DIR/x/usr/bin/wpa_supplicant" "$ROOTFS/usr/bin/wpa_supplicant"
		if [ -x "$WPA_DIR/x/usr/bin/wpa_cli" ]; then
			install -m 0755 "$WPA_DIR/x/usr/bin/wpa_cli" "$ROOTFS/usr/bin/wpa_cli"
		fi
		if [ -f "$WPA_DIR/x/etc/wpa_supplicant.conf" ]; then
			install -m 0600 "$WPA_DIR/x/etc/wpa_supplicant.conf" "$ROOTFS/etc/wpa_supplicant.conf"
		fi
	fi

	# udhcpc event script
	if [ -f "$REPO_ROOT/packages/busybox/x/usr/share/udhcpc/default.script" ]; then
		mkdir -p "$ROOTFS/usr/share/udhcpc"
		install -m 0755 "$REPO_ROOT/packages/busybox/x/usr/share/udhcpc/default.script" "$ROOTFS/usr/share/udhcpc/default.script"
	fi

	# Network kernel modules
	local kver=""
	if [ -n "${KERNEL:-}" ] && [ -f "$KERNEL" ]; then
		kver=$(strings "$KERNEL" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-virt' | head -n1 || true)
	fi
	[ -n "$kver" ] || kver="6.6.134-0-virt"

	local mod_src=""
	local mod_copied=0
	# Merge every available module source: the modloop cache only holds
	# storage drivers, while the kernel package tree also provides network
	# modules (e1000, virtio_net, af_packet) needed by the network service.
	for mod_src in \
		"$CACHE_DIR/storage-modules/modules/$kver" \
		"$CACHE_DIR/storage-modules" \
		"$REPO_ROOT/packages/kernel/x/lib/modules"; do
		[ -d "$mod_src" ] || continue
		mkdir -p "$ROOTFS/lib/modules/$kver"
		find "$mod_src" -name "*.ko" -exec cp -u {} "$ROOTFS/lib/modules/$kver/" \; 2>/dev/null || true
		find "$mod_src" -name "*.ko" -exec cp -u {} "$ROOTFS/lib/modules/" \; 2>/dev/null || true
		mod_copied=1
	done

	if [ "$mod_copied" -eq 1 ]; then
		if command -v depmod >/dev/null 2>&1; then
			depmod -b "$ROOTFS" "$kver" 2>/dev/null || true
		elif [ -x "$ROOTFS/bin/busybox" ]; then
			"$ROOTFS/bin/busybox" depmod -b "$ROOTFS" "$kver" 2>/dev/null || true
		fi
	fi
}

install_reliability() {
	log "installing the reliability toolkit (/usr/bin/sane-reliability)"
	mkdir -p "$ROOTFS/usr/bin"
	install -m 0755 "$REPO_ROOT/scripts/sane-reliability" "$ROOTFS/usr/bin/sane-reliability"
}

install_license_notices() {
	log "installing license notices (/usr/share/doc/sane-linux)"
	local required
	for required in LICENSE NOTICE THIRD_PARTY_LICENSES.md SOURCE-OFFER.md; do
		[ -f "$REPO_ROOT/$required" ] || \
			die "required license file is missing: $REPO_ROOT/$required"
	done
	for required in LGPL-2.1.txt glibc-LICENSES.txt \
		glibc-2.43-COPYRIGHT.txt; do
		[ -f "$REPO_ROOT/licenses/$required" ] || \
			die "required license text is missing: $REPO_ROOT/licenses/$required"
	done
	mkdir -p "$ROOTFS/usr/share/doc/sane-linux/licenses"
	install -m 0644 "$REPO_ROOT/LICENSE" \
		"$ROOTFS/usr/share/doc/sane-linux/LICENSE"
	install -m 0644 "$REPO_ROOT/NOTICE" \
		"$ROOTFS/usr/share/doc/sane-linux/NOTICE"
	install -m 0644 "$REPO_ROOT/THIRD_PARTY_LICENSES.md" \
		"$ROOTFS/usr/share/doc/sane-linux/THIRD_PARTY_LICENSES.md"
	install -m 0644 "$REPO_ROOT/SOURCE-OFFER.md" \
		"$ROOTFS/usr/share/doc/sane-linux/SOURCE-OFFER.md"
	cp -a "$REPO_ROOT/licenses/." "$ROOTFS/usr/share/doc/sane-linux/licenses/"
}

write_etc() {
	log "writing /etc (init.conf, passwd, group, shadow, doas.conf, issue, hostname, fstab)"
	cat > "$ROOTFS/etc/init.conf" <<'EOF'
reliability:once:/bin/sh -c '/usr/bin/sane-reliability --root / recover || { echo "reliability: recover failed; boot enters rescue" >&2; exit 1; }':on_fail=rescue:timeout=0
recovery:once:/bin/sh -c 'exec </dev/console >/dev/console 2>&1; /usr/bin/sane-account-recovery':requires=reliability:on_fail=rescue:timeout=0
firstboot:once:/bin/sh -c 'exec </dev/console >/dev/console 2>&1; /usr/bin/sane-firstboot':requires=recovery:on_fail=rescue:timeout=0
network:respawn:/bin/sh -c 'modprobe af_packet 2>/dev/null; modprobe e1000 2>/dev/null; modprobe virtio_net 2>/dev/null; ip link set lo up 2>/dev/null; trap "kill \$! 2>/dev/null; exit 0" TERM INT; while [ ! -d /sys/class/net/eth0 ]; do sleep 5 & wait $!; done; exec sane-net dhcp -f eth0':requires=firstboot
tty1:respawn:/sbin/getty 38400 tty1 linux:requires=firstboot
console:respawn:cttyhack /sbin/getty -L 115200 - vt100:requires=firstboot
EOF

	if [ -f "$ROOTFS/usr/bin/doas" ]; then
		chmod 4755 "$ROOTFS/usr/bin/doas"
	fi

	# Single source of truth for identity files + account utilities.
	sh "$REPO_ROOT/scripts/provision-accounts.sh" "$ROOTFS"

	cat > "$ROOTFS/etc/issue" <<'EOF'
Welcome to S.A.N.E Linux (\m) - \l
Kernel \r on an \m (\l)

EOF

	mkdir -p "$ROOTFS/home/sane"
	chmod 0750 "$ROOTFS/home/sane"
	chown 1000:1000 "$ROOTFS/home/sane" 2>/dev/null || true

	cat > "$ROOTFS/etc/profile" <<'EOF'
export PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin
export USER=$(id -un 2>/dev/null || echo "$USER")
export LOGNAME="$USER"
export HOME="/home/$USER"
[ "$USER" = "root" ] && export HOME="/root"
EOF
	chmod 0644 "$ROOTFS/etc/profile"

	printf '%s\n' "$HOSTNAME_NAME" > "$ROOTFS/etc/hostname"

	# Guest network resolution (/etc/resolv.conf)
	cat > "$ROOTFS/etc/resolv.conf" <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF
	cp "$ROOTFS/etc/resolv.conf" "$ROOTFS/etc/resolv.conf.default"

	# Comments only: ninit already mounts proc/sysfs/devtmpfs/tmpfs itself, so no
	# fstab entries are needed. This file exists so the boot console does not show
	# "fstab: /etc/fstab does not exist, skipped".
	cat > "$ROOTFS/etc/fstab" <<'EOF'
# /etc/fstab -- intentionally empty.
# proc /proc proc defaults
# sysfs /sys sysfs defaults
EOF

	# Integration test hook (scripts/test-integration.sh): extra files are appended
	# verbatim. Empty by default = the build behavior is unchanged.
	if [ -n "${EXTRA_INIT_CONF:-}" ]; then
		[ -r "$EXTRA_INIT_CONF" ] || die "EXTRA_INIT_CONF '$EXTRA_INIT_CONF' is not readable"
		printf '# --- EXTRA_INIT_CONF ---\n' >> "$ROOTFS/etc/init.conf"
		cat "$EXTRA_INIT_CONF" >> "$ROOTFS/etc/init.conf"
	fi
	if [ -n "${EXTRA_FSTAB:-}" ]; then
		[ -r "$EXTRA_FSTAB" ] || die "EXTRA_FSTAB '$EXTRA_FSTAB' is not readable"
		printf '# --- EXTRA_FSTAB ---\n' >> "$ROOTFS/etc/fstab"
		cat "$EXTRA_FSTAB" >> "$ROOTFS/etc/fstab"
	fi

	# PID 1 validates /etc/init.conf and /etc/fstab through their open fd:
	# group/world-writable files are refused. The builder's umask must not
	# decide whether a fresh image boots.
	chmod 0644 "$ROOTFS/etc/init.conf" "$ROOTFS/etc/fstab"
}

pack_initramfs() {
	log "packing the rootfs into an initramfs ($INITRAMFS)"
	mkdir -p "$(dirname -- "$INITRAMFS")"
	if command -v cpio >/dev/null 2>&1; then
		CPIO_BIN="cpio"
		CPIO_SUB=""
	else
		CPIO_BIN="$ROOTFS/bin/busybox"
		CPIO_SUB="cpio"
	fi
	cpio_help=$("$CPIO_BIN" ${CPIO_SUB:+"$CPIO_SUB"} --help 2>&1 || true)
	CPIO_OWNER=
	if printf '%s\n' "$cpio_help" | grep -q -- '--owner'; then
		CPIO_OWNER="--owner=+0:+0"
	elif printf '%s\n' "$cpio_help" | grep -q -- '-R'; then
		CPIO_OWNER="-R 0:0"
	fi
	CPIO_QUIET=
	if printf '%s\n' "$cpio_help" | grep -q -- '--quiet'; then
		CPIO_QUIET="--quiet"
	fi

	tmp_cpio="$INITRAMFS.cpio.$$"
	tmp_cpio_uid="$INITRAMFS.cpio-uid.$$"
	tmp_gz="$INITRAMFS.tmp.$$"
	rm -f "$tmp_cpio" "$tmp_cpio_uid" "$tmp_gz"

	# Stage uncompressed cpio archive first so find/cpio failures are never
	# masked by gzip in a POSIX sh pipeline without pipefail.
	if ! (
		cd "$ROOTFS" &&
		set -- -o -H newc &&
		case "$CPIO_OWNER" in
			--owner=*) set -- "$@" "$CPIO_OWNER" ;;
			"-R 0:0") set -- "$@" -R 0:0 ;;
		esac &&
		[ -z "$CPIO_QUIET" ] || set -- "$@" "$CPIO_QUIET" &&
		find . -print > "$tmp_cpio.list" &&
		"$CPIO_BIN" ${CPIO_SUB:+"$CPIO_SUB"} "$@" < "$tmp_cpio.list" > "$tmp_cpio"
	); then
		rm -f "$tmp_cpio" "$tmp_cpio.list" "$tmp_cpio_uid" "$tmp_gz"
		die "initramfs cpio creation failed"
	fi
	rm -f "$tmp_cpio.list"
	[ -s "$tmp_cpio" ] || { rm -f "$tmp_cpio" "$tmp_cpio_uid" "$tmp_gz"; die "initramfs cpio archive is empty"; }

	src_cpio="$tmp_cpio"
	if [ -n "$CPIO_OWNER" ] && command -v python3 >/dev/null 2>&1; then
		if ! python3 -c "
import sys
buf = bytearray(open(sys.argv[1], 'rb').read())
pos = 0
while pos < len(buf):
    if buf[pos:pos+6] != b'070701':
        break
    namesize = int(buf[pos+94:pos+102].decode(), 16)
    filesize = int(buf[pos+54:pos+62].decode(), 16)
    name = buf[pos+110:pos+110+namesize-1].decode()
    if name in ('home/sane', './home/sane'):
        buf[pos+22:pos+30] = b'%08x' % 1000
        buf[pos+30:pos+38] = b'%08x' % 1000
    hlen = 110 + namesize
    pad1 = (4 - (hlen % 4)) % 4
    pos += hlen + pad1 + filesize
    pad2 = (4 - (filesize % 4)) % 4
    pos += pad2
open(sys.argv[2], 'wb').write(buf)
" "$tmp_cpio" "$tmp_cpio_uid"; then
			rm -f "$tmp_cpio" "$tmp_cpio_uid" "$tmp_gz"
			die "initramfs UID adjustment failed"
		fi
		src_cpio="$tmp_cpio_uid"
	fi

	if ! gzip -9 < "$src_cpio" > "$tmp_gz" || ! gzip -t "$tmp_gz"; then
		rm -f "$tmp_cpio" "$tmp_cpio_uid" "$tmp_gz"
		die "initramfs gzip compression failed"
	fi
	rm -f "$tmp_cpio" "$tmp_cpio_uid"
	mv -f "$tmp_gz" "$INITRAMFS" || { rm -f "$tmp_gz"; die "cannot install $INITRAMFS"; }
	[ -s "$INITRAMFS" ] || die "initramfs is empty"
}

summary() {
	log "done"
	info "rootfs     : $ROOTFS"
	info "initramfs  : $INITRAMFS ($(du -h "$INITRAMFS" | cut -f1), sha256 $(sha256sum "$INITRAMFS" | cut -c1-16)…)"
	info "busybox    : $(du -h "$ROOTFS/bin/busybox" | cut -f1) statis, $(printf '%s\n' "${APPLET_LIST:-}" | grep -c . ) applet"
	info "init       : $(ls -l "$ROOTFS/sbin/init" | awk '{print $5" bytes"}') (ninit v1.2.0)"
	[ -x "$ROOTFS/usr/bin/curl" ] && info "curl       : $(ls -l "$ROOTFS/usr/bin/curl" | awk '{print $5" bytes"}') (static)"
	info "init.conf  : $(grep -v '^#' "$ROOTFS/etc/init.conf" | grep . | head -n 1)"
	info "boot in QEMU: sh ./scripts/run-qemu.sh"
}

# Validate and normalize ROOTFS before the destructive rm -rf: refuse system
# paths, the repo root itself, and the builder's home. (A rootfs *under* the
# repo, e.g. $REPO_ROOT/distro/rootfs, is the normal case and is allowed.)
# Sets ROOTFS to the normalized absolute path.
check_rootfs_path() {
	case "$ROOTFS" in
		/*) ;;
		*) die "ROOTFS must be an absolute path: $ROOTFS" ;;
	esac
	# Newlines would be dropped by the command substitutions below, so the
	# validated path could differ from the one rm deletes: reject them first.
	newline=$(printf '\n_'); newline=${newline%_}
	case "$ROOTFS" in
		*"$newline"*) die "ROOTFS must not contain a newline: $ROOTFS" ;;
	esac
	# Normalize first: a raw string blocklist is bypassed by '//', '/etc/../etc'
	# or '$HOME/..', and rm -rf still deletes the resolved path.
	# Resolve every component EXCEPT the final one: rm -rf removes a symlink
	# itself but follows intermediate components. (realpath -s cannot be used:
	# in coreutils >= 9 it means --no-symlinks and would leave an intermediate
	# link into a system directory unresolved.)
	rootfs_dir=$(realpath -m -- "$(dirname -- "$ROOTFS")" && printf x) || die "cannot resolve ROOTFS: $ROOTFS"
	rootfs_dir=${rootfs_dir%x}
	# realpath prints one trailing newline; $(...) strips it, so a symlink
	# target ending in a newline would make the validated path differ from the
	# resolved one. The sentinel kept it: drop exactly one newline, then any
	# newline left is part of the path and is refused.
	rootfs_dir=${rootfs_dir%"$newline"}
	case "$rootfs_dir" in
		*"$newline"*) die "ROOTFS resolves to a path containing a newline: $rootfs_dir" ;;
	esac
	ROOTFS="${rootfs_dir%/}/$(basename -- "$ROOTFS")"
	if [ "$ROOTFS" = "//" ]; then ROOTFS="/"; fi
	# A final '.' or '..' is not a symlink: rm resolves it to the directory
	# itself, so it must be resolved fully before the blocklist checks.
	case "$(basename -- "$ROOTFS")" in
		.|..)
			ROOTFS=$(realpath -m -- "$ROOTFS" && printf x) || die "cannot resolve ROOTFS: $ROOTFS"
			ROOTFS=${ROOTFS%x}
			ROOTFS=${ROOTFS%"$newline"}
			case "$ROOTFS" in
				*"$newline"*) die "ROOTFS resolves to a path containing a newline: $ROOTFS" ;;
			esac
			;;
	esac
	home_norm=$(realpath -m -- "${HOME:-/nonexistent}")
	repo_norm=$(realpath -m -- "$REPO_ROOT")
	case "$ROOTFS" in
		""|"/"|"/etc"|"/usr"|"/boot"|"/var"|"/home"|"$home_norm"|"$repo_norm")
			die "refusing to clear unsafe ROOTFS path: ${ROOTFS:-<empty>}" ;;
	esac
	# Nested system paths are just as destructive: /etc/ssh, /usr/lib,
	# /boot/efi or /var/lib would pass an exact-match blocklist.
	case "$ROOTFS" in
		/etc/*|/usr/*|/boot/*|/var/*)
			die "refusing to clear ROOTFS under a system directory: $ROOTFS" ;;
	esac
	# Deleting an ancestor of the home directory or the repository is just as
	# destructive as deleting the path itself.
	for protected in "$home_norm" "$repo_norm"; do
		case "$protected" in
			"$ROOTFS"|"$ROOTFS"/*) die "refusing to clear ROOTFS '$ROOTFS': it contains '$protected'" ;;
		esac
	done
}

# Allow sourcing for function definitions only, so regression tests can call
# link_applet / install_busybox directly without running a full build.
if [ "${BUILD_ROOTFS_LIB_ONLY:-0}" = 1 ]; then
	return 0 2>/dev/null || exit 0
fi

if [ "$BUSYBOX_MODE" != prebuilt ]; then
	need gcc "build-essential"
	need make "build-essential"
	need curl
elif [ ! -x "$NINIT" ]; then
	need gcc "build-essential"
	need make "build-essential"
fi
need tar
need sha256sum "coreutils"
need readelf "binutils"
need gzip
need du "coreutils"
need install "coreutils"
need realpath "coreutils"
if [ "$BUSYBOX_MODE" != prebuilt ]; then
	command -v bzip2 >/dev/null 2>&1 || need bzip2 "for .tar.bz2 tarballs"
fi

mkdir -p "$CACHE_DIR" "$BUILD_DIR"
log "distro dir : $DISTRO_DIR"
log "mode       : BUSYBOX_MODE=$BUSYBOX_MODE, JOBS=$JOBS"

resolve_busybox

# The rootfs is always rebuilt from scratch so its contents are deterministic,
# except for the busybox build in build/ and the download cache.
log "clearing the old rootfs"
check_rootfs_path
rm -rf -- "$ROOTFS"
make_dirs
install_busybox
install_wrappers
make_dev_nodes
install_ninit
install_networking
install_reliability
install_license_notices
write_etc
pack_initramfs
summary

if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
	# Hand back ONLY the output artifacts created by the root build. Never
	# sweep the rootfs: chown -R clears doas' setuid bit and rewrites the
	# ownership of root-owned identity files to the builder user.
	artifact_owner="$SUDO_USER:$(id -gn "$SUDO_USER" 2>/dev/null || echo "$SUDO_USER")"
	for artifact in "$DISTRO_DIR/initramfs.cpio.gz" "$INITRAMFS" "$DISTRO_DIR"/vmlinuz*; do
		[ -e "$artifact" ] || continue
		chown "$artifact_owner" "$artifact" || \
			die "cannot chown output artifact '$artifact' to $artifact_owner"
	done
elif [ "$(id -u)" -ne 0 ]; then
	# A non-root build still completes, but its rootfs is builder-owned and
	# setuid doas is ineffective: say so loudly instead of failing silently.
	printf 'WARNING: rootfs ownership: built without root; rootfs files stay owned by the builder, setuid doas is not effective, and the image needs a root build before deployment\n' >&2
fi
