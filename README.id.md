<div align="center">

# S.A.N.E

Distro Linux Kustom dengan Init System ninit dan Manajer Paket SPM

</div>

<div align="center">

[![CI](https://github.com/Iky969/sane-linux/actions/workflows/ci.yml/badge.svg)](https://github.com/Iky969/sane-linux/actions/workflows/ci.yml)
[![Build Image](https://github.com/Iky969/sane-linux/actions/workflows/build-image.yml/badge.svg)](https://github.com/Iky969/sane-linux/actions/workflows/build-image.yml)
[![SPM Tests](https://github.com/Iky969/sane-linux/actions/workflows/test-spm.yml/badge.svg)](https://github.com/Iky969/sane-linux/actions/workflows/test-spm.yml)
[![Image Boot](https://github.com/Iky969/sane-linux/actions/workflows/test-image-boot.yml/badge.svg)](https://github.com/Iky969/sane-linux/actions/workflows/test-image-boot.yml)
[![Installer Tests](https://github.com/Iky969/sane-linux/actions/workflows/test-installer.yml/badge.svg)](https://github.com/Iky969/sane-linux/actions/workflows/test-installer.yml)
[![QEMU boot (TCG): 3.7s](https://img.shields.io/badge/QEMU%20boot-3.7s-brightgreen?logo=linux)](scripts/run-qemu.sh)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

<sub>Waktu boot QEMU diukur sampai "main loop ready" via `SANE_WEAK_DEFAULT_CREDS=1 REBUILD=1 SECS=30 sh scripts/run-qemu.sh` (mode TCG, kernel host). Image test dengan weak creds tidak untuk didistribusikan.</sub>

</div>

*[Bahasa Indonesia](README.id.md) | [English](README.md)*

**S.A.N.E** adalah distro Linux kustom yang dirakit di repository ini dengan init
system `ninit` (PID 1) dan manajer paket `spm`. `ninit` adalah init system kecil
dalam satu translation unit C tanpa dependensi selain libc: membaca daftar
layanan, menjalankan dan menjaganya, memindahkan proses ke cgroup v2, memasang
filesystem dari `/etc/fstab`, lalu mematikan sistem dengan rapi.

Repository ini berisi distribusi lengkap S.A.N.E Linux:
- **`ninit`**: Init system ringkas dan statis (PID 1) di [`ninit.c`](ninit.c) beserta modul `ninit_*.c` (±4200 baris) dengan pembatasan cgroup v2, privilege drop fail-closed (`:user=`/`:group=`), IPC `/run/initctl` per baris, eskalasi stop grace period, dan emergency shell tersupervisi.
- **`spm`**: S.A.N.E Package Manager ([`scripts/spm`](scripts/spm)), manajer paket berbasis POSIX `/bin/sh` dengan atomic staging via `rename(2)` / anti-`ETXTBSY`, verifikasi integritas SHA-256 terhadap daftar checksum di dalam arsip yang sama (deteksi korupsi, **bukan** verifikasi tanda tangan — lihat [SECURITY.md](SECURITY.md)), power-cut journal recovery, dan pelacakan reverse dependencies.
- **Distro & Image Builder**: Builder rootfs otomatis (`scripts/build-rootfs.sh`), pembuat raw GPT disk image (`scripts/make-image.sh`), dan guest offline live installer (`scripts/sane-install.sh`) berdukungan dual Limine BIOS dan UEFI GPT.

Event loop ninit berbasis `ppoll`, jadi init tetap responsif terhadap sinyal bahkan saat layanan respawn sangat cepat.

## Fitur

- **PID 1 + reaping** semua anak, termasuk proses yatim (orphan) yang diadopsi.
- **Konfigurasi layanan** `/etc/init.conf` dengan mode `respawn`/`once` (mode tak dikenal ditolak fail-closed) dan
  dependensi `:requires=` (urut topologis DFS tanpa stack overflow, layanan once
  ditunggu hingga sukses selesai sebelum dependensinya jalan, deteksi
  siklus, dependensi hilang, 0 layanan, dan `:on_fail=rescue` → supervised rescue loop).
- **Respawn non-blocking**: jeda 2 detik dijalankan lewat timer `ppoll` 100 ms,
  bukan `sleep()`, sehingga init tidak pernah buta terhadap sinyal.
- **Shutdown bersih**: `SIGTERM`/`SIGINT` → hentikan layanan (grace default 5 detik, dapat diatur per layanan via `:grace=N`) →
  `sync()` → `reboot()`; ada varian force untuk mem-bypass grace.
- **Cgroups v2**: tiap layanan dipindahkan ke leaf `/sys/fs/cgroup/ninit/<nama>`
  dengan penegakan batas resource (`:memory_max=`, `:cpu_max=`, `:pids_max=`),
  pencegahan lolos swap (`memory.swap.max=0`), dan pembersihan orphan otomatis
  (`cgroup.kill`).
- **`/etc/fstab`**: memasang filesystem dengan flag *dan* opsi data (`size=`,
  `mode=`, `uid=`, …) diteruskan ke `mount()`; `defaults` dibuang seperti `mount(8)`.
- **Logging ganda**: `/dev/kmsg`, console, `/var/log/ninit.log`, plus jalur
  `/run/log.fifo` agar output layanan ikut tercatat dengan prefiks `[service]`.
- **IPC `/run/initctl`**: parser streaming **per baris** (`MAX_LINE = 1024`) untuk
  `poweroff`, `reboot`, `force-poweroff`, `force-reboot`, `stop`, `start`,
  `restart`, dan `status`, sehingga beberapa perintah dalam satu penulisan tidak
  saling menelan.
- **Pemisahan Hak Akses (`:user=`, `:group=`)**: layanan berjalan sebagai `root` secara default; `:user=` menurunkan hak ke user non-root dari `/etc/passwd`. `:group=` opsional dan **harus berpasangan** dengan `:user=` (group-only ditolak fail-closed sejak round 2). Supplementary groups dibuang (`setgroups`). Kesalahan lookup menyebabkan kegagalan fail-closed. Nilai numerik `:user=`/`:group=` harus ada di `/etc/passwd`/`/etc/group`, dan numerik `0` ditolak -- tulis `:user=root` / `:group=root`.
- **Kontrol Daemon `sane-ctl`**: CLI terpadu untuk `start`, `stop`, `restart`, dan `status` daemon lewat FIFO `/run/initctl` dengan pelacakan state di `/run/ninit-*.state` dan eskalasi SIGKILL jika stop grace timeout habis.
- **S.A.N.E Package Manager (`spm`)**: manajer paket POSIX `/bin/sh` dengan atomic staging `rename(2)`, penggantian binary aktif tanpa `ETXTBSY`, proteksi reverse dependency, hardening keamanan arsip, dan pemulihan transaksi mati lampu (power-cut journal recovery).
- **Installer Offline & Dual-Boot**: installer live guest (`sane-install.sh`) yang mendukung dual boot Limine BIOS (MBR/GPT) dan UEFI (ESP FAT32) dengan resolusi partisi root via GPT `PARTUUID`.
- **Biner statis** (`gcc -static`): cukup libc, tanpa library tambahan.
- **Kredensial boot pertama**: akun dikirim dalam keadaan terkunci;
  `/usr/bin/sane-firstboot` meminta kata sandi `root` dan `sane` di konsol
  sebelum getty dijalankan. Tidak ada kata sandi publik yang didistribusikan.
  Lihat [doc/account-security.md](doc/account-security.md).

### Cgroup v2 — kapabilitas pembatasan resource

Setiap layanan ditempatkan di leaf `/sys/fs/cgroup/ninit/<nama>` dan batas
berikut ditegakkan kernel **sebelum** proses layanan dijalankan (melalui
handshake pre-exec):

| Controller | File cgroup v2 | Opsi `/etc/init.conf` | Dampak bila terlampaui |
|---|---|---|---|
| memory | `memory.max` | `:memory_max=16M` | OOM killer (SIGKILL, exit `0x9`) |
| memory (swap) | `memory.swap.max` | *(otomatis)* | dipaksa `0` agar batas memory tidak bocor ke swap |
| cpu | `cpu.max` | `:cpu_max=50000 100000` | kuota CPU `<quota> <period>` (period 100000 µs) |
| pids | `pids.max` | `:pids_max=50` | `fork()` ditolak dengan `EAGAIN` |

Bila hierarki cgroup v2 tidak tersedia (kernel tanpa `CONFIG_CGROUPS`,
container/chroot tanpa delegasi controller), ninit mencatat fallback
*fail-open* dan layanan tetap berjalan tanpa batas — bukan menggagalkan boot.

## Mulai cepat

Butuh `build-essential` dan (untuk uji) `busybox-static`:

```bash
sudo apt-get install build-essential busybox-static python3 shellcheck

make          # hasilkan biner statis ./ninit (-Werror aktif default)
make lint     # lint pola/format + gate ShellCheck pada 13 skrip produksi
make test     # 13 suite: 8 butuh root/sudo + 5 tanpa root (namespace PID 1)
make rootfs   # rootfs distro minimal + initramfs (busybox statis, ninit PID 1)
make qemu     # boot rootfs itu di QEMU, konsol serial (butuh qemu-system-x86)
make clean
```

`make test` menjalankan ke-**13** suite dari `TEST_SCRIPTS` dengan `./ninit-test`
(`-DNINIT_TESTING` isolasi cgroup per run): **8** butuh root/sudo (`smoke`, `sigterm`,
`config`, `zombie-reap-500`, `spawn-failure`, `cgroup-limits`, `respawn-cleanup`,
`state-machine`) karena menjalankan PID 1 di namespace terisolasi dan menguji
cgroup; **5** jalan tanpa root (`qemu-report`, `accounts`, `network`, `network-fault`,
`reliability`) terhadap rootfs sementara. `make integration` dan suite
lifecycle/image (`make test-lifecycle`, **9** skenario QEMU) terpisah dari
`make test`.

- **[`scripts/smoke-test.sh`](scripts/smoke-test.sh)** — banner, event loop
  (`main loop ready`), layanan dijalankan, `graceful shutdown`, tidak ada respawn
  setelah shutdown, latensi shutdown < 5000 ms (mengirim `SIGTERM`; diukur lewat
  `sync()` sehingga ambangnya longgar, override lewat `LATENCY_LIMIT_MS`).
- **[`scripts/test-sigterm.sh`](scripts/test-sigterm.sh)** — `SIGTERM` benar-benar
  *sampai* ke proses layanan: trap-nya jalan, `exit status=0x0` (bukan `0x9`),
  mask sinyal anak bersih, penutupan terjadi sebelum jendela grace 5 detik.
- **[`scripts/test-config.sh`](scripts/test-config.sh)** — urut topologis
  `:requires=` (berlian `a→b,c ; b→c` dan konfigurasi padat 64 layanan → tanpa
  stack overflow), config tak terbaca / 0 layanan / dependensi hilang / siklus /
  `:on_fail=rescue` (fork-retry & crash-loop `SVC_STATE_FAILED`) → `FATAL` +
  supervised rescue shell (`SigBlk=0`, Ctrl+C berfungsi), dan
  `/run/initctl` dibaca per baris (`poweroff\nreboot` → hanya `poweroff` yang
  dieksekusi).
- **[`scripts/test-zombie-reap-500.sh`](scripts/test-zombie-reap-500.sh)** — mem-boot
  `./ninit-test` sebagai PID 1 di `unshare` + `chroot` + `NINIT_CGROUP_BASE`,
  menelurkan 500 anak yatim berumur pendek, dan membuktikan PID 1 memanen semuanya
  dengan 0 zombie tersisa.
- **[`scripts/test-qemu-report.sh`](scripts/test-qemu-report.sh)** — menjaga
  pemeriksaan otomatis `run-qemu.sh` tidak longgar: log konsol tempat layanan
  console mati dan di-respawn ulang (`exit status`, `respawn delayed`, lebih
  dari satu PID unik) harus GAGAL, bukan LULUS. Dijalankan terhadap fixture
  log lewat `REPORT_ONLY=1` — tanpa root dan tanpa QEMU.
- **[`scripts/test-spawn-failure.sh`](scripts/test-spawn-failure.sh)** — jalur
  kegagalan spawn: penegakan dependensi di jalur respawn, pencegahan loop fork
  gagal tak terbatas pada layanan `once`, dan probe keaktifan proses grup
  sebelum pengiriman `SIGKILL` final.
- **[`scripts/test-cgroup-limits.sh`](scripts/test-cgroup-limits.sh)** — penegakan
  batas resource cgroup v2: batasan memori & OOM deterministik (`memory_max`),
  pembatasan fork (`pids_max`), pembersihan proses orphan saat respawn
  (`cgroup.kill`), serta verifikasi hierarki leaf cgroup.
- **[`scripts/test-respawn-cleanup.sh`](scripts/test-respawn-cleanup.sh)** *(butuh root)* — pembersihan respawn dan penahanan grandchild: pohon proses orphan dibersihkan bersama leaf cgroup-nya saat respawn; counter generation di-reset (T12).
- **[`scripts/test-state-machine.sh`](scripts/test-state-machine.sh)** *(butuh root)* — transisi state-machine formal dan telemetri saat boot, stop, respawn, dan shutdown (T10/T11/T13).
- **[`scripts/test-accounts.sh`](scripts/test-accounts.sh)** *(tanpa root)* — siklus dan kebijakan akun Phase A: `sane-accounts`, recovery dengan merge, vocabulary `doas`, dan alokasi UID first-free; terhadap root target sementara.
- **[`scripts/test-network.sh`](scripts/test-network.sh)** *(tanpa root)* — jaringan Phase B: `sane-net`, DNS/DHCP, Wi-Fi, dan helper TLS keluar.
- **[`scripts/test-network-fault.sh`](scripts/test-network-fault.sh)** *(tanpa root)* — injeksi fault jaringan dan jalur pemulihan stack reconnect/TLS.
- **[`scripts/test-reliability.sh`](scripts/test-reliability.sh)** *(tanpa root)* — Phase C: snapshot, rollback terverifikasi, upgrade bertahap, crash-window recovery, backup dan restore.

Contoh output dan penjelasan tiap pemeriksaan ada di
[doc/build-and-test.md](doc/build-and-test.md).

### Uji akhir: boot sebagai distro di QEMU

`make rootfs` membangun rootfs minimal (BusyBox 1.36.1 statis + `ninit`
sebagai `/sbin/init`), lalu `make qemu` mem-boot-nya di `qemu-system-x86_64`
dengan konsol serial:

```bash
make rootfs               # unduh + kompilasi busybox statis, susun distro/rootfs, bungkus initramfs
SECS=5 make qemu          # boot 5 detik, cetak konsol serial + pemeriksaan penanda boot & liveness console
make qemu                 # mode interaktif (keluar: Ctrl-A X)
```

Hasil nyata di sandbox (emulasi TCG tanpa KVM): banner
`=== ninit start (PID 1) v1.2.0 ===` dan `main loop ready` muncul di konsol
serial **~1,9–2,1 detik** setelah QEMU dijalankan, shell hidup di konsol
(`console:respawn:cttyhack /bin/sh -i`), dan di dalam guest `poweroff` benar-benar
**mematikan** mesin (`reboot: Power down`) sementara `reboot` benar-benar
**me-restart** (boot ninit kedua terlihat). Applet BusyBox dipetakan ulang lewat
wrapper `/sbin/{poweroff,reboot,halt}` → `/run/initctl`.

Detail (stdin layanan `/dev/null`, `cttyhack`, tabel sinyal BusyBox vs ninit),
hasil uji, dan *known limitations*-nya ada di
[doc/distro-builder.md](doc/distro-builder.md).

### Uji boot dan lifecycle

`make test-lifecycle` mem-boot image disk persisten di QEMU dan menggerakkan
konsol melalui **10** skenario lifecycle yang mencakup penyiapan akun, recovery
crash, dan rescue fail-closed: boot pertama tanpa kredensial default, penyiapan
terinterupsi, reboot sebelum penyiapan selesai, kata sandi ditolak lalu dicoba
ulang dengan berhasil, login normal, reboot berulang tanpa mengulang penyiapan,
recovery setelah konfigurasi akun rusak, recovery reliability lintas reboot,
`:on_fail=rescue` yang beralih ke rescue shell PID 1, dan konsol first-boot yang
tidak pernah memberi input sehingga timeout masuk rescue alih-alih menggantung.

```bash
make image            # wajib sekali: membangun distro/sane.img
make test-lifecycle   # 10 skenario QEMU; gagal keras di CI=true tanpa prasyarat/image, skip lokal (Make mencetak SKIP dan exit 0)
LIFECYCLE_LOGDIR=/tmp/my-logs make test-lifecycle
```

Setiap boot menulis transkrip serial ke `LIFECYCLE_LOGDIR` (set variabel ini
untuk mengumpulkan log di lokasi tetap; CI mem-pin-nya dan mengunggah artifact
`boot-lifecycle-logs`). Suite ini membutuhkan root atau `sudo` tanpa kata
sandi untuk loop device dan `util-linux` (`losetup`) untuk memeriksa dan
memperbaiki image antar-boot. Suite ini tidak pernah membuka PR sendiri.

Jalur recovery adalah bagian dari image: `recovery:once` menjalankan
`/usr/bin/sane-account-recovery` sebelum `firstboot` dan `getty`. `passwd`,
`group`, `shadow`, atau `doas.conf` yang rusak dibangun ulang dari baseline; bila
tidak ada hash kata sandi valid yang bertahan, penanda first-boot dihapus
sehingga penyiapan berjalan lagi alih-alih meninggalkan konsol terkunci.

Recovery reliability saat boot bersifat fail-closed dengan rescue shell yang
dapat diakses: `reliability:once`, `recovery:once`, dan `firstboot:once` membawa
`:on_fail=rescue`, sehingga kegagalan nonzero (atau kegagalan spawn)
menghentikan layanan hilir (`firstboot` dan `getty` tidak jalan pada filesystem
yang belum diperbaiki) **dan** memindahkan PID 1 ke rescue shell tersupervisi
(`/bin/sh` dengan signal mask bersih dan `/run/initctl` aktif), seiring error
dependensi/konfigurasi yang tidak valid. Ketiganya memakai `:timeout=0`, jadi
hang tidak diubah menjadi kegagalan timeout.

### Uji manual (chroot)

```bash
mkdir -p /tmp/myrootfs/{proc,sys,dev,run,tmp,etc,var/log,bin}
cp ninit /tmp/myrootfs/
cp /bin/busybox /tmp/myrootfs/bin/sh
printf 'shell:respawn:/bin/sh\n' > /tmp/myrootfs/etc/init.conf

sudo timeout -k 5 8 unshare --pid --fork --kill-child=SIGKILL \
     --mount --propagation private \
     sh -c 'mount -t proc proc /tmp/myrootfs/proc && exec chroot /tmp/myrootfs /ninit'
```

Varian `--mount --propagation private` + `mount -t proc` manual dipakai karena
`unshare --mount-proc=<dir>` ditolak dengan `EINVAL` di sebagian kernel.

## Konfigurasi

`/etc/init.conf` — satu layanan per baris, `nama:mode:perintah[:requires=a,b][:memory_max=16M][:cpu_max=50000 100000][:pids_max=50][:timeout=60]`:

```
# layanan wajib: jalankan sekali, jangan respawn
logd:once:/bin/sh -c 'exec >/var/log/logd.log 2>&1; ...'

# jaringan: respawn terus, jalan setelah logd siap, dibatasi memori 32M
net:respawn:/sbin/dhcpcd -B eth0:requires=logd:memory_max=32M

# daemon aplikasi: kuota CPU 50% dan maks 20 proses
app:respawn:/usr/bin/myapp:cpu_max=50000 100000:pids_max=20

# semua opsi sekaligus: memori 64M, kuota CPU 50%, maks 25 proses
db:respawn:/usr/bin/db:requires=logd:memory_max=64M:cpu_max=50000 100000:pids_max=25

# shell darurat
tty1:respawn:/bin/sh
```

`memory.swap.max` tidak perlu ditulis: ninit memaksa `0` otomatis pada leaf
setiap layanan yang memakai `:memory_max=`, sehingga batas memory tidak bocor
ke swap.

`/etc/fstab` — kolom `device mountpoint type options` (`dump`/`pass` opsional,
komentar `#` diabaikan):

```
proc     /proc  proc   rw,nosuid,nodev,noexec
tmpfs    /run   tmpfs  rw,nosuid,nodev,mode=0755,size=16m
tmpfs    /tmp   tmpfs  rw,nosuid,nodev,mode=1777,size=64m
```

Detail lengkap (grammar, tabel opsi, tabel sinyal, batas 64 layanan) ada di
[doc/configuration.md](doc/configuration.md).

## Struktur repository

```
ninit.c                  init system (satu translation unit: ninit.c + modul ninit_*.c)
Makefile                 make / make test / make lint / make clean
scripts/smoke-test.sh    uji PID 1 otomatis di chroot + unshare
scripts/test-sigterm.sh uji SIGTERM sampai ke layanan (bukan SIGKILL)
scripts/test-config.sh  uji urut dependensi, rescue mode, :on_fail=rescue, initctl per baris
scripts/test-zombie-reap-500.sh bukti PID 1 memanen 500 proses yatim (0 zombie)
scripts/test-qemu-report.sh uji pemeriksaan report() run-qemu.sh via fixture log
scripts/test-spawn-failure.sh uji dependensi jalur respawn + fork retry limit
scripts/test-cgroup-limits.sh uji cgroup v2 limits (memory, cpu, pids) & lifecycle
scripts/test-respawn-cleanup.sh uji pembersihan orphan respawn & grandchild (T12)
scripts/test-state-machine.sh uji transisi state-machine & telemetri :grace=
scripts/test-accounts.sh uji akun Phase A, policy doas & recovery
scripts/test-network.sh  uji jaringan Phase B (sane-net, DNS/DHCP, TLS)
scripts/test-network-fault.sh uji injeksi fault jaringan & pemulihan
scripts/test-reliability.sh uji Phase C snapshot, rollback & recovery
scripts/test-integration.sh uji silang-lapisan fstab<->kernel<->layanan via 1 boot QEMU
scripts/test-boot-lifecycle.sh 10 skenario lifecycle QEMU (via scripts/qemu_lifecycle.py)
scripts/build-rootfs.sh rootfs distro minimal (busybox statis + ninit PID 1)
scripts/run-qemu.sh     boot rootfs itu di QEMU: konsol serial + cek penanda
                        boot + cek liveness layanan console
scripts/lint-log-patterns.py linter string log, assertion, dan marker legacy
scripts/verify-format-strings.py linter keamanan format specifier printf (-Wformat=2)
distro/                  hasil distro builder (rootfs/, cache/, initramfs) - gitignored
doc/                     dokumentasi teknis (lihat di bawah)
.github/workflows/ci.yml CI: build statis, cek statis, smoke test, -Werror,
                      rootfs + boot QEMU + uji integrasi (job rootfs-distro)
SECURITY.md              kebijakan keamanan & cara melaporkan kerentanan
LICENSE                  MIT
```

## Dokumentasi

| Dokumen | Isi |
|---|---|
| [doc/architecture.md](doc/architecture.md) | urutan boot, event loop, sinyal, respawn, shutdown, cgroup, logging |
| [doc/account-security.md](doc/account-security.md) | Phase A: akun default, kebijakan kata sandi, CLI siklus `sane-accounts`, dan kebijakan eskalasi `doas` |
| [doc/configuration.md](doc/configuration.md) | format `/etc/init.conf`, `/etc/fstab`, `/run/initctl`, lokasi log |
| [doc/build-and-test.md](doc/build-and-test.md) | build statis, smoke test, CI, uji manual, troubleshooting |
| [doc/boot-pipeline.md](doc/boot-pipeline.md) | urutan boot, initramfs, Limine BIOS/UEFI, dan serah terima `switch_root` |
| [doc/package-format.md](doc/package-format.md) | tata letak arsip `.spm.tar.xz`, checksum, dan format jurnal |
| [doc/package-manager.md](doc/package-manager.md) | semantik install/remove/rollback `spm` dan kebijakan dependensi |
| [doc/distro-builder.md](doc/distro-builder.md) | rootfs minimal, initramfs, boot di QEMU, temuan integrasi |
| [doc/glossary-i18n.md](doc/glossary-i18n.md) | glosarium internasionalisasi, pemetaan terminologi, dan tabel string log |
| [doc/networking.md](doc/networking.md) | Phase B: `sane-net`, DNS/DHCP, Wi-Fi, reconnect, dan TLS keluar |
| [doc/reliability.md](doc/reliability.md) | Phase C: snapshot, rollback terverifikasi, upgrade bertahap, recovery, logging, backup dan restore |
| [doc/README.md](doc/README.md) | indeks dokumentasi + status & roadmap |
| [SECURITY.md](SECURITY.md) | model ancaman dan cara melaporkan masalah keamanan |

## Status

Rilis saat ini: **v1.2.0** (Catatan rilis lengkap ada di [RELEASE-NOTES-v1.2.0.md](RELEASE-NOTES-v1.2.0.md) dan riwayat perubahan di [CHANGELOG.md](CHANGELOG.md)).

### Catatan Perkembangan (Menuju v1.3.0)
> [!IMPORTANT]
> Biner engine inti (`ninit` PID 1 dan engine manajer paket `spm`) **tidak dibekukan fiturnya**; update pada core mungkin terasa lama karena pengembangan sedang difokuskan ke milestone **Daily Terminal Workstation**, dengan prioritas jaringan userspace, outbound TLS (`ca-certificates`, `mbedtls`, `curl`), dan login multi-user (`getty`, `udhcpc`, `doas`). Window manager dan lingkungan desktop grafis ditunda ke rilis v2.0/v3.0.

## Kontributor

- [Iky969](https://github.com/Iky969) — maintainer, `ninit` PID 1 dan engine inti
- [fyxm969](https://github.com/fyxm969) — resep toolchain self-hosting clawrza
- [fbri67](https://github.com/fbri67) — guard `safe_path()` dan resep `httpsget` statis di `contrib/muslbox`

## Lisensi

[MIT](LICENSE) © 2026 Iky969. Masalah keamanan: jangan buka issue publik —
ikuti [SECURITY.md](SECURITY.md).

Komponen pihak ketiga yang dibundel tetap memakai lisensi upstream masing-masing;
lihat [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md), [NOTICE](NOTICE), dan
penawaran tertulis sumber/relink di [SOURCE-OFFER.md](SOURCE-OFFER.md).
