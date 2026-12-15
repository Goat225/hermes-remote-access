#Requires -RunAsAdministrator
<#
20-rollback-act.ps1 - remove the ACT tier and return to MONITOR.

Restores the SCM + service SDDLs from the newest act-sddl-backup-*.json,
reinstalls the MONITOR wrapper, and removes the ACT config directory.
Does not touch the MONITOR account/sshd/firewall (use hermes_rollback_nodocker
equivalent or the runbook for a full removal).

    powershell -ExecutionPolicy Bypass -File .\20-rollback-act.ps1 [-BackupPath <json>]
#>
[CmdletBinding()]
param(
    [string]$BackupPath = ''
)
$ErrorActionPreference = 'Stop'
function Step { param($m) Write-Host "`n=== $m" -ForegroundColor Cyan }
function Say  { param($m) Write-Host "    $m" }
function Die  { param($m) throw $m }

$root = 'C:\ProgramData\hermes'
$wrapper = Join-Path $root 'hermes-shell.ps1'
$sid = (Get-LocalUser -Name hermes -ErrorAction SilentlyContinue).SID.Value
if (-not $BackupPath) {
    $BackupPath = Get-ChildItem $root -Filter 'act-sddl-backup-*.json' |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $BackupPath -or -not (Test-Path $BackupPath)) { Die 'no ACT SDDL backup found' }
Say "backup: $BackupPath"
$state = Get-Content $BackupPath -Raw | ConvertFrom-Json

function Get-Sddl([string]$target) {
    return (((& sc.exe sdshow $target 2>&1) | Where-Object { $_ -and $_.Trim() }) -join '').Trim()
}
function Assert-AceGone([string]$target, [string]$rights) {
    if (-not $sid) { return }
    if ((Get-Sddl $target) -match [regex]::Escape("(A;;$rights;;;$sid)")) {
        Die "$target still carries the $rights hermes ACE after restore"
    }
    Say "$target : $rights ACE absent"
}

Step 'Restore SCM SDDL'
& sc.exe sdset scmanager $state.scmanager | Out-Null
if ($LASTEXITCODE -ne 0) { Die 'sc sdset scmanager failed' }
Say 'restored'
Assert-AceGone 'scmanager' 'CCLC'

Step 'Restore service SDDLs'
foreach ($p in $state.services.PSObject.Properties) {
    & sc.exe sdset $p.Name $p.Value | Out-Null
    if ($LASTEXITCODE -ne 0) { Die "sc sdset $($p.Name) failed" }
    Say "$($p.Name) restored"
    Assert-AceGone $p.Name 'LCRPWP'
}

Step 'Reinstall MONITOR wrapper'
$src = Join-Path $PSScriptRoot 'hermes-shell.ps1'
if (-not (Test-Path $src)) { Die 'hermes-shell.ps1 not found next to this script' }
Copy-Item $src $wrapper -Force
icacls $wrapper /inheritance:r | Out-Null
icacls $wrapper /grant:r 'SYSTEM:F' 'BUILTIN\Administrators:F' 'hermes:RX' | Out-Null
icacls $wrapper /setowner 'hermes' | Out-Null
Say 'MONITOR wrapper restored'

Step 'Remove ACT config directory'
Remove-Item -Recurse -Force 'C:\ProgramData\hermes-act' -ErrorAction SilentlyContinue
Say 'removed C:\ProgramData\hermes-act'
