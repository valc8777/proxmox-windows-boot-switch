# Adding a drive or a system

1. Check that last night's backups exist. Shut down and switch the power supply off.
2. Fit the drive. Read the slot table in the board's manual first: some M.2 slots take lanes from the graphics card.
3. Change nothing in the BIOS. If the board runs its NVMe slots in RAID mode, **never press "Initialize" or create an array**: that erases drives.
4. Start **Proxmox first**. Only Proxmox corrects moved addresses. `hardware-check` names the new drive and says if the card moved.
5. Use it:

| For | How |
|---|---|
| Games or files in Windows | Disk Management, format **that drive only**. Check size and model twice: Windows also offers to format the Proxmox drive |
| More room for Proxmox | Add it as a **new** storage. Don't extend the existing volume group: one dead drive would take everything with it. Then set it offline in Windows |
| Another system | Install it with the other drives unplugged, so it gets its own start partition. `hardware-check` then prints the line for `/etc/boot-switch.env` |

After adding a system:

- try `boot-to NAME --dry-run`
- add a button in `/etc/gpu-pad/config.json`, and `boot-to` to `allowed_programs`
- add the name to `menu.txt` next to `back-to-proxmox.ps1` if Windows should offer it

Every other system only needs a way back to Proxmox: `efibootmgr -n <Proxmox entry>` and a restart.
