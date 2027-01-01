# Sane-base QEMU generation gate report

- Date (UTC): 2027-01-01T21:53:15Z
- Host: Linux 6.12.74+deb13+1-cloud-amd64 x86_64
- Accelerator: `-enable-kvm -cpu host`
- Source image: `/home/admin/gate/sane.img`
- QEMU command shape: `qemu-system-x86_64 -m 512 -smp 2 -no-reboot -display none -drive file=<img>,format=raw,if=virtio -serial file:<log> -enable-kvm -cpu host`
- Result: 14 passed, 0 failed

Console logs:
- [`boot1`](./2027-01-01-sane-base-qemu-gate-boot1.log)
- [`boot2`](./2027-01-01-sane-base-qemu-gate-boot2.log)
- [`boot3`](./2027-01-01-sane-base-qemu-gate-boot3.log)
- [`boot4`](./2027-01-01-sane-base-qemu-gate-boot4.log)
