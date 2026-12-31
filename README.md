# Proxmox / Windows boot switch

One PC with two systems on two drives: **Proxmox** runs the servers, **Windows** runs the games, and a small macro pad on the desk switches between them.

**Status: Partly working** (2026-12-30). Switching both ways is in real use, after five round trips from the pad. Moving to a new drive, adding a third system and some of the VM buttons have only been tested with fake hardware; [the list is below](#what-isnt-done-yet).

![From Proxmox: press WIN twice, guests stop, Windows is set for the next start only. From Windows: press PROX twice, a countdown runs, Proxmox starts and the guests return.](docs/images/flow.svg)

## What it does

- Switches system with two presses on the pad. No BIOS menu, and no GPU passthrough for games that run in Windows.
- Stops every server cleanly first, and starts the same ones again afterwards.
- Checks the hardware at every Proxmox start, so a new drive doesn't break anything unnoticed.

This is the code of one homelab, published as it is. VM numbers, button names and the graphics card's ID are that homelab's.

## How it works

**Proxmox to Windows** (`boot-to-windows`)
1. Checks Windows' drive, its start file, running backups and other switches in progress.
2. Backs up the main VM if its last backup is too old.
3. Stops every guest. If one will not stop, it cancels and starts the others again.
4. Remembers what was running, sets Windows for the **next start only**, and restarts.

**Windows to Proxmox** (`back-to-proxmox.ps1`)
1. The pad shows a menu: `PROX`, or something Proxmox should start afterwards.
2. A 15 second countdown with a Cancel button.
3. Sets Proxmox for the next start and restarts. Proxmox starts what was running before.

**At every Proxmox start,** before any guest, `hardware-check` looks for new, missing or cloned drives, finds the graphics card by maker and model, corrects its address in the VMs if it moved, and keeps copies of the start files.

## Main facts

| | |
|---|---|
| Time per switch | about 2 to 3 minutes |
| PC | MSI X870E board, Ryzen 9 9950X3D, RTX 5080, one NVMe drive per system |
| Systems | Proxmox VE 9.1, Windows 11 |
| Pad | SayoDevice O3C: three keys with a screen, and a knob |
| Written in | Bash, Python and PowerShell, without extra packages except `python3-evdev` for the pad |

## Problems solved

- **The start order didn't hold.** On this board, Windows could not make Proxmox the default for good. UEFI's one-time start entry (`BootNext`) has worked every time, and a failed switch falls back to the default.
- **`grub-reboot` would have trapped the PC.** GRUB cannot clear its choice when `/boot` is on LVM, so it would start the same system forever. It isn't used.
- **A new drive moved the graphics card** from `01:00` to `78:00`. The old address then belonged to USB controllers, and a VM would have taken those. Now nothing is looked up by position.
- **One dead drive would have stopped both systems,** because Windows had its start files on the Proxmox drive. `own-start-files.ps1` gave it its own.
- **A backup held blank files.** `tar --sparse` stored 404 compressed Windows files as zeros, without an error. Comparing it with the original showed it.

More in [what can go wrong](docs/what-can-go-wrong.md).

## What isn't done yet

| Part | State |
|---|---|
| Switching both ways, countdown, Cancel, starting the ATLAS VM from the Windows menu | Used on the real PC |
| Hardware check at each start, copies of the start files | Runs on the real PC, but nothing has changed there since |
| Windows' own start partition | Made and started from on the real PC |
| Correcting a moved card by itself, new, missing or cloned drives | Fake hardware only |
| A third system (`boot-to NAME`) | Fake hardware only |
| Cancelling when a guest will not stop | Fake VMs only |
| The Salad and Zomboid buttons since the card moved | Not started yet |
| The Windows scripts | Used by hand; no automated tests |

Two things stay as they are: the servers are off while Windows runs, and a normal Restart in Windows comes back to Windows.

## Setup

Needs Proxmox VE and Windows 11 on separate drives, both started by UEFI, with hibernation and Fast Startup off in Windows (`powercfg /h off`). Know your board's start menu key before the first switch.

1. Copy the programs to `/usr/local/sbin/` and the `.service` files to `/etc/systemd/system/`. Enable `boot-switch-start.service` and `hardware-check.service`.
2. Copy `boot-switch.env.example` to `/etc/boot-switch.env` and fill in the two partition IDs (`lsblk -o NAME,FSTYPE,PARTUUID`).
3. Set your card's ID and VM numbers in `gpu-handoff-lib`, `hardware-check` and `disable-gpu-aspm.service`.
4. Try `boot-to-windows --dry-run`. It changes nothing.
5. In Windows, in an administrator PowerShell: `powershell -ExecutionPolicy Bypass -File back-to-proxmox.ps1` only checks. Add `-Install` to set it up.

For a new drive or system, see [adding a drive](docs/adding-a-drive.md).

## Tests

```
bash proxmox/test-boot-switch.sh
bash proxmox/test-gpu-handoff.sh
```

332 checks with fake VMs, drives, cards and start entries. They run on a Mac or Linux and touch nothing real.

## Safety

- **`windows/own-start-files.ps1` changes partitions.** Back up first and don't switch the PC off while it runs. It stops until you enter your own drive's ID.
- These scripts stop servers and restart the PC. Read them and use the dry run before the real thing.
- If the board runs its NVMe slots in RAID mode, never press "Initialize" there. It erases drives.
- A VM started by hand in the Proxmox page skips the check for wrong hardware.

## Files here

| Path | What |
|---|---|
| `proxmox/boot-to`, `boot-to-windows`, `boot-switch-lib` | Switch to another system |
| `proxmox/boot-switch-start` | What happens when Proxmox is back |
| `proxmox/hardware-check` | The check at every start |
| `proxmox/gpu-to-*`, `gpu-handoff-lib`, `gpu-salad-schedule` | Hand the graphics card from one VM to another |
| `proxmox/gpu-pad/` | The pad on Proxmox |
| `windows/back-to-proxmox.ps1` | The pad in Windows, the countdown and the way back |
| `windows/own-start-files.ps1` | Gives Windows its own start partition |
| `docs/` | Longer notes and the diagram |

## License

[MIT](LICENSE)
