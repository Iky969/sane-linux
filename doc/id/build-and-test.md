# Build dan pengujian

*[Bahasa Indonesia](build-and-test.md) | [English](../build-and-test.md)*

## Build

Butuh `build-essential`, `busybox-static`, `python3`, `shellcheck`, dan `openssl`:

```bash
sudo apt-get update && sudo apt-get install build-essential busybox-static python3 shellcheck openssl
make            # -> ./ninit  (flag hardening dari scripts/ninit-cflags.sh)
```

- Biner harus **statis** agar bisa dipakai tanpa loader di rootfs minimal.
- `Makefile` mengambil seluruh flag kompilasi dari `scripts/ninit-cflags.sh` (dipakai bersama `packages/ninit/build.sh`), termasuk `-Werror`, `-fstack-protector-strong`, `-Wformat=2`, dan `-D_FORTIFY_SOURCE=2`, sehingga warning menggagalkan build (`make clean && make`).
- Pada distro tanpa libc statis yang mendukung fortify (mis. `musl-gcc` di Alpine): probe hardening gagal dengan jelas alih-alih diam-diam membuang `-D_FORTIFY_SOURCE`; gunakan toolchain glibc untuk ninit.
- `make clean` menghapus `./ninit`. Biner hasil build diabaikan `.gitignore`.

## Static PIE (eksperimental, opt-in)

`make static-pie` membangun `./ninit-static-pie` dengan `-static-pie -fPIE`.
`make` dan `make ninit-test` default tidak berubah dan tetap memakai `-static`
biasa.

- Target mem-probe toolchain terlebih dahulu (`scripts/ninit-cflags.sh
  --check-static-pie`). Toolchain yang tidak mendukung gagal dengan pesan
  jelas; tidak pernah diam-diam kembali ke `-static`.
- Static PIE memiliki segmen `DYNAMIC` (relokasi mandiri) dan `DF_1_PIE`,
  tetapi tidak memiliki `PT_INTERP` maupun entri `DT_NEEDED`.
  `packages/ninit/build.sh` dan `scripts/build-package.sh` menerima tepat
  bentuk itu dan tetap menolak ELF dinamis biasa (`INTERP` atau `NEEDED`).
- Kompatibilitas yang benar-benar diuji dengan gcc 14.2 / glibc 2.41: target
  berhasil dibangun, `readelf` menunjukkan `DYNAMIC` + `FLAGS_1: PIE` tanpa
  `INTERP`/`NEEDED`. Boot QEMU rootfs distro dengan `init.conf` minimal dan
  `/sbin/init` = `ninit-static-pie` lolos semua pemeriksaan konsol
  (`main loop ready` sekitar 4 detik di TCG); dengan `init.conf` stok, baik
  build statis maupun static-PIE hanya mencapai `main loop ready` dan
  pemeriksaan `console` menunggu input `firstboot`. `musl-gcc` 1.2.5 berhasil
  menautkan static PIE, tetapi probe hardening menolaknya karena musl menerima
  `-D_FORTIFY_SOURCE=2` tanpa mengimplementasikannya (kebijakan yang sama
  dengan build default).

## Membangun rootfs distro

Build sebagai root meninggalkan rootfs milik root agar `doas` tetap `4755` dan file identitas tetap milik root; hanya artefak keluaran `initramfs.cpio.gz` dan `vmlinuz*` yang dikembalikan ke `SUDO_USER`. Build non-root selesai dengan peringatan kepemilikan eksplisit (file rootfs tetap milik builder, setuid `doas` tidak efektif) dan belum bisa dipakai sampai dibangun ulang sebagai root; pengelolaan `distro/` lewat `clean-distro` mungkin memerlukan sudo.

## Uji otomatis

```bash
make lint                                     # lint pola/format + ShellCheck pada 13 skrip produksi
make lint-shell                               # gate ShellCheck saja (fail-closed pada warning apa pun)
make test                                     # 13 suite TEST_SCRIPTS: 8 butuh root/sudo + 5 tanpa root
sudo -E BIN=./ninit-test sh ./scripts/smoke-test.sh          # 1) smoke test PID 1 (root)
sudo -E BIN=./ninit-test sh ./scripts/test-sigterm.sh        # 2) SIGTERM sampai ke layanan (root)
sudo -E BIN=./ninit-test sh ./scripts/test-config.sh         # 3) dependensi + rescue + :on_fail=rescue + initctl (root)
sudo -E BIN=./ninit-test sh ./scripts/test-zombie-reap-500.sh # 4) PID 1 memanen 500 anak yatim -> 0 zombie (root)
sh ./scripts/test-qemu-report.sh                             # 5) pemeriksaan harness run-qemu.sh (tanpa root)
sudo -E BIN=./ninit-test sh ./scripts/test-spawn-failure.sh  # 6) jalur kegagalan spawn (root)
sudo -E BIN=./ninit-test sh ./scripts/test-cgroup-limits.sh  # 7) batasan cgroup v2 & siklus orphan (root)
sudo -E BIN=./ninit-test sh ./scripts/test-respawn-cleanup.sh # 8) pembersihan respawn & grandchild (root)
sudo -E BIN=./ninit-test sh ./scripts/test-state-machine.sh   # 9) transisi state-machine & :grace= (root)
sh ./scripts/test-accounts.sh                                # 10) siklus akun & policy doas (tanpa root; root menguji owner)
sh ./scripts/test-network.sh                                 # 11) jaringan sane-net, DNS/DHCP, TLS (tanpa root)
sh ./scripts/test-network-fault.sh                           # 12) injeksi fault & pemulihan jaringan (tanpa root)
sh ./scripts/test-reliability.sh                             # 13) snapshot, rollback, recovery Phase C (tanpa root)
# Terpisah dari make test:
make integration                                             # integrasi lintas lapisan via 1 boot QEMU
make test-lifecycle                                          # 10 skenario lifecycle QEMU (scripts/qemu_lifecycle.py)
```

Detail gate ShellCheck: `make lint-shell` menjalankan
`shellcheck -S warning -e SC3043,SC3013` terhadap tepat 13 skrip shell produksi
(`build-package.sh`, `build-rootfs.sh`, `make-image.sh`, `provision-accounts.sh`,
`run-qemu.sh`, `sane-account-recovery`, `sane-accounts`, `sane-firstboot`,
`sane-install.sh`, `sane-reliability`, `spm`,
`packages/ninit/x/usr/bin/sane-net`, `packages/ninit/x/usr/bin/sane-ctl`).
Helper test, smoke, fuzz, dan file Python sengaja dikecualikan. `SC3043`
(`local`) dan `SC3013` (`-ef`) adalah pengecualian terdokumentasi: tidak
terdefinisi di POSIX ketat tetapi didukung semua shell target (dash, ash,
BusyBox sh). Severity info/style tidak digate; warning apa pun menggagalkan
build.

Recovery boot bersifat fail-closed dan tetap dapat diakses: `reliability:once`,
`recovery:once`, dan `firstboot:once` membawa `:on_fail=rescue`, sehingga exit
nonzero (atau kegagalan spawn) menghentikan layanan boot hilir
(`firstboot` dan `getty` tidak start pada filesystem yang belum diperbaiki)
**dan** menyerahkan kendali ke rescue shell tersupervisi PID 1 bersama
kegagalan config/dependensi. Catatan: ketiganya memakai `:timeout=0`, jadi
proses yang hang tidak diubah menjadi kegagalan timeout.

### Jumlah suite terukur (pass terakhir)

Diukur pada head branch dengan `export PATH=/usr/sbin:/sbin:$PATH`. Suite
privileged memakai `sudo -n -E` dan biner `ninit-test` ketat; dua suite paket
dijalankan dari salinan scratch baru karena `test-build-package.sh` membangun
ulang input BusyBox (jangan pernah menjalankannya di checkout bersama).

| Suite | Invokasi | Hasil terukur |
|---|---|---|
| Zombie reap (500) | `sudo -E BIN=./ninit-test sh scripts/test-zombie-reap-500.sh` | 11 `[ OK ]`, 0 `[FAIL]` (`zombies_at_1s=0`, `I2 PASS`) |
| Smoke test PID 1 | `sudo -E BIN=./ninit-test sh scripts/smoke-test.sh` | 7 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Propagasi SIGTERM | `sudo -E BIN=./ninit-test sh scripts/test-sigterm.sh` | 22 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Config / initctl | `sudo -E BIN=./ninit-test sh scripts/test-config.sh` | 262 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Harness laporan QEMU | `sh scripts/test-qemu-report.sh` | 21 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Jalur kegagalan spawn | `sudo -E BIN=./ninit-test sh scripts/test-spawn-failure.sh` | 37 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Batas cgroup v2 | `sudo -E BIN=./ninit-test sh scripts/test-cgroup-limits.sh` | 91 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Pembersihan respawn | `sudo -E BIN=./ninit-test sh scripts/test-respawn-cleanup.sh` | 15 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| State machine | `sudo -E BIN=./ninit-test sh scripts/test-state-machine.sh` | 47 `[ OK ]`, 0 `[FAIL]` (`RESULT: PASS`) |
| Akun (tanpa root) | `sh scripts/test-accounts.sh` | 438 lulus, 0 gagal |
| Akun (root) | `sudo -n -E sh scripts/test-accounts.sh` | 440 lulus, 0 gagal |
| Reliability | `sh scripts/test-reliability.sh` | 815 lulus, 0 gagal |
| SPM | `bash scripts/test-spm.sh` | 48 lulus, 0 gagal |
| Build package | `bash scripts/test-build-package.sh` (isolated checkout) | 17 lulus, 0 gagal |
| Build rootfs | `sh scripts/test-build-rootfs.sh` (isolated checkout) | 52 lulus, 0 gagal |
| Jaringan | `sh scripts/test-network.sh` | 101 lulus, 0 gagal |
| Fault jaringan | `sh scripts/test-network-fault.sh` | 153 lulus, 0 gagal |

CI menjalankan seluruh baterai 13 suite `make test` (menjalankan
`test-accounts.sh` di bawah `sudo -E` agar pemeriksaan kepemilikan root ikut
dieksekusi).

### 1. Smoke test PID 1 (`scripts/smoke-test.sh`)

Cara kerja:

1. Membuat rootfs sementara (`mktemp -d`), menyalin biner uji ke `<root>/ninit`
   dan busybox statis ke `<root>/bin/sh`, lalu menulis
   `/etc/init.conf` berisi `shell:respawn:/bin/sh`.
2. Menjalankan ninit sebagai **PID 1** di PID + mount namespace baru:

   ```bash
   unshare --pid --fork --kill-child=SIGKILL --mount --propagation private \
       sh -c 'mount -t proc proc <root>/proc && exec chroot <root> /ninit'
   ```

3. Menunggu sampai ninit benar-benar jalan (banner + `main loop ready`).
4. Mengirim `SIGTERM` ke PID 1 namespace lewat `kill` dari host, mengukur latensi.
5. Memeriksa log dan keluar dengan status non-zero bila ada yang gagal.

Pemeriksaan yang dijalankan:

| Pemeriksaan | Arti |
|---|---|
| banner `ninit start (PID 1)` | init benar-benar start sebagai PID 1 |
| `main loop ready` | parsing konfigurasi + spawn awal berhasil, event loop jalan |
| `started shell` | layanan dari `init.conf` dijalankan |
| `graceful shutdown` | `SIGTERM` diproses dan jalur shutdown dieksekusi |
| tidak ada respawn setelah shutdown | regresi "respawn saat shutdown" tidak kembali |
| latensi `SIGTERM → berhenti < 5000 ms` | loop tidak terblokir `sleep()`/respawn; diukur lewat `sync()` yang fluktuatif di VPS/CI, ambang bisa dioverride lewat `LATENCY_LIMIT_MS` |

Script memakai `sudo` sendiri bila bukan root, membersihkan rootfs + proc lewat
`trap`, dan mencetak seluruh log ninit agar kegagalan bisa dibaca langsung.

### 2. Test SIGTERM ke layanan (`scripts/test-sigterm.sh`)

Uji ini menjaga satu bug halus: anak hasil `fork()` mewarisi **signal mask** PID 1
(`main()` memblokir `SIGTERM`/`SIGCHLD`/`SIGINT`/`SIGUSR1`/`SIGUSR2` untuk
`ppoll`). Bila mask itu tidak dibersihkan di anak, layanan tidak pernah menerima
`SIGTERM`: trap-nya tidak jalan, jendela grace 5 detik habis, dan init memakai
`SIGKILL` — layanan yang sebenarnya sopan pun tampak "keras kepala".

Script menyiapkan rootfs dengan satu layanan uji yang menutup diri lewat trap
(ditulis ke `/sigterm-service.sh` di dalam rootfs):

```sh
#!/bin/sh
trap 'echo "Received SIGTERM, bye!"; exit 0' TERM
echo "sigterm-service: waiting for SIGTERM (pid $$)"
while true; do sleep 1; done
```

dengan `/etc/init.conf` berisi `sigterm-test:once:/sigterm-service.sh`, lalu
mengukur waktu dari `SIGTERM` sampai baris `exit status` muncul di log.

| Pemeriksaan | Arti |
|---|---|
| `waiting for SIGTERM` | layanan uji benar-benar start |
| bit `SIGTERM` (`0x4000`) tidak ada di `SigBlk` proses layanan | mask warisan PID 1 sudah dibersihkan di anak |
| `Received SIGTERM, bye!` | trap milik layanan jalan → sinyal benar-benar diantarkan |
| `exit status=0x0` dan tidak ada `0x9` | layanan keluar sendiri, bukan dibunuh paksa `SIGKILL` |
| ack < 4000 ms (jendela grace 5000 ms) | shutdown tidak bergantung pada fallback `SIGKILL` |

Bila `ps` tidak menemukan proses layanan, pemeriksaan mask dilewati dengan
penanda `[ -- ]`; pemeriksaan lain tetap menentukan hasil. Contoh log yang lulus
(layanan busybox `sh` menunggu `sleep 1` selesai, jadi ack-nya sekitar 1 detik):

```
  | [2026-01-01 00:00:00] ninit: started sigterm-test (pid 3)
  | [2026-01-01 00:00:00] [service] sigterm-service: waiting for SIGTERM (pid 3)
  | [2026-01-01 00:00:00] ninit: main loop ready
  | [2026-01-01 00:00:05] ninit: graceful shutdown (cmd=1126301404)
  | [2026-01-01 00:00:06] ninit: sigterm-test (pid 3) exit status=0x0
  | [2026-01-01 00:00:06] [service] Received SIGTERM, bye!
```

### 3. Uji konfigurasi & IPC (`scripts/test-config.sh`)

Uji ini mengunci reliabilitas parser, `:on_fail=rescue`, supervised rescue mode,
dan streaming `/run/initctl` across isolated rootfs runs:

| Bagian | Yang diperiksa |
|---|---|
| 1a | dependensi berlian (`a:requires=b,c` + `b:requires=c`) dijalankan berurutan `c → b → a` dan **tidak** dilaporkan sebagai cycle |
| 1b | konfigurasi padat tepat 64 layanan (`root` butuh `s2..s64`, `s63` butuh `s62,s61`) → 64/64 dijalankan tanpa `FATAL` |
| 2 | `web:once:echo web:requires=db` → `FATAL: Dependency 'db' for 'web' not found` + supervised rescue shell; `main loop ready` tidak pernah muncul |
| 2d | kehabisan fork-retry (`pids.max=2`, `:on_fail=rescue`) → `SVC_STATE_FAILED` masuk ke supervised rescue shell (`Enter rescue`, `/run/initctl` tetap hidup) |
| 2e | respawn crash-loop menuju `SVC_STATE_FAILED` dengan `:on_fail=rescue` → membatalkan dependen & masuk ke supervised rescue shell |
| 3a | `printf 'poweroff\nreboot\n' > /run/initctl` → hanya baris pertama yang dieksekusi (`reboot` tidak pernah dilaporkan) |
| 3b | `printf 'status\npoweroff\n' > /run/initctl` → baris pertama tetap dicatat (`initctl cmd: 'status'`) dan `poweroff` di baris kedua tetap dieksekusi |
| 4a | config tidak bisa dibuka (dan config dengan 0 layanan valid) → `Config failed to read/parse!` / no valid services + supervised rescue shell; `main loop ready` tidak pernah muncul |
| 4b | siklus `a:requires=b` + `b:requires=a` → `FATAL: CYCLE DETECTED` + rescue shell, dan `SigBlk` shell itu `0` (Ctrl+C berfungsi; biner lama mewarisi `0000000000014a02`) |
| 4c | keluar dari rescue shell (`EOF`/`exit`) → PID 1 tetap hidup memanen exit shell dan me-respawn shell secara terbatas |

**Kenapa bagian 1b penting.** `sort_services()` versi lama menandai node saat
di-*expand*, bukan saat di-*push*, sehingga layanan yang masih "pending" di stack
bisa di-push berulang. Pada konfigurasi 1b `stack_top` mencapai 65 untuk
`stack[64]`. Terbukti dengan AddressSanitizer pada kode sebelum perbaikan (harness
yang memanggil `sort_services()` langsung):

```
==1731==ERROR: AddressSanitizer: stack-buffer-overflow ...
WRITE of size 4 ... in sort_services ninit-old.c:250
    [672, 928) 'stack' (line 228) <== Memory access at offset 928 overflows this variable
```

Versi sekarang menandai `temp_visited[...] = 1` **sebelum** `stack[stack_top++]`
dan menolak push saat `stack_top >= MAX_SERVICES`, jadi satu layanan hanya masuk
stack sekali. Bagian 1b juga menjaga agar konfigurasi valid selalu berakhir di
64/64 `started` tanpa `FATAL`.

**Kenapa bagian 4 penting.** Sebelum v1.0.0, `parse_config()` yang gagal hanya
menulis `config gagal, masuk rescue mode` lalu **melanjutkan boot** dengan nol
layanan, dan rescue shell (jalur dependensi/siklus) mewarisi signal mask PID 1 —
`SIGINT` tetap diblokir sehingga Ctrl+C di shell darurat tidak berfungsi.
`enter_rescue_mode()` memanggil `ensure_rescue_fds()` (mempertahankan `/run/initctl`
dan `/run/log.fifo` dengan `O_CLOEXEC`) lalu masuk ke `rescue_loop()` untuk
men-fork `/bin/sh` berulang dengan mask sinyal dan `SIGPIPE`/`SIGCHLD` bersih,
sehingga PID 1 tidak pernah mati meski rescue shell keluar.
Bagian 4b membaca `/proc/<pid>/status` shell darurat dan menuntut `SigBlk=0`;
pada biner lama nilainya `0000000000014a02` (bit `SIGINT` + `SIGTERM` + `SIGCHLD`
+ `SIGUSR1` + `SIGUSR2` terpasang).

### Kenapa bukan `unshare --mount-proc=<dir>`?

Pada sebagian kernel (termasuk sandbox/CI tertentu) util-linux melakukan
bind-mount lalu mengubah mount propagation, dan kernelnya menolak dengan:

```
unshare: cannot change <dir>/proc filesystem propagation: Invalid argument
```

Varian `--mount --propagation private` + `mount -t proc` manual memiliki efek yang
sama (PID namespace + mount namespace + `proc` ter-mount untuk chroot) tetapi
portabel. Perintah manual asli tetap bisa dipakai di mesin yang mendukungnya:

```bash
sudo timeout 5 unshare --pid --fork --mount-proc=/tmp/myrootfs/proc chroot /tmp/myrootfs /ninit
```

### 4. Pemeriksaan harness run-qemu.sh (`scripts/test-qemu-report.sh`)

Kenapa ada: catatan PR #1 ("Temuan berikutnya") — `run-qemu.sh` mode otomatis
bisa melaporkan LULUS padahal layanan console mati. Baris `started console`
ditulis `spawn_service()` saat *fork*, bukan setelah `exec` berhasil, sehingga
`console:respawn:/bin/does-not-exist` menghasilkan `started console` berulang
(diselingi `exit status=0x7f00` dan `respawn delayed`) sementara tiga pemeriksaan
lama tetap cocok semua.

Cara kerja: `scripts/run-qemu.sh` dijalankan dengan `REPORT_ONLY=1` terhadap
fixture log konsol — tidak ada QEMU yang di-boot, tidak butuh root. Setiap
skenario menuntut kode keluar DAN baris pemeriksaan spesifik yang diharapkan,
sehingga kegagalan tidak boleh datang dari pemeriksaan yang salah sasaran:

| Skenario | Fixture | Hasil diharapkan |
|---|---|---|
| 1 | boot sehat (tiap baris ninit dobel: `/dev/kmsg` + stderr) | LULUS; `console start tepat satu PID` membuktikan deduplikasi baris |
| 2 | console mati + respawn loop (pembuktian regresi PR #1) | GAGAL oleh 3 pemeriksaan liveness baru (PID unik, `exit status`, `respawn delayed`) — sementara pemeriksaan lama tetap `[ OK ]`, bukti lama harness akan LULUS |
| 3 | console keluar sekali, satu PID | GAGAL oleh pemeriksaan `exit status` saja |
| 4 | kernel panic | GAGAL oleh `absent Kernel panic` |
| 5 | `started console` tidak pernah muncul | GAGAL; hitungan PID unik = 0 |
| 6 | `main loop ready` tidak pernah muncul | GAGAL; `ready_ms` kosong |
| 7 | console sehat, layanan respawn LAIN (`web`) tertunda | LULUS; `web: respawn delayed` tidak menyeret harness (check ter-scope ke console) |

Pemeriksaan liveness yang dijaga (ada di `report()` `scripts/run-qemu.sh`):
jumlah PID unik pada `started console (pid N)` harus tepat satu; baris
`console (pid N) exit status` dan `console: respawn delayed` tidak boleh muncul.
Pemeriksaan respawn **di-scope ke console** (bukan `respawn delayed` generik):
layanan respawn lain yang menunda jendela respawn adalah perilaku normal pada
`init.conf` multi-layanan — pola global akan memberi GAGAL palsu (catatan
review PR #6).

Pemakaian: `sh ./scripts/test-qemu-report.sh` (sudah termasuk `make test`
dan CI).

### 5. Jalur kegagalan spawn (`scripts/test-spawn-failure.sh`)

Kenapa ada: audit eksternal atas `main` (af3388f) menuduh kegagalan `fork()`
mengunci PID 1 dalam `do ... while (progress)` sehingga tidak pernah kembali ke
`ppoll()`. Dugaan itu tidak terbukti saat direproduksi — `spawn_service()`
sudah men-set `last_start` SEBELUM `fork()`, jadi jendela `RESPAWN_DELAY`
memaksa loop keluar. Pengujian ulang jalur yang sama menemukan dua cacat nyata
yang justru tidak tercakup suite mana pun:

1. `respawn_services()` tidak membaca dependensi sama sekali, sehingga layanan
   yang sudah "dibatalkan" karena dependensi `once`-nya gagal tetap
   dihidupkan ulang selamanya — urutan `requires=` dilanggar lewat jalur respawn.
2. Layanan `once` yang `fork()`-nya gagal tidak punya jalur retry (`respawn_services()`
   hanya menangani `svc->respawn`) dan tidak pernah mencapai state terminal: ia
   tertinggal di `SVC_STATE_STOPPED` selamanya sementara dependennya menunggu
   tanpa pesan.

Cara kerja (butuh root; `sudo make test`):

| Skenario | Konfigurasi | Yang dituntut |
|---|---|---|
| 1 | `boot:once` keluar 3 + `app:respawn:requires=boot` | `app` dibatalkan dan `started app` TIDAK pernah muncul |
| 2 | `ping:once` (pemicu SIGCHLD) + `slow:once` tidur 4 s + `app:respawn:requires=slow` | baris `SLOW-DONE` mendahului `APP-START` di `/var/order` |
| 3 | `boot:once` + `app:respawn:requires=boot`, `fork()` dipaksa EAGAIN | `boot` berakhir `FAILED` setelah maks. 3 percobaan, `app` dibatalkan, `main loop ready` tetap tercetak |

Skenario 2 butuh layanan `ping`: tanpa peristiwa SIGCHLD, event loop lama
memblokir di `ppoll()` tanpa timeout sampai `slow` selesai, sehingga jalur
respawn yang salah tidak pernah dieksekusi dan testnya jadi hampa.

Skenario 3 memaksa `fork()` gagal secara deterministik lewat controller
`pids` di cgroup v2: proses yang akan menjadi ninit memindahkan dirinya ke
cgroup dengan `pids.max=1` sebelum `exec`, jadi setiap `fork()` berikutnya
mengembalikan `EAGAIN`. `RLIMIT_NPROC` (`ulimit -u`) tidak bisa dipakai karena
kernel mengecualikan uid 0 darinya. Bila cgroup v2 atau delegasi `pids` tidak
tersedia, skenario ini dicetak `[ -- ]` (dilewati) tanpa membuat suite gagal.

Pemakaian: `sudo sh ./scripts/test-spawn-failure.sh` (sudah termasuk
`make test` dan CI). Variabel: `WAIT1`/`WAIT2`/`WAIT3` jendela observasi tiap
skenario.

### 6. Batasan resource cgroup v2, validasi parser & siklus hidup orphan (`scripts/test-cgroup-limits.sh`)

Kenapa ada: Suite pengujian otomatis untuk memverifikasi penegakan batas memori (OOM), batas PID (fork limit EAGAIN), batas CPU, verifikasi nilai leaf cgroup v2 (`memory.max`, `cpu.max`, `pids.max`), urutan opsi bebas, validasi semantik parser (format valid vs malformed dengan penanganan graceful), toleransi environment nested/container pada subtree control, interaksi PR #9 (layanan `once` + `pids_max=1` fork EAGAIN -> retry habis -> FAILED -> pembatalan dependen), serta pembersihan siklus hidup orphan via `cgroup_kill_service` pada jalur exit layanan `respawn` maupun `once` sebelum `rmdir`.

Mode file git & kebersihan host (host hygiene):
- File `scripts/test-cgroup-limits.sh` memiliki mode berkas git **`100755`** (`chmod +x`). Mode izin eksekusi ini dipertahankan secara ketat pada tree repositori agar script dapat langsung dieksekusi oleh CI dan proses pengujian lokal tanpa memerlukan `chmod` manual.
- Suite dilengkapi fungsi trap `cleanup()` komprehensif yang secara otomatis melepas unshare mount (`umount -R`), menghapus direktori kerja rootfs sementara, menyapu bersih seluruh leaf cgroup `/sys/fs/cgroup/ninit/*` menggunakan `cgroup.kill` dan `rmdir`, serta membersihkan ephemeral cgroup yang terdaftar dalam `CG_DYNAMIC` sehingga sistem host terbebas dari artefak cgroup yang menggantung setelah pengujian selesai.

Cara kerja (butuh root; `sudo make test`):

| Skenario | Konfigurasi | Yang dituntut |
|---|---|---|
| 1 | `mem_test:once:/bin/mem_hog:memory_max=16M` | Workload alokasi melebihi 16MB deterministik memicu OOM killer kernel (`SIGKILL`, exit status `0x9`); ninit mencatat batas `memory.max = 16M`, menangani exit status tanpa crash, dan membersihkan leaf cgroup. |
| 2 | `pids_test:once:/bin/fork_test:pids_max=5` | Proses induk melakukan fork anak loop; setelah 5 proses dalam cgroup tercapai, fork berikutnya deterministik ditolak dengan `EAGAIN` (`EAGAIN_CONFIRMED count=4`); leaf cgroup dibersihkan setelah selesai. |
| 3 | `leak:respawn:/bin/sh /bin/leak.sh` | Pemimpin layanan keluar setelah membuat proses anak background (`sleep 300 &`); `cgroup_kill_service` menyapu bersih seluruh proses orphan pada jeda `RESPAWN_DELAY` sebelum generasi baru dihidupkan (`LINGERING_ORPHANS=0`); leaf cgroup dibersihkan saat shutdown. |
| 4 | `limits_audit:once:...:pids_max=20:cpu_max=50000 100000:memory_max=32M` | Nilai batas terbaca langsung dari filesystem leaf cgroup (`33554432` byte pada `memory.max`, `50000 100000` pada `cpu.max`, `20` pada `pids.max`), membuktikan controller terdelegasi dan parser mendukung urutan tag bebas. |
| 5 | `valid_svc:once:...:memory_max=64M:cpu_max=50000 100000:pids_max=25` + opsi rusak (`64MB`, `-100M`, `corrupted!@#`, `invalid 100000`, `50000  100000`, `50000`, `-5`, `invalid`, `0`) | Parser menolak nilai rusak dengan log peringatan informatif (`invalid ..., limit ignored`), batas rusak TIDAK pernah diterapkan ke leaf cgroup, limit valid tetap diterapkan ke `valid_svc` (`VALID_OK`), event loop berjalan stabil, dan shutdown bersih. |
| 6 | `svc_nested:once:...:pids_max=10` pada subtree control read-only (tiruan nested/container) | Kegagalan penulisan subtree control ditoleransi dengan log informatif `(nested/container tolerant)` tanpa menghentikan boot; layanan berhasil di-spawn (`NESTED_OK`), event loop tetap responsif, dan shutdown bersih. |
| 7 | `boot_pr9:once:exit 0` + `app_dep:respawn:exit 0:requires=boot_pr9` dalam cgroup berbatas `pids.max=1` | Cgroup exhaustion memicu kegagalan `fork()` dengan `EAGAIN`; layanan `once` mencoba ulang hingga batas `MAX_SPAWN_RETRY` (3x) tanpa busy-loop, lalu bertransisi ke status `FAILED`; layanan dependen `app_dep` dibatalkan secara deterministik (`service 'app_dep' cancelled: dependency 'boot_pr9' failed`). |
| 8 | `orphan_maker:once:/bin/sh /bin/once_fork.sh` (menelurkan `sleep 300 &`) + `checker:once:...:requires=orphan_maker` | Saat layanan `once` keluar (`exit 0`), `cgroup_kill_service` menyapu bersih proses anak/orphan sebelum `rmdir`; leaf cgroup `orphan_maker` berhasil dihapus tanpa kegagalan `EBUSY` (`Device or resource busy`); layanan dependen `checker` memverifikasi tidak ada proses orphan yang bertahan (`LINGERING_ONCE_ORPHANS=0`), pembersihan leaf cgroup terjadi sebelum `graceful shutdown`, dan sistem shutdown bersih. |

Pemakaian: `sudo sh ./scripts/test-cgroup-limits.sh` (sudah termasuk `make test`
dan CI). Variabel: `WAIT1` sampai `WAIT8` jendela observasi tiap skenario.

### 7. Uji integrasi lintas lapisan (`scripts/test-integration.sh`)

Kenapa ada: suite 1–5 menguji satu lapisan pada satu waktu (parser di chroot,
report() lewat fixture). Inkonsistensi ANTAR lapisan lolos dari semuanya —
misalnya escape oktal fstab yang benar di unit test tapi `mount()` gagal di
kernel asli, atau opsi data yang terbaca parser namun hilang saat rootfs
di-pack ke initramfs.

Cara kerja (butuh root + QEMU; `sudo make integration`):

1. Menulis fixture `fstab` (entri normal `size=1m`, mountpoint ber-escape
   oktal `/mnt/a\040b`, dan duplikat mountpoint) + `init.conf` berisi layanan
   `mountproof:once:` yang membaca `/proc/mounts` dari DALAM guest.
2. Membangun rootfs lewat hook `EXTRA_FSTAB`/`EXTRA_INIT_CONF`
   `scripts/build-rootfs.sh`, lalu SATU boot QEMU via `run-qemu.sh`.
3. Menuntut hasil lintas lapisan:

| Pemeriksaan | Arti |
|---|---|
| `fstab: mount ... [data: size=1m] ok` | opsi data fstab benar-benar diteruskan ke `mount()` kernel |
| `fstab: mount tmpfs -> /mnt/a b ... ok` | dekode escape oktal bekerja terhadap kernel nyata (regresi PR #3-C1) |
| `skipped (duplicate mountpoint` | entri duplikat tidak di-mount dua kali (regresi PR #3-C2) |
| `INTEGRATION-MOUNT-VISIBLE` | mount fstab terlihat dari `/proc/mounts` sudut pandang layanan |
| urutan baris konsol | semua aktivitas `fstab:` mendahului layanan pertama dan `main loop ready` |
| `report()` LULUS | boot ber-fstab uji tetap memenuhi harness standar (bagian 4) |

Catatan TCG: mode otomatis kini memakai `-cpu max` bila `/dev/kvm` tidak ada.
Tanpa itu, CPU default `qemu64` tidak punya AVX dan toolchain host modern
(x86-64-v3, mis. Ubuntu 26.04) langsung SIGILL — kernel panic jauh sebelum
banner ninit, tanpa petunjuk penyebabnya.

Pemakaian: `sudo sh ./scripts/test-integration.sh` (CI: step job `rootfs-distro`
dengan `BUSYBOX_MODE=source`). Variabel: `SECS=40` (jendela boot TCG),
`BUSYBOX_MODE` diteruskan ke build-rootfs.

Catatan `BUSYBOX_MODE`: suite default memakai `auto` (sama seperti
`build-rootfs.sh`), sehingga rootfs di kompilasi dari sumber dan menyediakan
applet `flock` yang wajib untuk `spm`. Mode `prebuilt` hanya bisa dipakai bila
BusyBox prebuilt menyediakan applet `flock`; BusyBox bawaan Ubuntu tidak
menyediakannya sehingga build gagal tertutup. Hook `EXTRA_FSTAB`/
`EXTRA_INIT_CONF` tidak bergantung mode, tetapi **isi rootfs bisa berbeda**
antar mode — mis. set applet dari sumber (`defconfig`) tidak selalu sama dengan
`busybox-static` cadangan.

## Uji manual di chroot (tanpa script)

```bash
# 1. rootfs dummy
mkdir -p /tmp/myrootfs/{proc,sys,dev,run,tmp,etc,var/log,bin}
cp ninit /tmp/myrootfs/
cp /bin/busybox /tmp/myrootfs/bin/sh
printf 'shell:respawn:/bin/sh\n' > /tmp/myrootfs/etc/init.conf

# 2. jalankan sebagai PID 1 di namespace baru
sudo timeout -k 5 8 unshare --pid --fork --kill-child=SIGKILL --mount --propagation private \
    sh -c 'mount -t proc proc /tmp/myrootfs/proc && exec chroot /tmp/myrootfs /ninit'
```

Log lengkap juga tersimpan di `/tmp/myrootfs/var/log/ninit.log` (di dalam chroot).

Menjalankan langsung di VM sebagai init sungguhan (uji akhir):

```bash
install -m0755 ninit /sbin/init      # pastikan /etc/init.conf sudah ada
```

Cara yang sudah otomatis ada di repo: `make rootfs && make qemu` -- rootfs
minimal (BusyBox statis) + initramfs di-boot QEMU dengan konsol serial; lihat
[distro-builder.md](distro-builder.md).

## CI (`.github/workflows/ci.yml`)

Workflow berjalan di runner `ubuntu-latest` dengan seluruh action ter-pin SHA pada lima job:
- `security-scan`: pemindaian riwayat komit untuk mencegah kebocoran secret atau kredensial via Gitleaks (`gitleaks-action`).
- `build-and-smoke-test`: install `build-essential`, `busybox-static`, `python3`, `shellcheck`, `openssl` → `make` (flag hardening bersama dari `scripts/ninit-cflags.sh`) → cek biner statis lewat `readelf` (tidak boleh ada `INTERP`) → `make lint` (pola/format + `lint-shell` pada 13 skrip produksi) → `make ninit-test` → menjalankan seluruh **13** suite `make test` (8 root lewat `sudo -E BIN=./ninit-test` plus `sudo -E sh ./scripts/test-accounts.sh` untuk pemeriksaan kepemilikan root, dan 4 suite tanpa root lainnya) serta memeriksa tidak ada kebocoran cgroup `/sys/fs/cgroup/ninit*` → fuzz harness.
- `rootfs-distro`: membangun `rootfs`, menjalankan boot QEMU (`sudo SECS=20 sh ./scripts/run-qemu.sh`, dengan kernel Alpine terverifikasi SHA-256), `test-integration.sh` dengan `BUSYBOX_MODE=source`, serta regresi kernel-panic dengan `BIN=./ninit-test`.
- `boot-lifecycle`: membangun rootfs dari sumber (BusyBox dengan applet `flock`), lalu `make image` dan ke-10 skenario siklus hidup QEMU (`make test-lifecycle`, gagal eksplisit bila `CI=true` dan prasyarat tidak terpenuhi).
- `clawrza-packages`: membangun tiga resep paket self-hosting dan memasangnya dengan `spm` ke root sementara sambil memverifikasi checksum payload.

## Troubleshooting

| Gejala | Penyebab & solusi |
|---|---|
| `unshare: cannot change ... filesystem propagation: Invalid argument` | Kernel menolak perubahan propagation; pakai varian `--mount --propagation private` seperti di atas. |
| Proses uji perlu `SIGKILL` (exit 137) | `shutdown_all()` menunggu jendela grace 5 detik; beri `timeout -k` lebih panjang dari 5 detik, atau kirim `SIGUSR1`/`SIGUSR2` untuk jalur force. |
| Exit code 124 dari `timeout` | Normal: proses berhenti sendiri setelah `SIGTERM`. |
| `ninit must be run as PID 1` | Dipanggil bukan sebagai PID 1; gunakan `unshare --pid --fork` (di dalam container juga perlu namespace PID baru). |
| `cgroup: mkdir ... failed: Permission denied` | Tidak berjalan sebagai root, atau `/sys/fs/cgroup` sudah dikelola sistem lain. Kegagalan ini hanya di-log; init tetap jalan. |
| Layanan tidak dapat dijalankan, `execl` gagal | `/bin/sh` tidak ada di rootfs; pasang busybox statis sebagai `/bin/sh`. |
| Log layanan tidak muncul | `/run` harus ter-mount `tmpfs` (otomatis oleh `setup_pseudo_fs()`) dan layanan menulis ke stdout/stderr. |
| Layanan `exit status=0x9` (dibunuh paksa) | `SIGTERM` tidak sampai ke layanan: mask sinyal warisan PID 1 tidak dibersihkan, atau layanan memang mengabaikan `SIGTERM`. Verifikasi dengan `sudo sh ./scripts/test-sigterm.sh`. |
| `collect2: cannot find -lc` saat build | Libc statis tidak terpasang; gunakan `gcc-multilib`/`libc6-dev-static` sesuai distro. ninit membutuhkan libc yang mendukung fortify, jadi `musl-gcc` ditolak oleh probe hardening. |
| Pesan fstab hanya di console, bukan di file log | Urutan yang disengaja: `mount_fstab()` berjalan sebelum `/var/log/ninit.log` dibuka. |
| `FATAL: Dependency '<x>' for '<y>' not found` | `:requires=` menunjuk layanan yang tidak ada di `/etc/init.conf` (termasuk bila barisnya terpotong karena melewati batas 64 layanan). Init masuk rescue shell; perbaiki konfigurasi lalu boot ulang. |
| `FATAL: CYCLE DETECTED at <x> -> <y>` | Dependensi melingkar; pecahkan salah satu `:requires=` agar tidak ada siklus. |
| `FATAL: Stack overflow in topological sort!` | Jaring pengaman `sort_services()`; bila muncul pada konfigurasi < 64 layanan, laporkan sebagai bug. |
