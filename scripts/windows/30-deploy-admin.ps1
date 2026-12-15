#Requires -RunAsAdministrator
<#
30-deploy-admin.ps1 - FULL ADMIN tier for the Hermes Windows access.

Run elevated, on top of a verified 10-deploy-monitor.ps1 (MONITOR) installation.

Changes, idempotently:
  1. Rewrites sshd_config WITHOUT the ForceCommand wrapper for hermes (the
     wrapper is bypassed; the account gets its normal shell). Key-only auth,
     AllowUsers, forwarding-off and the rest of the hardening stay.
  2. Adds hermes to BUILTIN\Administrators (elevated token verified over SSH
     on this host - no LocalAccountTokenFilterPolicy needed).
  3. Restarts sshd and verifies it came back.

Backs up the pre-admin config and writes C:\ProgramData\hermes\admin-deploy.json
for 30-rollback-admin.ps1. Fail-closed: if the new config fails `sshd -t`, the
old one stays; if the service does not return, the backup is restored.

    powershell -ExecutionPolicy Bypass -File .\30-deploy-admin.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [string]$ExpectedHostname
)

$ErrorActionPreference = 'Stop'
function Step { param($m) Write-Host "`n=== $m" -ForegroundColor Cyan }
function Say  { param($m) Write-Host "    $m" }
function Die  { param($m) throw $m }

$root    = 'C:\ProgramData\hermes'
$sshdDir = 'C:\ProgramData\ssh'
$cfg     = Join-Path $sshdDir 'sshd_config'
$sshdExe = 'C:\Windows\System32\OpenSSH\sshd.exe'
$wrapper = Join-Path $root 'hermes-shell.ps1'
$marker  = Join-Path $root 'admin-deploy.json'
$adminSid = 'S-1-5-32-544'

Step 'Preconditions'
if ($env:COMPUTERNAME -ine $ExpectedHostname) { Die "hostname mismatch: got '$env:COMPUTERNAME'" }
if (-not (Test-Path $cfg)) { Die 'sshd_config missing - run 10-deploy-monitor.ps1 first' }
$u = Get-LocalUser -Name hermes -ErrorAction SilentlyContinue
if (-not $u) { Die 'local user hermes missing - run 10-deploy-monitor.ps1 first' }
$svc = Get-Service sshd -ErrorAction SilentlyContinue
if (-not $svc -or $svc.Status -ne 'Running') { Die 'sshd not running - run 10-deploy-monitor.ps1 first' }
Say "host=$env:COMPUTERNAME  user=hermes  sshd=$($svc.Status)"

# ---------- 1. Back up config ----------
$stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
$backup = "$cfg.bak-admin-$stamp"
Copy-Item $cfg $backup -Force
Say "config backup: $backup"

# ---------- 2. New config: no ForceCommand ----------
Step 'sshd_config (admin tier)'
$configText = @'
# Managed by hermes-remote-access - 30-deploy-admin.ps1 (FULL ADMIN tier).
# No ForceCommand: hermes gets its normal shell. Hardening is unchanged.
Port 22
AddressFamily any
ListenAddress 0.0.0.0

HostKey C:/ProgramData/ssh/ssh_host_ed25519_key

PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PermitRootLogin no
AuthenticationMethods publickey
MaxAuthTries 3
LoginGraceTime 20
UseDNS no

AllowUsers hermes
AllowTcpForwarding no
AllowAgentForwarding no
AllowStreamLocalForwarding no
X11Forwarding no
PermitTunnel no
PermitUserEnvironment no
ClientAliveInterval 60
ClientAliveCountMax 3
LogLevel VERBOSE

Match User hermes
    AuthorizedKeysFile C:/ProgramData/hermes/authorized_keys
Match all
'@
$newCfg = "$cfg.new"
Set-Content -Path $newCfg -Value $configText -Encoding ASCII
& $sshdExe -t -f $newCfg
if ($LASTEXITCODE -ne 0) { Remove-Item $newCfg -Force -ErrorAction SilentlyContinue; Die 'sshd config validation failed; existing config untouched' }
$effective = (& $sshdExe -T -f $newCfg 2>&1) -join "`n"
if ($effective -match '(?im)^\s*forcecommand\s+.*hermes-shell') { Remove-Item $newCfg -Force -ErrorAction SilentlyContinue; Die 'wrapper ForceCommand still present in effective config' }
Move-Item -Force $newCfg $cfg
Say 'config validated (no ForceCommand) and installed'

# ---------- 3. Administrators membership ----------
Step 'Administrators group'
$adminGroup = Get-LocalGroup -SID $adminSid
$already = @(Get-LocalGroupMember -SID $adminSid | Where-Object { $_.Name -ieq "$env:COMPUTERNAME\hermes" }).Count -gt 0
$added = $false
if (-not $already) {
    Add-LocalGroupMember -SID $adminSid -Member 'hermes'
    $added = $true
    Say 'added hermes to BUILTIN\Administrators'
} else {
    Say 'hermes already in BUILTIN\Administrators'
}

# ---------- 4. Restart sshd ----------
Step 'sshd restart'
try {
    Restart-Service sshd -Force
    Start-Sleep -Seconds 1
    $now = Get-Service sshd
    if ($now.Status -ne 'Running') { throw "service state $($now.Status)" }
    Say "sshd $($now.Status)"
} catch {
    Say "restart failed: $($_.Exception.Message) - restoring previous config"
    Copy-Item $backup $cfg -Force
    if ($added) { Remove-LocalGroupMember -SID $adminSid -Member 'hermes' -ErrorAction SilentlyContinue }
    Restart-Service sshd -Force -ErrorAction SilentlyContinue
    Die 'admin deploy failed and was reverted'
}

# ---------- 5. Marker for rollback ----------
@{ backup = $backup; added_group = $added; stamp = $stamp } | ConvertTo-Json |
    Set-Content -Path $marker -Encoding ASCII
Say "rollback marker: $marker"

Step 'Summary'
Say 'tier     : FULL ADMIN (root-equivalent on this VM)'
Say 'sshd     : no ForceCommand; key-only auth and hardening unchanged'
Say 'account  : hermes in BUILTIN\Administrators (elevated token over SSH)'
Say 'rollback : 30-rollback-admin.ps1'
Write-Host ''
Write-Host 'Verify from the Hermes host with tests/windows_verify_admin.sh.' -ForegroundColor Green
