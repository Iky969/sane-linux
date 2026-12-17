# Mencoba SANE Linux

Panduan singkat untuk mencoba image S.A.N.E di QEMU dan memasang paket dari
repository S3.

## 1. Bangun image

```sh
cd sane-linux
make rootfs            # butuh root (sekali saat rootfs berubah)
make image             # butuh root, QEMU, losetup -> distro/sane.img
```

`distro/sane.img` adalah raw GPT disk image (bukan ISO): partisi boot FAT32,
root ext4, bootloader Limine BIOS/UEFI.

## 2. Boot di QEMU

```sh
qemu-system-x86_64 -M q35 -m 1024 -smp 2 -nographic \
  -drive file=distro/sane.img,format=raw,if=virtio \
  -netdev user,id=n0 -device e1000,netdev=n0
```

Console muncul di terminal (`S.A.N.E login:`). Keluar QEMU: `Ctrl-A X`.

## 3. Boot pertama: set password

Akun dikirim terkunci. `sane-firstboot` meminta password root dan user `sane`
(minimal 12 karakter) sebelum getty muncul. Setelah selesai, login:

```
S.A.N.E login: root
Password: <password yang tadi dibuat>
```

User harian: `sane` (di grup wheel, bisa `doas`).

## 4. Jaringan

Service `network` otomatis meminta DHCP di `eth0` (dengan QEMU user-mode
networking, alamat 10.0.2.15). Cek: `ip -4 addr show eth0`.

## 5. Pasang paket contoh dari S3

`spm` sudah terpasang di sistem live. Repository publik:
`https://spm-repo-sane.s3.ap-southeast-2.amazonaws.com`.

```sh
spm init
curl -fsS -O https://spm-repo-sane.s3.ap-southeast-2.amazonaws.com/packages/musl-1.2.5-1-x86_64.spm.tar.xz
spm install ./musl-1.2.5-1-x86_64.spm.tar.xz      # base libc
curl -fsS -O https://spm-repo-sane.s3.ap-southeast-2.amazonaws.com/packages/nano-9.3-1-x86_64.spm.tar.xz
spm install ./nano-9.3-1-x86_64.spm.tar.xz
nano --version
spm info nano
spm remove nano
```

`spm` memverifikasi checksum paket dari `.META` di dalam arsip; verifikasi
tanda tangan index repo (minisign) belum tersedia di image - lihat
`SECURITY.md` (checksum internal tidak mengautentikasi paket; tanda tangan
masih ditunda).

## 6. Shutdown / reboot

```sh
poweroff    # ninit menghentikan service lalu mematikan mesin
reboot
```
