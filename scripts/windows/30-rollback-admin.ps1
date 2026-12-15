#Requires -RunAsAdministrator
<#
30-rollback-admin.ps1 - remove the ADMIN tier and restore the confined tier.

Removes hermes from BUILTIN\Administrators unconditionally (every confined tier
requires it), restores the pre-admin sshd_config from the backup recorded in
C:\ProgramData\hermes\admin-deploy.json, and restarts sshd. The restored config
is whatever was live before the admin deploy - the MONITOR wrapper on a clean
build, or the ACT wrapper if ACT was deployed first.

    powershell -ExecutionPolicy Bypass -File .\30-rollback-admin.ps1
#>
[CmdletBinding()]
param(
    [string]$MarkerPath = 'C:\ProgramData\hermes\admin-deploy.json'
)
$ErrorActionPreference = 'Stop'
function Step { param($m) Write-Host "`n=== $m" -ForegroundColor Cyan }
function Say  { param($m) Write-Host "    $m" }
function Die  { param($m) throw $m }

$cfg     = 'C:\ProgramData\ssh\sshd_config'
$sshdExe = 'C:\Windows\System32\OpenSSH\sshd.exe'
$adminSid = 'S-1-5-32-544'

if (-not (Test-Path $MarkerPath)) { Die "marker missing: $MarkerPath - was 30-deploy-admin.ps1 run here?" }
$m = Get-Content $MarkerPath -Raw | ConvertFrom-Json
Step "Marker"
Say "backup: $($m.backup)"
if (-not (Test-Path $m.backup)) { Die 'config backup missing; restore manually' }

Step 'Administrators membership'
Remove-LocalGroupMember -SID $adminSid -Member 'hermes' -ErrorAction SilentlyContinue
$still = @(Get-LocalGroupMember -SID $adminSid -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -ieq "$env:COMPUTERNAME\hermes" }).Count -gt 0
if ($still) { Die 'hermes is still in BUILTIN\Administrators' }
Say 'hermes removed from BUILTIN\Administrators'

Step 'Restore sshd_config'
Copy-Item $m.backup $cfg -Force
& $sshdExe -t -f $cfg
if ($LASTEXITCODE -ne 0) { Die 'restored config failed validation; sshd NOT restarted' }
Say 'config restored and validated'

Step 'Restart sshd'
Restart-Service sshd -Force
Start-Sleep -Seconds 1
$svc = Get-Service sshd
if ($svc.Status -ne 'Running') { Die "sshd $($svc.Status) after restore" }
Say "sshd $($svc.Status)"

Remove-Item $MarkerPath -Force
Write-Host ''
Write-Host 'Confined tier restored (ForceCommand wrapper active); run tests/windows_verify.sh from the Hermes host.' -ForegroundColor Green
