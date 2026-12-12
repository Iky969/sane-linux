# Dokumentasi ninit

*[Bahasa Indonesia](README.md) | [English](../README.md)*

`ninit` adalah init system minimal (PID 1) dalam **satu translation unit C**
tanpa dependensi selain libc. Dibuat untuk eksperimen membangun distro/OS
sendiri: membaca daftar layanan, menjalankan dan menjaganya, memindahkan proses
ke cgroup v2, memasang filesystem dari `/etc/fstab`, dan mematikan sistem dengan
rapi.

Ringkasan proyek, mulai cepat, dan contoh konfigurasi ada di
**[README utama di akar repository](../../README.md)**; folder ini berisi dokumen
teknis yang lebih dalam, dengan indeks di bawah.

| Dokumen | Isi |
|---|---|
| [architecture.md](architecture.md) | cara kerja internal: urutan boot, event loop, sinyal, respawn, shutdown, cgroup, logging |
| [configuration.md](configuration.md) | format `/etc/init.conf`, `/etc/fstab`, tabel sinyal, `/run/initctl`, lokasi log |
| [build-and-test.md](build-and-test.md) | build statis, smoke test PID 1, CI, uji manual dengan `unshare`/`chroot`, troubleshooting |
| [distro-builder.md](distro-builder.md) | rootfs minimal + initramfs dan boot di QEMU (distro nyata, bukan chroot) |
| [../boot-pipeline.md](../boot-pipeline.md) *(EN)* | urutan boot, tata letak GPT, bootloader Limine, dan serah terima `switch_root` |
| [../package-format.md](../package-format.md) *(EN)* | spesifikasi kontainer manajer paket S.A.N.E (`.spm.tar.xz`), metadata, dan aturan symlink |
| [../package-manager.md](../package-manager.md) *(EN)* | CLI manajer paket S.A.N.E (`spm`), tata letak database, locking, transaksi atomik, dan removal |
| [../reliability.md](../reliability.md) *(EN)* | Phase C: snapshot, rollback terverifikasi, upgrade bertahap, recovery, logging, backup dan restore |
| [../toolchain-and-rootfs-from-source.md](../toolchain-and-rootfs-from-source.md) *(EN)* | panduan lengkap: toolchain musl hermetik, kompilasi BusyBox, kernel Linux, ninit, dan perakitan rootfs |
| [../glossary-i18n.md](../glossary-i18n.md) *(EN)* | glosarium internasionalisasi, pemetaan terminologi, dan tabel string log |
| [../networking.md](../networking.md) *(EN)* | Phase B: `sane-net`, DNS/DHCP, Wi-Fi, reconnect, dan TLS keluar |
| [../account-security.md](../account-security.md) *(EN)* | Phase A: akun, kata sandi, siklus user, dan kebijakan `doas` |
| [../../SECURITY.md](../../SECURITY.md) | kebijakan keamanan dan cara melaporkan kerentanan |
| [../../LICENSE](../../LICENSE) | MIT License |

Dokumen bertanda *(EN)* belum diterjemahkan; tautannya menuju versi bahasa
Inggris di direktori induk.

## Fitur saat ini

- **PID 1 + reaping** semua anak, termasuk proses yatim (orphan) yang diadopsi.
- **Konfigurasi layanan** `/etc/init.conf` dengan mode `respawn`/`once` (mode tak dikenal ditolak fail-closed),
  dependensi `:requires=` (urut topologis DFS, deteksi siklus, dependensi hilang / 0 layanan → supervised rescue), pemisahan user `:user=`/`:group=`, `:grace=`, dan `:on_fail=rescue`.
- **Respawn non-blocking**: jeda 2 detik dijalankan lewat timer `ppoll` 100 ms,
  bukan `sleep()`, sehingga init tetap responsif terhadap sinyal.
- **Shutdown bersih**: `SIGTERM`/`SIGINT` → hentikan layanan (grace default 5 detik, dapat diatur per layanan via `:grace=N`) →
  `sync()` → `reboot()`; varian force untuk mem-bypass grace.
- **Cgroups v2**: tiap layanan dipindahkan ke leaf `/sys/fs/cgroup/ninit/<nama>`
  dengan batas `memory.max`, `memory.swap.max=0`, `cpu.max`, dan `pids.max` yang
  ditegakkan kernel (fallback fail-open bila cgroup tidak tersedia).
- **`/etc/fstab`**: memasang filesystem dengan flag *dan* opsi data
  (`size=`, `mode=`, `uid=`, …) diteruskan ke `mount()`.
- **Logging ganda**: `/dev/kmsg`, console (stderr), `/var/log/ninit.log`, plus
  jalur `/run/log.fifo` agar output layanan ikut tercatat dengan prefiks
  `[service]`.
- **IPC `/run/initctl`**: parser streaming per baris (`MAX_LINE = 1024`) untuk
  `poweroff`, `reboot`, `force-poweroff`, `force-reboot`, `stop`, `start`, `restart`, dan `status`.
- **Biner statis** (`gcc -static`), 0 warning dengan `-Wall -Werror`.

## Struktur repository

```
README.md                ringkasan proyek (landing page GitHub)
ninit.c                  init system (satu translation unit: ninit.c + modul ninit_*.c)
Makefile                 make / make test / make lint / make clean
scripts/smoke-test.sh    uji PID 1 otomatis di chroot + unshare
scripts/test-sigterm.sh uji SIGTERM sampai ke layanan (bukan SIGKILL)
scripts/test-config.sh  uji dependensi, rescue mode (+mask sinyal), :on_fail=rescue, initctl per baris
scripts/test-zombie-reap-500.sh bukti PID 1 memanen 500 proses yatim dengan 0 zombie
scripts/test-qemu-report.sh uji pemeriksaan report() run-qemu.sh via fixture log
scripts/test-spawn-failure.sh uji dependensi jalur respawn + fork retry limit
scripts/test-cgroup-limits.sh uji cgroup v2 limits (memory, cpu, pids) & lifecycle
scripts/test-respawn-cleanup.sh uji pembersihan pohon orphan saat respawn
scripts/test-state-machine.sh uji transisi state-machine & telemetri :grace=
scripts/test-accounts.sh uji kebijakan akun Phase A, doas & recovery
scripts/test-network.sh  uji jaringan Phase B (sane-net, DNS/DHCP, TLS)
scripts/test-network-fault.sh uji injeksi fault jaringan & recovery
scripts/test-reliability.sh uji Phase C snapshots, rollback & recovery
scripts/test-integration.sh uji silang-lapisan fstab<->kernel<->layanan via 1 boot QEMU
scripts/test-boot-lifecycle.sh 10 skenario lifecycle QEMU (scripts/qemu_lifecycle.py)
scripts/build-rootfs.sh rootfs distro minimal (busybox statis + ninit PID 1)
scripts/run-qemu.sh     boot rootfs itu di QEMU (konsol serial & verifikasi boot)
scripts/build-package.sh builder paket deterministik untuk kontainer .spm.tar.xz
scripts/spm             CLI mandiri S.A.N.E Package Manager
scripts/sane-install.sh installer live offline (GPT, Limine BIOS + UEFI)
scripts/sane-firstboot  penyiapan kata sandi root/sane saat boot pertama di konsol
scripts/sane-accounts   CLI siklus akun (create/delete/password/lock)
scripts/lint-log-patterns.py linter string log, assertion, dan marker legacy
scripts/verify-format-strings.py linter keamanan format specifier printf (-Wformat=2)
distro/                  hasil distro builder (rootfs/, cache/, initramfs) - gitignored
doc/                     dokumentasi ini
.github/workflows/ci.yml CI: build statis, cek statis, seluruh suite uji, -Werror,
                      rootfs + boot QEMU + uji integrasi (job rootfs-distro)
SECURITY.md              kebijakan keamanan
LICENSE                  MIT
```

## Mulai cepat

```bash
make          # hasilkan biner statis ./ninit (-Werror aktif default)
make lint     # lint pola/format + gate ShellCheck pada 13 skrip produksi
make test     # 13 suite TEST_SCRIPTS (8 butuh root/sudo + 5 tanpa root)
```

Menjalankannya di sistem nyata berarti memasang biner ini sebagai `/sbin/init`
dan menyediakan `/etc/init.conf`. Untuk uji aman, pakai chroot + `unshare`
seperti di [build-and-test.md](build-and-test.md).

## Status

Rilis terakhir adalah **v1.2.0**, dan
banner saat boot mencetak `=== ninit start (PID 1) v1.2.0 ===`.
Lihat [RELEASE-NOTES-v1.2.0.md](../../RELEASE-NOTES-v1.2.0.md) dan [CHANGELOG.md](../../CHANGELOG.md) untuk detailnya.

Peningkatan reliabilitas terbaru mencakup:

- urut topologis yang dibatasi `MAX_SERVICES` sehingga tidak terjadi stack
  overflow,
- `validate_dependencies()`, konfigurasi 0 layanan, dan `:on_fail=rescue` yang
  mengarahkan PID 1 ke supervised rescue loop (`enter_rescue_mode()`) tanpa
  pernah keluar,
- parsing streaming per baris (`MAX_LINE = 1024`) pada `/run/initctl`,
- rescue shell tersupervisi yang berfungsi, dengan signal mask anak yang bersih
  dan `/run/initctl` aktif.

Semua perilaku ini dijaga suite uji otomatis di `scripts/`.

## Batasan yang diketahui

- Semua perintah layanan dijalankan lewat `/bin/sh -c`, jadi `/bin/sh` harus ada
  di rootfs (biasanya busybox statis).
- `mount_fstab()` dipanggil sebelum `/var/log/ninit.log` dibuka, sehingga pesan
  fstab hanya muncul di console/`/dev/kmsg`, tidak di file log init.
- Opsi fstab non-flag hanya diteruskan apa adanya; `defaults` dibuang (kata kunci
  `mount(8)`, ditolak kernel bila dikirim sebagai data).
- Belum ada `PIDFile`, `Restart=on-failure`, dependency berbasis event, atau mount
  namespace per layanan (namun pembatasan resource cgroup v2 untuk memory, cpu,
  dan pids sudah didukung penuh per layanan).
- Belum ada sandbox isolasi seccomp/MAC per layanan (namun penurunan hak akses user/grup fail-closed sudah didukung lewat `:user=`/`:group=`).
- Layanan yang mengabaikan `SIGTERM` melewati jendela `:grace=` (default 5 detik) akan dihentikan lewat `SIGKILL`.
- Pada sandbox/container tertentu, `reboot()` tidak kembali ke user-space (init
  berhenti di `pause()`); ini perilaku lingkungan, bukan bug init.

## Rencana berikutnya (belum dikerjakan)

Catatan arah pengembangan, bukan janji:

- Mode `restart=on-failure` yang eksplisit (`:on_fail=rescue` serta backoff/start-limit respawn sudah tersedia; yang belum adalah kebijakan restart selektif).
- Dukungan mount namespace per layanan + `chroot` rootfs layanan.
- Parser konfigurasi bergaya inittab SysV (`id:runlevels:action:proses`) atau
  unit file sederhana, plus dependensi berbasis event (`after=`, `wants=`).
- `make install` untuk memasang ninit ke rootfs target sebagai `/sbin/init`.
