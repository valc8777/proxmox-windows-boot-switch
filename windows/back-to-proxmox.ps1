# The whole Windows side of the boot switch: make Proxmox the default system again, and restart into it.
# See README.md.
#
# In an administrator PowerShell, signed in as the person who will use the pad:
#   powershell -ExecutionPolicy Bypass -File back-to-proxmox.ps1              check only, changes nothing
#   powershell -ExecutionPolicy Bypass -File back-to-proxmox.ps1 -Install     set up the pad buttons and the start-up repair
#   powershell -ExecutionPolicy Bypass -File back-to-proxmox.ps1 -Uninstall   remove them
# Used by the three scheduled tasks: -Back (countdown, repair, Proxmox next, restart), -Repair (repair only, at every
# start) and -Listen (from sign-in on: the pad's menu, see below).
# Keep this file plain ASCII: Windows PowerShell 5.1 misreads anything else.
[CmdletBinding()]     # so that a mistyped switch is an error
param([switch]$Install, [switch]$Uninstall, [switch]$Back, [switch]$Repair, [switch]$Listen)
$ErrorActionPreference = 'Stop'

# Asked from Windows itself, not from $env: other programs of the same user can change those variables.
$Sys    = [Environment]::SystemDirectory
$Dir    = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'BootSwitch'     # only administrators can change files here
$Script = Join-Path $Dir 'back-to-proxmox.ps1'
$Log    = Join-Path $Dir 'log.txt'
$BackTask = 'BootSwitch Back to Proxmox'
$RepairTask = 'BootSwitch Repair default'
$ListenTask = 'BootSwitch Pad buttons'
# The pad's menu, left to right; the knob moves it. Same names as on the Proxmox side, except that WIN is PROX here.
# PROX only goes back. For the others Proxmox starts that one after the restart: boot-switch-start reads $Request.
$Menu = 'PROX', 'ATLAS', 'SALAD', 'PZ'
# Another list, one name per line, can be put in menu.txt next to this file, for example after adding a system.
$own = @(Get-Content (Join-Path $Dir 'menu.txt') -ErrorAction SilentlyContinue | ForEach-Object { $_.Trim() } |
    Where-Object { $_ -cmatch '^[A-Z0-9]{1,6}$' } | Select-Object -Unique)
if ($own.Count -ge 3 -and $own -ccontains 'PROX') { $Menu = $own }
$Request = Join-Path $Dir 'request.txt'      # "<seconds since 1970> <name>"; Proxmox ignores one older than 30 minutes

function Invoke-Bcd([string[]]$BcdArgs) {
    $out = & "$Sys\bcdedit.exe" @BcdArgs
    if ($LASTEXITCODE -ne 0) { throw "bcdedit $BcdArgs failed: $out" }
    return ($out -join "`n")
}

# The Proxmox start entry, looked up every time by its start file. The word
# before the {GUID} can be translated, so only the {GUID} and the path are read.
function Get-ProxmoxId {
    $found = @(foreach ($block in ((Invoke-Bcd '/enum', 'firmware') -split '\n\s*\n')) {
        if ($block -match '\\EFI\\proxmox\\' -and $block -match '\{[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}') { $Matches[0] }
    })
    if ($found.Count -eq 1) { return $found[0] }
    # Several, for example an old one left by a reinstall: take the one highest in the start order. Proxmox puts the
    # entry it really started from first at every start, so that is the working one.
    foreach ($m in [regex]::Matches((Invoke-Bcd '/enum', '{fwbootmgr}'), '\{[0-9a-fA-F-]{36}\}')) {
        if ($found -contains $m.Value) { return $m.Value }
    }
    throw "No usable Proxmox start entry (found $($found.Count))."
}

# Expects the word 'displayorder' as is. If Windows translates it, this stops with an error and changes nothing.
function Get-DefaultId {
    if ((Invoke-Bcd '/enum', '{fwbootmgr}') -match 'displayorder\s+(\{[^}]+\})') { return $Matches[1] }
    throw 'Cannot read the start order.'
}

# Writes only if something is wrong, and reads the result back.
function Set-ProxmoxDefault {
    $id = Get-ProxmoxId
    if ((Get-DefaultId) -eq $id) { return 'Proxmox is already the default.' }
    Invoke-Bcd '/set', '{fwbootmgr}', 'displayorder', $id, '/addfirst' | Out-Null
    if ((Get-DefaultId) -ne $id) { throw 'The motherboard did not accept Proxmox as the default.' }
    return 'Proxmox was not the default; repaired.'
}

# Proxmox for the next start only. On this board the default alone is not enough: on 2026-12-30 the PC went back to
# Windows twice with Proxmox set as the default, and to Proxmox once this was set too. A failure throws in Invoke-Bcd.
function Set-ProxmoxNext {
    $id = Get-ProxmoxId
    Invoke-Bcd '/set', '{fwbootmgr}', 'bootsequence', $id | Out-Null
    return "Proxmox ($id) is set for the next start."
}

# A log that cannot be written must never stop the way back.
function Write-Log([string]$Text) { try { Add-Content -Path $Log -Value "$(Get-Date -Format s) $Text" } catch { } }

if ($Repair) {
    try { Write-Log (Set-ProxmoxDefault) } catch { Write-Log "PROBLEM: $_"; exit 1 }
    exit 0
}

# A window that counts down from 15. Returns $false for Cancel, Escape, Enter or the closing cross.
function Show-Countdown([string]$Text) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Back to Proxmox'
    $form.ClientSize = New-Object System.Drawing.Size(420, 220)
    $form.FormBorderStyle = 'FixedDialog'
    $form.StartPosition = 'CenterScreen'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.Font = New-Object System.Drawing.Font('Segoe UI', 11)
    $label.TextAlign = 'MiddleCenter'
    $label.SetBounds(10, 12, 400, 50)
    $number = New-Object System.Windows.Forms.Label
    $number.Text = '15'
    $number.Font = New-Object System.Drawing.Font('Segoe UI', 44)
    $number.TextAlign = 'MiddleCenter'
    $number.SetBounds(10, 62, 400, 95)
    $now = New-Object System.Windows.Forms.Button
    $now.Text = 'Restart now'
    $now.DialogResult = 'OK'
    $now.SetBounds(80, 172, 120, 34)
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.DialogResult = 'Cancel'
    $cancel.SetBounds(220, 172, 120, 34)
    $form.Controls.AddRange(@($cancel, $now, $label, $number))      # Cancel first: it is the button that is selected
    $form.AcceptButton = $cancel
    $form.CancelButton = $cancel
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 200
    $timer.add_Tick({
        try {
            $left = 15 - [Math]::Floor($clock.Elapsed.TotalSeconds)
            if ($left -le 0) { $timer.Stop(); $form.DialogResult = 'OK' } else { $number.Text = "$left" }
        } catch { $form.DialogResult = 'Abort' }
    })
    $timer.Start()
    try { $answer = "$($form.ShowDialog())" } finally { $timer.Dispose(); $form.Dispose() }
    if ($answer -eq 'Abort') { throw 'the countdown stopped.' }
    return ($answer -eq 'OK')
}

# Countdown, then restart into Proxmox. Returns when the user cancelled or something failed.
function Invoke-Back([string]$Choice) {
    $shell = New-Object -ComObject WScript.Shell
    $then = if ($Choice -eq 'PROX') { '' } else { " to start $Choice" }
    $text = "Restarting into Proxmox$then. Save your work."
    try { $go = Show-Countdown $text } catch {
        Write-Log "PROBLEM: no countdown window: $_"       # the plain Windows message instead; 2 = Cancel
        $go = $shell.Popup("$text`nThis happens in 15 seconds.", 15, 'Back to Proxmox', 1 + 48 + 256 + 4096) -ne 2
    }
    if (-not $go) { return }
    try { Write-Log (Set-ProxmoxDefault) } catch { Write-Log "PROBLEM: $_" }     # the next lines decide
    try {
        if (Test-Path $Request) { Remove-Item $Request -Force }
        if ($Choice -ne 'PROX') { Set-Content -Path $Request -Encoding Ascii -Value "$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) $Choice" }
        Write-Log "$(Set-ProxmoxNext) Picked: $Choice."
    } catch {
        Write-Log "PROBLEM: $_"
        Remove-Item $Request -Force -ErrorAction SilentlyContinue
        $shell.Popup("Not restarting: $_`n`nRestart by hand, press F11 and pick Proxmox.", 120, 'Back to Proxmox', 16 + 4096) | Out-Null
        return
    }
    # No /f, and /t 0 does not imply it: a program with unsaved work can still object. Then the next restart goes to Proxmox.
    & "$Sys\shutdown.exe" /r /t 0
    if ($LASTEXITCODE -ne 0) {
        Write-Log "PROBLEM: the restart command failed ($LASTEXITCODE)."
        $shell.Popup('Windows did not restart. Proxmox is set for the next start: restart from the Start menu.', 120, 'Back to Proxmox', 16 + 4096) | Out-Null
    }
}

if ($Back) { Invoke-Back 'PROX'; exit 0 }

if ($Listen) {
    # The pad's buttons are the keys F13, F14, F15 and its knob is F16 and F17. RegisterHotKey is the normal Windows way
    # to be told about a key: it sees these five only. Windows reports them to the thread that asked, so Start and Next
    # must both be called from this script directly. 0x4000 = holding a button down does not count as pressing it again.
    # The labels go to the pad the same way as from Proxmox (proxmox/gpu-pad/gpu_pad/screen.py explains the format):
    # only text, only layers 8 to 10 of the two screens, never saved.
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class BootSwitchScreen {
    [StructLayout(LayoutKind.Sequential)] struct IFACE { public int size; public Guid cls; public int flags; public IntPtr reserved; }
    [DllImport("hid.dll")] static extern void HidD_GetHidGuid(out Guid guid);
    [DllImport("hid.dll")] [return: MarshalAs(UnmanagedType.U1)] static extern bool HidD_GetPreparsedData(SafeFileHandle h, out IntPtr data);
    [DllImport("hid.dll")] [return: MarshalAs(UnmanagedType.U1)] static extern bool HidD_FreePreparsedData(IntPtr data);
    [DllImport("hid.dll")] [return: MarshalAs(UnmanagedType.U1)] static extern bool HidD_FlushQueue(SafeFileHandle h);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr data, [Out] byte[] caps);
    [DllImport("setupapi.dll", CharSet = CharSet.Unicode)] static extern IntPtr SetupDiGetClassDevsW(ref Guid cls, IntPtr filter, IntPtr parent, int flags);
    [DllImport("setupapi.dll")] static extern bool SetupDiEnumDeviceInterfaces(IntPtr set, IntPtr dev, ref Guid cls, int index, ref IFACE iface);
    [DllImport("setupapi.dll", CharSet = CharSet.Unicode)] static extern bool SetupDiGetDeviceInterfaceDetailW(IntPtr set, ref IFACE iface, IntPtr detail, int size, out int need, IntPtr dev);
    [DllImport("setupapi.dll")] static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern SafeFileHandle CreateFileW(string name, uint access, int share, IntPtr sec, int create, int flags, IntPtr template);

    public static List<string> Paths() {      // the pad only: the path of a USB device names its maker and model
        List<string> found = new List<string>();
        Guid hid; HidD_GetHidGuid(out hid);
        IntPtr set = SetupDiGetClassDevsW(ref hid, IntPtr.Zero, IntPtr.Zero, 0x12);     // present devices only
        if (set == new IntPtr(-1)) return found;
        IFACE f = new IFACE(); f.size = Marshal.SizeOf(typeof(IFACE));
        for (int i = 0; SetupDiEnumDeviceInterfaces(set, IntPtr.Zero, ref hid, i, ref f); i++) {
            int need; SetupDiGetDeviceInterfaceDetailW(set, ref f, IntPtr.Zero, 0, out need, IntPtr.Zero);
            if (need < 8) continue;
            IntPtr p = Marshal.AllocHGlobal(need);
            try {
                Marshal.WriteInt32(p, IntPtr.Size == 8 ? 8 : 6);
                int again;
                if (!SetupDiGetDeviceInterfaceDetailW(set, ref f, p, need, out again, IntPtr.Zero)) continue;
                string path = Marshal.PtrToStringUni(new IntPtr(p.ToInt64() + 4));
                if (path.IndexOf("vid_8089&pid_0009", StringComparison.OrdinalIgnoreCase) >= 0) found.Add(path);
            } finally { Marshal.FreeHGlobal(p); }
        }
        SetupDiDestroyDeviceInfoList(set);
        return found;
    }

    static byte[] Exchange(SafeFileHandle h, FileStream io, int inLen, int outLen, byte[] body) {
        byte[] packet = new byte[Math.Max(outLen, body.Length + 1)];
        int sum = 0;
        for (int i = 0; i < body.Length; i++) { packet[i] = body[i]; sum += body[i]; }
        packet[body.Length] = (byte)(sum & 0xFF);
        HidD_FlushQueue(h);
        IAsyncResult w = io.BeginWrite(packet, 0, packet.Length, null, null);
        if (!w.AsyncWaitHandle.WaitOne(1000)) throw new IOException("the pad does not take data");
        io.EndWrite(w);
        for (int tries = 0; tries < 50; tries++) {          // the pad also sends reports of its own; only number 2 is a reply
            byte[] reply = new byte[inLen];
            IAsyncResult r = io.BeginRead(reply, 0, inLen, null, null);
            if (!r.AsyncWaitHandle.WaitOne(1000)) throw new IOException("no reply from the pad");
            if (io.EndRead(r) >= 61 && reply[0] == 2) {
                if (reply[1] != 0) throw new IOException("the pad refused");
                return reply;
            }
        }
        throw new IOException("no usable reply from the pad");
    }

    static byte[] Layer(SafeFileHandle h, FileStream io, int inLen, int outLen, byte screen, byte layer) {     // type + 55 data bytes
        byte[] reply = Exchange(h, io, inLen, outLen, new byte[] { 2, screen, 2, 0, layer });
        if (reply[4] != layer) throw new IOException("unexpected reply");
        byte[] result = new byte[56];
        Array.Copy(reply, 5, result, 0, 56);
        return result;
    }

    static void Draw(SafeFileHandle h, int inLen, int outLen, string[] labels) {
        int[] xs = { 4, 56, 108 };
        using (FileStream io = new FileStream(h, FileAccess.ReadWrite, 1, true)) {
            byte[] title = Layer(h, io, inLen, outLen, 0x32, 1);
            if (title[0] != 4) throw new IOException("the title is not text");
            foreach (byte screen in new byte[] { 0x32, 0x33 }) {
                for (int slot = 0; slot < 3; slot++) {
                    byte layer = (byte)(8 + slot);
                    byte[] data = (byte[])title.Clone();             // data[0] is the type, so every offset is one higher
                    data[8] = (byte)xs[slot]; data[9] = 0; data[10] = 40; data[11] = 0;
                    Array.Clear(data, 20, 36);
                    byte[] text = Encoding.ASCII.GetBytes(labels[slot]);
                    Array.Copy(text, 0, data, 20, Math.Min(text.Length, 6));
                    byte[] body = new byte[61];
                    body[0] = 2; body[1] = screen; body[2] = 58; body[3] = 1; body[4] = layer;
                    Array.Copy(data, 0, body, 5, 56);
                    Exchange(h, io, inLen, outLen, body);
                    byte[] back = Layer(h, io, inLen, outLen, screen, layer);
                    for (int i = 0; i < 56; i++) if (back[i] != data[i]) throw new IOException("the pad did not keep the label");
                }
            }
        }
    }

    // Returns "" or what went wrong.
    public static string Show(string[] labels) {
        string why = "pad not found";
        foreach (string path in Paths()) {
            using (SafeFileHandle h = CreateFileW(path, 0xC0000000, 3, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero)) {
                if (h.IsInvalid) continue;                           // Windows keeps keyboards and mice to itself
                IntPtr data;
                if (!HidD_GetPreparsedData(h, out data)) continue;
                byte[] caps = new byte[128];
                HidP_GetCaps(data, caps); HidD_FreePreparsedData(data);
                int inLen = BitConverter.ToUInt16(caps, 4), outLen = BitConverter.ToUInt16(caps, 6);
                if (BitConverter.ToUInt16(caps, 2) != 0xFF00 || inLen < 62 || outLen < 62) continue;
                try { Draw(h, inLen, outLen, labels); return ""; }
                catch (Exception e) { why = e.Message; }
            }
        }
        return why;
    }
}

public static class BootSwitchPad {
    [StructLayout(LayoutKind.Sequential)]
    struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public int x; public int y; }
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint modifiers, uint key);
    [DllImport("user32.dll")] static extern int GetMessage(out MSG msg, IntPtr hWnd, uint min, uint max);
    static string[] items; static volatile int offset; static int last = -1; static uint lastTime;
    static readonly AutoResetEvent moved = new AutoResetEvent(false);

    static int Item(int slot) { int n = items.Length; return (((slot - offset) % n) + n) % n; }

    // Returns "" or what went wrong. The keys work without the screen: the countdown names the choice.
    public static string Show() {
        string why = "";
        lock (moved) {
            for (int tries = 0; tries < 3; tries++) {
                why = BootSwitchScreen.Show(new string[] { items[Item(0)], items[Item(1)], items[Item(2)] });
                if (why == "") return "";
                Thread.Sleep(1000);
            }
        }
        return why;
    }

    // Draws the labels again after a turn of the knob, and when the pad has lost them: plugged in again, or the PC slept.
    // On a thread of its own, so that a pad that does not answer cannot hold up the buttons.
    static void Paint() {
        bool there = false; DateTime seen = DateTime.UtcNow;
        while (true) {
            try {
                bool turned = moved.WaitOne(2000);
                bool now = BootSwitchScreen.Paths().Count > 0;
                bool slept = (DateTime.UtcNow - seen).TotalSeconds > 30;
                if (turned) Thread.Sleep(200);
                if (now && (turned || slept || !there)) Show();
                there = now; seen = DateTime.UtcNow;
            } catch (Exception) { Thread.Sleep(5000); }
        }
    }

    // Returns the keys that another program already uses.
    public static string Start(string[] menu) {
        items = menu;
        Thread painter = new Thread(Paint); painter.IsBackground = true; painter.Start();
        string taken = "";
        for (int i = 1; i <= 5; i++) if (!RegisterHotKey(IntPtr.Zero, i, 0x4000, (uint)(0x7B + i))) taken += " F" + (12 + i);
        return taken;
    }

    // Waits until something is picked: the same choice twice within 3 seconds.
    public static string Next() {
        MSG m; last = -1;
        while (GetMessage(out m, IntPtr.Zero, 0, 0) != -1) {      // 0 = "quit", which a closed window can leave behind
            if (m.message != 0x0312) continue;
            int id = m.wParam.ToInt32();
            if (id >= 4) { offset = (offset + (id == 5 ? 1 : items.Length - 1)) % items.Length; last = -1; moved.Set(); continue; }
            int item = Item(id - 1);
            if (item == last && unchecked(m.time - lastTime) <= 3000) return items[item];
            last = item; lastTime = m.time;
        }
        return null;
    }
}
'@
        $taken = [BootSwitchPad]::Start([string[]]$Menu)
        if ($taken) { Write-Log "PROBLEM: another program already uses these pad keys:$taken" }
        if ($taken -eq ' F13 F14 F15 F16 F17') { throw 'no pad key is free.' }
        $screen = [BootSwitchPad]::Show()
        if ($screen) { Write-Log "PROBLEM: no labels on the pad: $screen" }
        Write-Log 'Pad buttons ready.'
        while ($choice = [BootSwitchPad]::Next()) { Invoke-Back $choice }
        throw 'the wait for pad buttons ended.'
    } catch { Write-Log "PROBLEM: $_"; exit 1 }
}

$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this in PowerShell opened with "Run as administrator".'
}

# Only here, not at the top: the start-up repair runs as SYSTEM, which may have no desktop folder.
# In the Start menu, as the way back without the pad.
$Icon = Join-Path ([Environment]::GetFolderPath('Programs')) 'Back to Proxmox.lnk'

if ($Uninstall) {
    Stop-ScheduledTask -TaskName $ListenTask -ErrorAction SilentlyContinue
    foreach ($t in $BackTask, $RepairTask, $ListenTask) { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue }
    foreach ($f in $Icon, $Request, (Join-Path $Dir 'menu.txt'), $Script, $Log) { if (Test-Path $f) { Remove-Item $f } }
    if ((Test-Path $Dir) -and -not (Get-ChildItem $Dir -Force)) { Remove-Item $Dir }
    Write-Host 'Removed. Fast Startup stays off and the hardware clock stays on UTC, because both systems share them.'
    exit 0
}

$id = Get-ProxmoxId
Write-Host "Proxmox start entry: $id"
Write-Host "Default now:         $(Get-DefaultId)"
if (Test-Path $Log) { Write-Host 'Last log lines:'; Get-Content $Log -Tail 5 | Write-Host }
if (-not $Install) { Write-Host 'Check only: nothing was changed.'; exit 0 }

Write-Host (Set-ProxmoxDefault)
New-Item -ItemType Directory -Force $Dir | Out-Null
if ($PSCommandPath -ne $Script) { Copy-Item $PSCommandPath $Script -Force }

$run = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $Script
$ps = "$Sys\WindowsPowerShell\v1.0\powershell.exe"
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
# At every start, before anyone signs in: a Windows update may have put Windows first.
Register-ScheduledTask -Force -TaskName $RepairTask -Settings $settings -Trigger (New-ScheduledTaskTrigger -AtStartup) `
    -Action (New-ScheduledTaskAction -Execute $ps -Argument "$run -Repair") `
    -Principal (New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest) | Out-Null
# The pad and the Start menu entry start this task as the signed-in user with administrator rights, so there is no extra prompt.
Register-ScheduledTask -Force -TaskName $BackTask -Settings $settings `
    -Action (New-ScheduledTaskAction -Execute $ps -Argument "$run -Back") `
    -Principal (New-ScheduledTaskPrincipal -UserId $me.Name -LogonType Interactive -RunLevel Highest) | Out-Null

# Listens for the pad from sign-in on. No time limit: the default would stop it after three days.
$always = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Stop-ScheduledTask -TaskName $ListenTask -ErrorAction SilentlyContinue      # an older copy that is still running
Register-ScheduledTask -Force -TaskName $ListenTask -Settings $always -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $me.Name) `
    -Action (New-ScheduledTaskAction -Execute $ps -Argument "$run -Listen") `
    -Principal (New-ScheduledTaskPrincipal -UserId $me.Name -LogonType Interactive -RunLevel Highest) | Out-Null

$link = (New-Object -ComObject WScript.Shell).CreateShortcut($Icon)
$link.TargetPath = "$Sys\schtasks.exe"
$link.Arguments = '/run /tn "{0}"' -f $BackTask
$link.WindowStyle = 7
$link.Save()

# Fast Startup keeps Windows half asleep; hibernation off turns both off. Hardware clock on UTC, like Proxmox.
& "$Sys\powercfg.exe" /hibernate off
if ($LASTEXITCODE -ne 0) { throw 'Could not turn Fast Startup off.' }
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\TimeZoneInformation' -Name RealTimeIsUniversal -Type DWord -Value 1
$before = @(Get-Content $Log -ErrorAction SilentlyContinue).Count
Start-ScheduledTask -TaskName $ListenTask
$new = @()
for ($i = 0; $i -lt 20 -and -not ($new -match 'Pad buttons ready'); $i++) {
    Start-Sleep -Seconds 1
    $new = @(Get-Content $Log -ErrorAction SilentlyContinue | Select-Object -Skip $before)
}
$new | Write-Host
if (-not ($new -match 'Pad buttons ready')) { throw "The pad buttons did not start. The Start menu entry 'Back to Proxmox' works. Log: $Log" }
Write-Host "Installed. The pad now shows its menu in Windows: turn the knob to move it, press a button twice to choose. Log: $Log"
