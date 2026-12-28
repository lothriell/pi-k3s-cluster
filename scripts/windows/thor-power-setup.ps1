#Requires -RunAsAdministrator
# thor power monitoring + WSL keep-alive (2026-12-23). Run once in an ADMIN PowerShell:
#   powershell -ExecutionPolicy Bypass -File "$HOME\Downloads\thor-power-setup.ps1"
# Idempotent: safe to re-run (also the upgrade path — bump the pinned URLs + hashes).
#
# 1. PawnIO 2.2.0 — signed kernel driver LibreHardwareMonitor needs for CPU power/temps
#    (replaced WinRing0, which Defender flags).
# 2. OhmGraphite 0.38.0 — Windows service wrapping LibreHardwareMonitorLib, Prometheus
#    endpoint on :4445/metrics (scraped by the cluster over the tailnet).
# 3. Firewall: :4445 inbound from the tailnet (100.64.0.0/10) only.
# 4. Scheduled task "WSL keep-alive": starts WSL hidden at logon and keeps it running,
#    so Ansible (which reaches thor through WSL) works after a reboot.
$ErrorActionPreference = 'Stop'
$work = Join-Path $env:TEMP 'thor-power'
New-Item -ItemType Directory -Force $work | Out-Null

function Get-Pinned($url, $sha256, $out) {
    Invoke-WebRequest $url -OutFile $out -UseBasicParsing
    $h = (Get-FileHash $out -Algorithm SHA256).Hash.ToLower()
    if ($h -ne $sha256) { Remove-Item $out; throw "SHA256 mismatch for $url ($h)" }
}

# --- 1. PawnIO -------------------------------------------------------------------
if (-not (Get-Service PawnIO -ErrorAction SilentlyContinue)) {
    Write-Host '== Installing PawnIO driver'
    $p = Join-Path $work 'PawnIO_setup.exe'
    Get-Pinned 'https://github.com/namazso/PawnIO.Setup/releases/download/2.2.0/PawnIO_setup.exe' `
        '1f519a22e47187f70a1379a48ca604981c4fcf694f4e65b734aaa74a9fba3032' $p
    Start-Process $p -ArgumentList '-install', '-silent' -Wait
    if (-not (Get-Service PawnIO -ErrorAction SilentlyContinue)) {
        Write-Host '   Silent install did not take: the PawnIO installer opens now, click Install.'
        Start-Process $p -Wait
    }
} else { Write-Host '== PawnIO already installed' }

# --- 2. OhmGraphite --------------------------------------------------------------
$dir = 'C:\Program Files\OhmGraphite'
$exe = Join-Path $dir 'OhmGraphite.exe'
$svc = Get-Service OhmGraphite -ErrorAction SilentlyContinue
if ($svc -and $svc.Status -ne 'Stopped') { & $exe stop | Out-Null; Start-Sleep 2; Stop-Process -Name OhmGraphite -Force -ErrorAction SilentlyContinue }
Write-Host '== Installing OhmGraphite'
$z = Join-Path $work 'OhmGraphite.zip'
Get-Pinned 'https://github.com/nickbabcock/OhmGraphite/releases/download/v0.38.0/OhmGraphite-0.38.0.zip' `
    '35dc1fea76f3f2f766ea0d416a1ac01ce61e3e6c239e13aad97b29d7ec9de418' $z
Expand-Archive $z -DestinationPath $dir -Force
@'
<?xml version="1.0" encoding="utf-8" ?>
<configuration>
  <appSettings>
    <add key="type" value="prometheus" />
    <add key="prometheus_port" value="4445" />
    <add key="prometheus_host" value="*" />
    <add key="/network/enabled" value="false" />
    <!-- disks/controllers off: a USB drive made every scrape hang (SMART reads block) -->
    <add key="/storage/enabled" value="false" />
    <add key="/controller/enabled" value="false" />
  </appSettings>
</configuration>
'@ | Set-Content -Path (Join-Path $dir 'OhmGraphite.exe.config') -Encoding UTF8
if (-not $svc) { & $exe install }
& $exe start

# --- 3. Firewall -----------------------------------------------------------------
$rule = 'OhmGraphite Prometheus (tailnet)'
Remove-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName $rule -Direction Inbound -Protocol TCP -LocalPort 4445 `
    -RemoteAddress 100.64.0.0/10 -Action Allow -Profile Any | Out-Null

# --- 4. WSL keep-alive at logon ----------------------------------------------------
$user = "$env:USERDOMAIN\$env:USERNAME"
$a  = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument '--headless wsl.exe --exec /bin/sleep infinity'
$t  = New-ScheduledTaskTrigger -AtLogOn -User $user
$s  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
$pr = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName 'WSL keep-alive' -Action $a -Trigger $t -Settings $s -Principal $pr -Force | Out-Null
Start-ScheduledTask -TaskName 'WSL keep-alive'

# --- Check -----------------------------------------------------------------------
Start-Sleep 8
Write-Host '== Services'
Get-Service PawnIO, OhmGraphite | Format-Table Name, Status, StartType -AutoSize
Write-Host '== Power sensors on :4445/metrics'
try {
    (Invoke-WebRequest http://localhost:4445/metrics -UseBasicParsing).Content -split "`n" |
        Select-String -Pattern 'watts' | Select-Object -First 12 | ForEach-Object { $_.Line }
} catch { Write-Host "   metrics not answering yet: $_" }
Write-Host 'Done. Tell Claude it ran.'
