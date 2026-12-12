# Kebijakan Keamanan

*[Bahasa Indonesia](SECURITY.id.md) | [English](SECURITY.md)*

`ninit` adalah **init system (PID 1) eksperimental** untuk eksperimen build
distro/OS sendiri, bagian dari distribusi S.A.N.E Linux (`spm`, installer, alat
akun, jaringan, dan tool reliability ikut tercakup). Ia berjalan dengan hak
penuh root, jadi bug di sini bisa berakibat fatal pada sistem yang memakainya.
Dokumen ini menjelaskan cara melaporkan masalah keamanan dan apa saja yang
termasuk/ tidak termasuk cakupan.

## Versi yang didukung

| Versi | Didukung |
|---|---|
| `main` (rilis terbaru: **v1.2.0**) | ✅ |
| Commit/tag lama | ❌ (silakan uji ulang di `main` dulu) |

Perbaikan keamanan hanya di-commit ke branch `main`.

## Melaporkan kerentanan

**Jangan** buka issue publik untuk masalah keamanan. Gunakan salah satu jalur privat:

1. **GitHub Private Vulnerability Reporting** (disarankan):
   tab **Security → Report a vulnerability** di
   <https://github.com/Iky969/sane-linux/security/advisories/new>.
2. **Email:** `ryuzarza@gmail.com` dengan subjek `[SECURITY] ninit: <ringkas>`.

Sertakan bila ada:

- versi/commit yang diuji (`git rev-parse HEAD`) dan cara build (`make` + versi gcc),
- lingkungan: distro, kernel (`uname -a`), apakah diuji sebagai PID 1 asli atau
  di dalam `unshare`/`chroot`/container,
- isi `/etc/init.conf` dan/atau `/etc/fstab` minimal yang memicu masalah,
- langkah reproduksi + bukti (log, `readelf`, `strace`, core dump),
- dampak yang mungkin (DoS boot, eksekusi perintah sebagai root, kebocoran mount, dll).

Ini proyek open-source independen tanpa SLA formal. Laporan biasanya
dikonfirmasi dalam beberapa hari, dan kredit pelapor akan dicantumkan di
advisory rilis bila diminta.

## Cakupan

**Termasuk cakupan** (bug yang ingin saya ketahui):

- Parsing `/etc/init.conf` (mode, `:requires=`, batas panjang) dan `/etc/fstab`
  (opsi/data yang diteruskan ke `mount()`): salah parse, buffer overflow,
  pembacaan di luar batas, opsi yang naik menjadi flag `mount()` tak terduga.
- Pemrosesan sinyal & event loop: race, sinyal hilang, deadlock, respawn tak
  terkendali, sistem yang tak bisa dimatikan.
- Manajemen proses: kebocoran PID, penumpukan zombie, `execl()` dengan argumen
  tak terduga, atau isolasi proses anak yang hilang.
- Jalur `/run/initctl` dan `/run/log.fifo`: I/O yang memblokir init, akses oleh
  non-root, kebocoran memori, atau denial of service lewat FIFO.
- Penulisan cgroup (`/sys/fs/cgroup/ninit/<nama>`): path traversal lewat nama
  layanan, korupsi cgroup target, atau kegagalan membersihkan hierarki leaf.
- Package manager `spm`: containment path arsip/symlink/hardlink, validasi
  checksum, pemulihan jurnal, retensi rollback, dan penegakan reverse-dependency.
- Installer offline (`sane-install.sh`): validasi target block device, keamanan
  mount/partisi, pembersihan saat sinyal pada langkah destruktif, dan integritas
  payload initramfs/bootloader.
- Akun: parsing `sane-accounts`, `sane-firstboot`, `sane-account-recovery`, dan
  `doas.conf`, pelestarian status lock password, validasi identitas duplikat,
  serta kebijakan grant hak.
- Jaringan (`sane-net`, DHCP, Wi-Fi, TLS keluar via curl): parsing konfigurasi,
  validasi sertifikat/hostname, dan penanganan kredensial.
- Reliability: parsing jurnal snapshot/rollback, pemulihan upgrade bertahap,
  retensi backup, dan perilaku fail-closed setelah restore gagal.

### Ditunda (frozen): paket SPM bertanda tangan

Tanda tangan kriptografis untuk arsip SPM sedang **frozen** (ditunda), bukan
ditolak, menunggu keputusan tentang penyimpanan kunci dan distribusi trust.
Saat ini arsip memuat checksum SHA-256 di dalam arsip yang sama: itu mendeteksi
kerusakan, **bukan** autentisitas. Jangan menyebut instalasi paket sebagai
"terautentikasi". Sebelum skema (mis. minisign/ed25519) dipilih dan
didokumentasikan, laporan terkait tanda tangan adalah diskusi desain, bukan
kerentanan pada kontrol yang sudah dirilis.

**Di luar cakupan:**

- Kernel, busybox, glibc/musl, atau bug sistem operasi induk.
- Pelarian dari sandbox/container/namespace, akses fisik, cold-boot attack.
- Konfigurasi yang memang ditulis root: siapa pun yang bisa menulis
  `/etc/init.conf` atau `/etc/fstab` sudah punya kendali penuh atas sistem.
- Masalah keamanan operasional, mis. `/bin/sh` di rootfs yang tidak dipercaya,
  sistem tidak di-`chmod`, kata sandi root lemah.
- Fitur pengerasan yang memang belum ada (seccomp, MAC/SELinux, user namespace
  separation, verifikasi tanda tangan layanan). Ini keterbatasan yang diketahui,
  bukan kerentanan — silakan usulkan sebagai fitur di issue biasa.
- DoS oleh layanan yang ditulis root, mis. layanan yang sengaja spam respawn.

## Model ancaman & catatan operasional

- `ninit` sendiri berjalan sebagai PID 1 dengan UID 0. Perintah layanan di
  `/etc/init.conf` berjalan sebagai **root secara default**; `:user=` (plus
  `:group=` opsional yang harus berpasangan) menurunkan hak layanan ke akun
  yang disebutnya, dan konfigurasi group-only ditolak fail-closed. Akun itu
  sendiri harus non-privileged agar bermakna: `:user=root` diterima dan tetap
  UID 0. Supplementary group dibuang lewat `setgroups()`. `/etc/init.conf`
  tetap merupakan input tepercaya yang ditulis root — privilege drop adalah
  hardening opsional, bukan sandbox.
- `/run` di-mount sebagai `tmpfs` dan FIFO dibuat dengan mode `0600` milik root;
  hanya root yang bisa mengirim perintah ke `/run/initctl`.
- Output layanan dibaca dari `/run/log.fifo` dengan mode non-blocking, sehingga
  layanan tidak bisa memblokir init lewat FD penuh (tetap ada batas buffer
  kernel — laporan bila hal ini bisa menggantungkan sistem).
- **Cgroup v2 adalah pembatasan resource, bukan sandbox isolasi proses.**
  Controller `memory`/`cpu`/`pids` membatasi kuota, tetapi:
  - Batas **tidak** mengisolasi PID, mount, network, atau filesystem namespace;
    semua layanan berbagi namespace yang sama dengan PID 1.
  - Bila controller tidak tersedia (kernel tanpa `CONFIG_CGROUPS`, container
    tanpa delegasi), ninit membaca *fail-open*: layanan berjalan **tanpa batas**
    dan hanya dicatat di log. Tidak ada mode fail-closed untuk resource.
  - Layanan yang menurunkan hak (`setuid`/`setgid`) tetap berada di leaf cgroup
    yang sama; cgroup v2 **tidak** menegakkan privilege boundary.
- FD kontrol PID 1 (`/run/initctl`, `/run/log.fifo`, `/var/log/ninit.log`)
  bertanda `O_CLOEXEC` dan ditutup eksplisit di cabang anak/di rescue shell
  sebelum `execl()`, sehingga layanan yang menurunkan hak tidak mewarisi handle
  ke control plane (SANE-06-01).
- `/dev/kmsg` ditulis oleh init; pada sistem nyata ini berarti log boot masuk ke
  kernel ring buffer dan bisa terekam di journal/dmesg.
- Sebelum deploy di hardware: validasi konfigurasi di VM atau container,
  pastikan akses konsol serial tersedia, dan verifikasi perilaku
  poweroff/reboot yang bersih.
