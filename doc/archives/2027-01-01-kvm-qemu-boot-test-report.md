# S.A.N.E Linux Boot Verification Report

- **Timestamp**: 2027-01-01 17:05:18 UTC
- **Test Mode**: `all`
- **Overall Result**: **PASS** (Exit code: 0)
- **Disk Image**: `sane-fresh-kvm.img` (512M, 536870912 bytes)
- **QEMU Acceleration**: `-enable-kvm -cpu host`
- **UEFI Firmware**: `/usr/share/ovmf/OVMF.fd`

## Test Summary

| Test Mode | Status | Details |
| :--- | :--- | :--- |
| **BIOS Boot** | `PASS` | All boot pipeline markers verified |
| **UEFI Boot** | `PASS` | All boot pipeline markers verified |

## Milestone Check Timings

### BIOS Boot Verification
- **Status**: `PASS`
- **switch_root to /dev/vda2**: 1683 ms
- **ninit PID 1 startup banner**: 1686 ms
- **ninit main loop ready**: 1688 ms
- **Service execution (firstboot / console)**: 1798 ms
- **Kernel panic check**: Zero panics (OK)

### UEFI Boot Verification
- **Status**: `PASS`
- **switch_root to /dev/vda2**: 2243 ms
- **ninit PID 1 startup banner**: 2245 ms
- **ninit main loop ready**: 2248 ms
- **Service execution (firstboot / console)**: 2462 ms
- **Kernel panic check**: Zero panics (OK)

## Console Logs
- BIOS Console Log: [`2027-01-01-kvm-qemu-console-bios.log`](./2027-01-01-kvm-qemu-console-bios.log)
- UEFI Console Log: [`2027-01-01-kvm-qemu-console-uefi.log`](./2027-01-01-kvm-qemu-console-uefi.log)
