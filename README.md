# Proxmox / Windows boot switch

One PC, two systems on two drives: **Proxmox** for the servers and **Windows, directly on the hardware,** for games. A macro pad on the desk switches between them. No BIOS menu, and no GPU passthrough for the games that run in Windows.

![Proxmox: press WIN, guests stop, one-time start entry, Windows. Windows: press PROX, 15 second countdown, one-time start entry, Proxmox, guests return.](docs/flow.svg)

This is the working code of one homelab, published as it is. VM numbers, button names and the graphics card's ID are that homelab's. Read it before you use any of it.

## How it works

**Proxmox to Windows** (`boot-to-windows`)
1. Checks everything first: Windows' drive, its start file, running backups, other switches in progress.
2. Backs up the main VM if its last backup is too old.
3. Stops every guest cleanly. If one will not stop, it cancels and starts the others again. It never forces a guest off.
4. Remembers what was running, sets Windows for the **next start only**, and restarts.

**Windows to Proxmox** (`back-to-proxmox.ps1`)
1. The pad shows a menu in Windows too: `PROX`, or something Proxmox should start afterwards.
2. A 15 second countdown with a Cancel button.
3. Sets Proxmox for the next start and restarts. Proxmox starts what was running before.

**At every Proxmox start,** before any guest, `hardware-check` looks for new, missing or cloned drives, finds the graphics card by maker and model, corrects its address in the VMs if it moved, and keeps copies of the start files.

## Ideas worth taking

- **Use UEFI's one-time start entry (`BootNext`), not the start order.** If anything goes wrong, the next restart goes back to the default. On the board used here it was also the only thing that worked reliably from Windows.
- **Don't use `grub-reboot` with `/boot` on LVM.** GRUB cannot clear its choice there, so the PC would start the same system forever.
- **Look nothing up by position.** Adding one NVMe drive moved the graphics card from `01:00` to `78:00`. The old address then belonged to USB controllers, and a VM that passes through "the card" would have taken those instead.
- **Give each system its own start partition on its own drive.** Windows Setup had put its start files on the Proxmox drive, so one dead drive would have stopped both. `own-start-files.ps1` fixes that.
- **Compare a backup with the original.** `tar --sparse` on a Windows drive stored 404 compressed files as zeros, without an error.

## What is here

| Path | What |
|---|---|
| `proxmox/boot-to`, `boot-to-windows`, `boot-switch-lib` | Switch to another system |
| `proxmox/boot-switch-start` and its service | What happens when Proxmox is back |
| `proxmox/hardware-check` and its service | The check at every start |
| `proxmox/gpu-to-*`, `gpu-handoff-lib`, `gpu-salad-schedule` | Hand the graphics card from one VM to another |
| `proxmox/gpu-pad/` | The macro pad on Proxmox |
| `windows/back-to-proxmox.ps1` | The macro pad in Windows, the countdown and the way back |
| `windows/own-start-files.ps1` | Gives Windows its own start partition. **Changes partitions: back up first** |
| `docs/` | [Adding a drive or a system](docs/adding-a-drive.md), [what can go wrong](docs/what-can-go-wrong.md) |

## Setting it up

Needs Proxmox VE and Windows 11 on separate drives, both started by UEFI, and Fast Startup and hibernation off in Windows (`powercfg /h off`).

1. Copy the programs to `/usr/local/sbin/` and the `.service` files to `/etc/systemd/system/`. Enable `boot-switch-start.service` and `hardware-check.service`.
2. Copy `boot-switch.env.example` to `/etc/boot-switch.env` and fill in the two partition IDs (`lsblk -o NAME,FSTYPE,PARTUUID`).
3. Set your graphics card's ID and VM numbers in `gpu-handoff-lib`, `hardware-check` and `disable-gpu-aspm.service`.
4. Try `boot-to-windows --dry-run`. It changes nothing.
5. In Windows, in an administrator PowerShell: `powershell -ExecutionPolicy Bypass -File back-to-proxmox.ps1`. It only checks. Add `-Install` to set it up.

Know your board's start menu key (F11 on MSI) before the first real switch.

## Tests

```
bash proxmox/test-boot-switch.sh
bash proxmox/test-gpu-handoff.sh
```

They use fake VMs, drives, cards and start entries, so they run on a Mac or any Linux PC and touch nothing real.

## Limits

- The servers are off while Windows runs. That is the deal.
- A normal Restart in Windows comes back to Windows. Use the pad to leave.
- Tested on one PC: MSI X870E board, RTX 5080, Proxmox VE 9.1, Windows 11. The drive check has been tested with simulated drives, not with a real new one.
- The Windows scripts have no automated tests.

## License

[MIT](LICENSE)
