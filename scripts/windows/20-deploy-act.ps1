#Requires -RunAsAdministrator
<#
20-deploy-act.ps1 - ACT tier for the Hermes Windows access.

Adds on top of 10-deploy-monitor.ps1 (MONITOR), idempotently:
  1. SCM read ACE for hermes (CONNECT + ENUMERATE) - network logons are denied
     the Service Control Manager by default.
  2. Per-service QUERY_STATUS + START + STOP ACEs on an allowlist of services.
  3. One writable config directory (C:\ProgramData\hermes-act\config) owned by
     SYSTEM/Administrators with Modify for hermes.
  4. Installs hermes-shell-act.ps1 over the ForceCommand wrapper (same path).

SDDL originals are backed up to C:\ProgramData\hermes\act-sddl-backup-<stamp>.json.
Rollback: 20-rollback-act.ps1.

Run elevated after 10-deploy-monitor.ps1 has succeeded:
    powershell -ExecutionPolicy Bypass -File .\20-deploy-act.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [string]$ExpectedHostname,
    [string[]]$Services = @('Spooler', 'BITS', 'W32Time')
)

$ErrorActionPreference = 'Stop'
function Step { param($m) Write-Host "`n=== $m" -ForegroundColor Cyan }
function Say  { param($m) Write-Host "    $m" }
function Die  { param($m) throw $m }

$root     = 'C:\ProgramData\hermes'
$wrapper  = Join-Path $root 'hermes-shell.ps1'
$actConfig = 'C:\ProgramData\hermes-act\config'
$adminGrp = 'BUILTIN\Administrators'

# ---------- 0. Preconditions ----------
Step 'Preconditions'
if ($env:COMPUTERNAME -ine $ExpectedHostname) { Die "hostname mismatch: got '$env:COMPUTERNAME'" }
if (-not (Test-Path $wrapper)) { Die 'MONITOR tier not deployed - run 10-deploy-monitor.ps1 first' }
$u = Get-LocalUser -Name hermes -ErrorAction SilentlyContinue
if (-not $u) { Die 'local user hermes missing - run 10-deploy-monitor.ps1 first' }
$svc = Get-Service sshd -ErrorAction SilentlyContinue
if (-not $svc -or $svc.Status -ne 'Running') { Die 'sshd not running - run 10-deploy-monitor.ps1 first' }
$sid = $u.SID.Value
Say "hermes SID: $sid"
$stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
$backup = Join-Path $root "act-sddl-backup-$stamp.json"

# ---------- helpers ----------
function Get-Sddl([string]$target) {
    $out = & sc.exe sdshow $target 2>&1
    if ($LASTEXITCODE -ne 0) { Die "sc sdshow $target failed: $($out -join ' ')" }
    return (($out | Where-Object { $_ -and $_.Trim() }) -join '').Trim()
}
function Set-SidAce([string]$sddl, [string]$rights) {
    # Replace any existing ACE for this SID with our explicit rights, then insert
    # it inside the DACL (before a SACL if one exists).
    $pattern = '\(A;;[^)]*;;;' + [regex]::Escape($sid) + '\)'
    $clean = [regex]::Replace($sddl, $pattern, '')
    $ace = "(A;;$rights;;;$sid)"
    $i = $clean.IndexOf('S:')
    if ($i -ge 0) { return $clean.Insert($i, $ace) }
    return $clean + $ace
}
function Apply-Sddl([string]$target, [string]$sddl) {
    if ($sddl -notmatch '^D:' -or ([regex]::Matches($sddl, '\(').Count -ne ([regex]::Matches($sddl, '\)').Count))) {
        Die "refusing to apply suspicious SDDL on $target"
    }
    & sc.exe sdset $target $sddl | Out-Null
    if ($LASTEXITCODE -ne 0) { Die "sc sdset $target failed (exit $LASTEXITCODE)" }
    $now = Get-Sddl $target
    if ($now -notmatch [regex]::Escape(";;;$sid)")) { Die "ACE for hermes not present after sdset on $target" }
}

# ---------- 1. Back up current SDDLs ----------
Step 'Backup current SDDLs'
$state = [ordered]@{ scmanager = (Get-Sddl 'scmanager'); services = [ordered]@{} }
foreach ($s in $Services) {
    & sc.exe query $s | Out-Null
    if ($LASTEXITCODE -ne 0) { Die "service '$s' not found on this host" }
    $state.services[$s] = Get-Sddl $s
}
$state | ConvertTo-Json -Depth 4 | Set-Content -Path $backup -Encoding ASCII
Say "backup: $backup"

# ---------- 2. SCM read ACE ----------
Step 'Service Control Manager'
$scmNew = Set-SidAce $state.scmanager 'CCLC'
if ($scmNew -ne $state.scmanager) {
    Apply-Sddl 'scmanager' $scmNew
    Say 'granted CONNECT + ENUMERATE to hermes'
} else {
    Say 'ACE already present'
}

# ---------- 3. Per-service start/stop ----------
Step "Service grants: $($Services -join ', ')"
foreach ($s in $Services) {
    $orig = $state.services[$s]
    $new  = Set-SidAce $orig 'LCRPWP'
    if ($new -ne $orig) {
        Apply-Sddl $s $new
        Say "$s : QUERY_STATUS + START + STOP granted"
    } else {
        Say "$s : ACE already present"
    }
}

# ---------- 4. ACT config directory ----------
Step 'ACT config directory'
New-Item -ItemType Directory -Force -Path $actConfig | Out-Null
icacls (Split-Path $actConfig) /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' "${adminGrp}:(OI)(CI)F" | Out-Null
icacls $actConfig /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' "${adminGrp}:(OI)(CI)F" 'hermes:(OI)(CI)M' | Out-Null
Say "writable by hermes (Modify): $actConfig"

# ---------- 5. Install ACT wrapper ----------
Step 'ACT wrapper'
$src = Join-Path $PSScriptRoot 'hermes-shell-act.ps1'
if (-not (Test-Path $src)) { Die 'hermes-shell-act.ps1 not found next to this script' }
Copy-Item -Path $src -Destination $wrapper -Force
icacls $wrapper /inheritance:r | Out-Null
icacls $wrapper /grant:r 'SYSTEM:F' "${adminGrp}:F" 'hermes:RX' | Out-Null
icacls $wrapper /setowner 'hermes' | Out-Null
Say "installed: $wrapper"

# ---------- 6. Summary ----------
Step 'Summary'
Say "services : $($Services -join ', ') (start/stop/query only)"
Say "config   : $actConfig (Modify for hermes, .txt keys only via wrapper)"
Say "wrapper  : $wrapper (ACT commands: act list/restart/config-*)"
Say "backup   : $backup"
Write-Host ''
Write-Host 'Next: run 20-verify.ps1, then the ACT sweep from the Hermes host.' -ForegroundColor Green
