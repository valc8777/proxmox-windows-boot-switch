# What can go wrong

| What | What happens |
|---|---|
| A new drive moves the graphics card | Corrected at the next Proxmox start, with a message |
| Rolling back a VM snapshot brings the old address back | The start is refused; `hardware-check --rollback <VM>` corrects it. **Starting the VM by hand in the Proxmox page is not protected** |
| A cloned drive is left in | Two partitions share an ID. `boot-to` refuses |
| An old Proxmox drive is plugged in | Two volume groups named `pve`. There is a message, if Proxmox still starts. Wipe it first |
| A drive dies or comes loose | "Drive missing" at the next start; `boot-to` refuses a system whose drive is gone |
| The start partition is damaged | Five copies in `/var/backups/boot-switch` |
| BIOS update or empty battery | Start entries can be lost. Start Proxmox from the board's start menu and check them. If the board used RAID mode, set it again **before** starting Windows |
| A Windows update changes the start order | Repaired at the next Windows start |
| Windows turns Fast Startup back on | The Windows drive is then not safe to read. Noticed, with a message |
| A new graphics card model | "Graphics card was not found". Change the ID, see the README |
| A guest will not stop | The switch cancels and starts the others again |
| Power cut while in Windows | The PC may come back in Windows, and the servers stay off |

Messages go through ntfy. If your ntfy server is one of the guests, they wait until it is up.
