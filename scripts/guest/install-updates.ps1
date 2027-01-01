# Installs the updates listed in config/updates.txt (copied to the root of
# the OIC_SETUP CD), in order: download from the Microsoft Update Catalog,
# sha256 check, DISM. Packer reboots after this script.
# Input (environment): OIC_INSTALL_UPDATES.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if ($env:OIC_INSTALL_UPDATES -ne 'true') {
    Write-Host 'Updates disabled, nothing to install'
    exit 0
}

$list = Get-PSDrive -PSProvider FileSystem |
    ForEach-Object { Join-Path $_.Root 'updates.txt' } |
    Where-Object { Test-Path $_ } |
    Select-Object -First 1
if (-not $list) { throw 'updates.txt not found on any drive (OIC_SETUP CD missing?)' }

$work = Join-Path $env:SystemRoot 'Temp\oic-updates'
foreach ($line in Get-Content $list) {
    if (-not $line.Trim() -or $line.StartsWith('#')) { continue }
    $sha256, $url = $line.Trim() -split '\s+'
    $name = ($url -split '/')[-1]
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    $msu = Join-Path $work $name

    Write-Host "Downloading $name"
    (New-Object System.Net.WebClient).DownloadFile($url, $msu)
    $hash = (Get-FileHash -Path $msu -Algorithm SHA256).Hash
    if ($hash -ne $sha256) { throw "$name checksum mismatch: got $hash" }

    # wusa.exe is refused in a WinRM session. Since 24H2, DISM takes the .msu
    # file itself, which also holds the servicing stack update.
    Write-Host "Installing $name"
    & dism.exe /Online /Add-Package "/PackagePath:$msu" /NoRestart /Quiet
    # 3010: success, reboot required.
    if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 3010) {
        throw "$name failed with exit code $LASTEXITCODE, see $env:SystemRoot\Logs\DISM\dism.log"
    }
    Write-Host "$name installed (exit code $LASTEXITCODE)"
    Remove-Item -Path $work -Recurse -Force
}
exit 0
