# Gives Windows its own start files on its own drive. Until now they were only on the Proxmox drive, so a dead Proxmox
# drive would have stopped Windows as well. Run once in an administrator PowerShell:
#   powershell -ExecutionPolicy Bypass -File C:\own-start-files.ps1
# It makes C: 300 MB smaller, makes a start partition in that room and writes the start files there. It does not touch
# the old start files, the start order or any other drive, and does not restart. Running it again finishes a run that
# was cut off. Undo: delete that partition and extend C: in Disk Management.
# Set $WindowsPart first: (Get-Partition -DriveLetter C).Guid. Keep this file plain ASCII.

$ErrorActionPreference = 'Stop'
$WindowsPart = '{00000000-0000-0000-0000-000000000000}'
$EfiType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$DataType = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
$Room = 300MB
$Sys = "$env:windir\System32"
$path = $null
$made = $null
$shrunk = $false

function StartOrder { & "$Sys\bcdedit.exe" /enum '{fwbootmgr}' | Out-String }

function Say($Text) {
    Write-Host $Text
    Add-Content -Path 'C:\own-start-files.log' -Value "$(Get-Date -Format s) $Text" -Encoding ASCII
}

try {
    $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Host 'Nothing was changed. Open PowerShell with "Run as administrator" and try again.' -ForegroundColor Yellow
        exit 1
    }
    $c = Get-Partition -DriveLetter C
    if ($c.Guid -ne $WindowsPart) { throw 'C: is not the partition this was written for.' }
    $n = $c.DiskNumber
    if ((Get-Disk -Number $n).PartitionStyle -ne 'GPT') { throw 'The Windows drive is not GPT.' }

    $crypt = Get-CimInstance -Namespace root/cimv2/Security/MicrosoftVolumeEncryption -ClassName Win32_EncryptableVolume -Filter "DriveLetter='C:'" -ErrorAction SilentlyContinue
    if ($crypt -and $crypt.ProtectionStatus -ne 0) { throw 'C: is locked with BitLocker. That has to be dealt with first.' }
    $before = StartOrder

    # C: used to reach the end of the drive, so anything behind it was made by this script.
    $behind = @(Get-Partition -DiskNumber $n | Where-Object { $_.Offset -gt $c.Offset })
    if ($behind.Count -gt 1) { throw 'There is more than one partition behind C:.' }
    if ($behind.Count -eq 1) {
        $p = $behind[0]
        $v = Get-Volume -Partition $p -ErrorAction SilentlyContinue
        $empty = "$($v.FileSystem)" -in '', 'RAW', 'Unknown'
        $ours = $v.FileSystem -eq 'FAT32' -and $v.FileSystemLabel -eq 'WINSTART'
        if ([math]::Abs([double]$p.Size - $Room) -gt 2MB -or $p.GptType -notin $EfiType, $DataType -or -not ($empty -or $ours)) {
            throw 'There is another partition behind C:, not made by this script.'
        }
        $made = $p
        Say 'Going on with the partition of an earlier run.'
    } else {
        $end = (Get-Disk -Number $n).Size
        if ($end - ($c.Offset + $c.Size) -lt $Room) {
            Say 'Checking C: for errors. This can take a few minutes.'
            $health = Repair-Volume -DriveLetter C -Scan
            if ("$health" -ne 'NoErrorsFound') { throw "The check of C: did not come back clean (answer: '$health')." }
            $new = [uint64]([math]::Floor(($c.Size - $Room) / 1MB) * 1MB)
            $least = (Get-PartitionSupportedSize -DiskNumber $n -PartitionNumber $c.PartitionNumber).SizeMin
            if ($least -gt $new) { throw 'Windows cannot free 300 MB at the end of C: right now.' }
            Say 'Making C: 300 MB smaller.'
            Resize-Partition -DiskNumber $n -PartitionNumber $c.PartitionNumber -Size $new
            $shrunk = $true
            $c = Get-Partition -DriveLetter C
        }
        Say 'Making the start partition.'
        $made = New-Partition -DiskNumber $n -Offset ($c.Offset + $c.Size) -Size $Room -GptType $DataType
        Start-Sleep -Seconds 3
    }

    # Only ever the partition behind C: on the Windows drive. Formatted as a normal one, then marked as a start partition.
    if ((Get-Volume -Partition $made -ErrorAction SilentlyContinue).FileSystem -ne 'FAT32') {
        Format-Volume -Partition $made -FileSystem FAT32 -NewFileSystemLabel 'WINSTART' -Confirm:$false | Out-Null
    }
    if ($made.GptType -ne $EfiType) {
        Set-Partition -DiskNumber $n -PartitionNumber $made.PartitionNumber -GptType $EfiType
    }

    $used = [IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) }
    $letter = 'S', 'T', 'U', 'V', 'W', 'Y' | Where-Object { $_ -notin $used } | Select-Object -First 1
    if (-not $letter) { throw 'No free drive letter.' }
    Add-PartitionAccessPath -DiskNumber $n -PartitionNumber $made.PartitionNumber -AccessPath "${letter}:"
    $path = "${letter}:"

    Say 'Writing the start files.'
    $out = & "$Sys\bcdboot.exe" "$env:windir" /s $path /f UEFI 2>&1
    if ($LASTEXITCODE -ne 0) { throw "bcdboot failed: $out" }
    foreach ($f in 'EFI\Microsoft\Boot\bootmgfw.efi', 'EFI\Microsoft\Boot\BCD') {
        if (-not (Test-Path "$path\$f")) { throw "$f is missing." }
    }
    $list = & "$Sys\bcdedit.exe" /store "$path\EFI\Microsoft\Boot\BCD" /enum all 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $list -notmatch 'winload\.efi' -or $list -notmatch 'partition=C:') { throw 'The new start list does not point at C:.' }
    Add-Content -Path 'C:\own-start-files.log' -Value $list -Encoding ASCII
    if ((StartOrder) -ne $before) { Say 'Note: the start order has changed. If the PC starts Windows by itself, use F11 and pick proxmox.' }
    $done = $true
} catch {
    Say "STOPPED: $_"
    Say 'Windows still starts the old way.'
    if ($made -or $shrunk) { Say 'C: is already 300 MB smaller; running this again goes on from there.' } else { Say 'Nothing was changed.' }
} finally {
    if ($path) {
        Remove-PartitionAccessPath -DiskNumber $n -PartitionNumber $made.PartitionNumber -AccessPath $path -ErrorAction SilentlyContinue -ErrorVariable left
        if ($left) { Say "Note: drive letter $path could not be removed. It goes away or can be removed later." }
    }
}
if ($done) {
    Say 'DONE. Windows has its own start files. Now go back to Proxmox with the pad, so they can be checked and switched on.'
} else { exit 1 }
