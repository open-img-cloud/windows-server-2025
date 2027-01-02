# Last provisioning step before sysprep (Packer shutdown_command).
$ErrorActionPreference = 'Stop'

# Forget any Cloudbase-Init run on the build VM.
Stop-Service -Name cloudbase-init -ErrorAction SilentlyContinue
Remove-Item -Path 'HKLM:\SOFTWARE\Cloudbase Solutions\Cloudbase-Init\*' -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -Path "$env:ProgramFiles\Cloudbase Solutions\Cloudbase-Init\log\*" -Force -ErrorAction SilentlyContinue

# Undo the build only WinRM settings (enable-winrm.ps1) on the first boot of
# each instance: SetupComplete.cmd runs once, as SYSTEM, at the end of
# Windows Setup after sysprep. Cloudbase-Init then creates its own HTTPS
# listener (ConfigWinRMListenerPlugin).
$setupScripts = "$env:SystemRoot\Setup\Scripts"
New-Item -ItemType Directory -Path $setupScripts -Force | Out-Null
$lines = @(
    '@echo off',
    'netsh advfirewall firewall delete rule name="Packer build WinRM (HTTP)"',
    'call winrm set winrm/config/service @{AllowUnencrypted="false"}',
    'call winrm set winrm/config/service/auth @{Basic="false"}',
    'call winrm delete winrm/config/Listener?Address=*+Transport=HTTP'
)
Add-Content -Path (Join-Path $setupScripts 'SetupComplete.cmd') -Value $lines -Encoding ASCII

# Component store cleanup (clean_updates_online): smaller image, updates can
# no longer be uninstalled.
& dism.exe /Online /Cleanup-Image /StartComponentCleanup /ResetBase /Quiet
if ($LASTEXITCODE -ne 0) { Write-Warning "DISM component cleanup exited with $LASTEXITCODE" }

# Temporary files, event logs, installers.
Remove-Item -Path "$env:SystemRoot\Temp\*.msi" -Force -ErrorAction SilentlyContinue
Remove-Item -Path "$env:SystemRoot\SoftwareDistribution\Download\*" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -Path "$env:TEMP\*" -Recurse -Force -ErrorAction SilentlyContinue
Get-WinEvent -ListLog * -ErrorAction SilentlyContinue |
    Where-Object { $_.RecordCount -gt 0 -and $_.IsEnabled } |
    ForEach-Object { try { [System.Diagnostics.Eventing.Reader.EventLogSession]::GlobalSession.ClearLog($_.LogName) } catch { } }

# Setup of Windows Server 2025 shrinks C: to add a recovery partition after
# it, whatever the answer file says, and C: can then not be extended on the
# instances. Move the recovery environment back to C:, drop that partition.
$c = Get-Partition -DriveLetter C
$after = @(Get-Partition -DiskNumber $c.DiskNumber | Where-Object { $_.Offset -gt $c.Offset })
if ($after) {
    $after | ForEach-Object { Write-Host "Partition after C: $($_.PartitionNumber), $($_.Type), $($_.Size) bytes" }
    # MBR type 0x27 or GPT type "Windows recovery".
    $other = @($after | Where-Object {
            $_.MbrType -ne 0x27 -and $_.GptType -ne '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}' })
    if ($other) { throw 'The partition after C: is not a recovery partition' }
    & reagentc.exe /disable
    if ($LASTEXITCODE -ne 0) { throw "reagentc /disable exited with $LASTEXITCODE" }
    $after | Remove-Partition -Confirm:$false
    $max = (Get-PartitionSupportedSize -DriveLetter C).SizeMax
    Resize-Partition -DriveLetter C -Size $max
    & reagentc.exe /enable
    if ($LASTEXITCODE -ne 0) { Write-Warning "reagentc /enable exited with $LASTEXITCODE" }
}
Write-Host "C: is the last partition, $((Get-Partition -DriveLetter C).Size) bytes"

# Release free blocks: the disk is attached with discard=unmap and
# detect-zeroes=unmap, so zeros turn into holes in the qcow2. Not with
# Optimize-Volume -ReTrim: it fails on current builds of Windows Server 2025
# (error 40004).
$v = Get-Volume -DriveLetter C
Write-Host "C: $([math]::Round(($v.Size - $v.SizeRemaining) / 1GB, 1)) GB used"
$zero = 'C:\oic-zero.tmp'
$buffer = New-Object byte[] (4MB)
$stream = New-Object IO.FileStream($zero, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough)
try {
    $left = (Get-Volume -DriveLetter C).SizeRemaining - 512MB
    while ($left -gt 0) {
        $stream.Write($buffer, 0, $buffer.Length)
        $left -= $buffer.Length
    }
} finally {
    $stream.Close()
    Remove-Item -Path $zero -Force
}

Write-Host 'Cleanup done, sysprep runs next'
