# Enables OpenSSH Server in Windows: sshd service, autostart, firewall rule,
# PowerShell as the default shell.
# Runs automatically at the end of installation (oem/install.bat)
# or manually in an elevated PowerShell.
# Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less files as ANSI.
$ErrorActionPreference = 'Stop'

function Write-Step($msg) { Write-Host "[ssh] $msg" }

if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
    Write-Step 'Installing OpenSSH Server capability...'
    try {
        Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
    } catch {
        Write-Step "Capability install failed ($($_.Exception.Message)), trying MSI from GitHub..."
    }
}

if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
    # The capability comes from Windows Update, which may be disabled.
    # Fallback: Microsoft's Win32-OpenSSH build (github.com/PowerShell/Win32-OpenSSH).
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $release = Invoke-RestMethod 'https://api.github.com/repos/PowerShell/Win32-OpenSSH/releases/latest' `
        -Headers @{ 'User-Agent' = 'win-isolate' }
    $asset = $release.assets | Where-Object { $_.name -like 'OpenSSH-Win64-*.msi' } | Select-Object -First 1
    if (-not $asset) { throw 'OpenSSH-Win64 MSI not found in the latest Win32-OpenSSH release' }
    $msi = Join-Path $env:TEMP $asset.name
    Write-Step "Downloading $($asset.name)..."
    Invoke-WebRequest $asset.browser_download_url -OutFile $msi -UseBasicParsing
    Start-Process msiexec.exe -ArgumentList '/i', "`"$msi`"", '/qn', '/norestart' -Wait
    Remove-Item $msi -Force -ErrorAction SilentlyContinue
}

if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) { throw 'sshd service still missing' }

Set-Service sshd -StartupType Automatic
Start-Service sshd

if (-not (Get-NetFirewallRule -Name 'win-isolate-sshd' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name 'win-isolate-sshd' -DisplayName 'OpenSSH Server (sshd)' `
        -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow -Profile Any | Out-Null
}

New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -PropertyType String -Force `
    -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" | Out-Null

Write-Step 'Done: sshd is running on port 22.'
