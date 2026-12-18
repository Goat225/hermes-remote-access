#Requires -RunAsAdministrator
<#
10-deploy-monitor.ps1 - Hermes confined SSH monitor access for Windows 11 (MONITOR tier).

Idempotent and fail-closed. Order matters: sshd is hardened and firewalled
BEFORE the confined account is created, so there is never a window where the
account exists behind a permissive config.

  1. Preconditions: Windows 11, expected hostname, well-formed pubkey, and a
     pending-reboot check (OpenSSH install fails until a pending Windows Update
     reboot is done; the script stops and asks before continuing).
  2. Install the OpenSSH Server optional feature (if absent).
  3. Generate the ed25519 host key (if absent) - before sshd ever starts.
  4. Install hermes-shell.ps1 + authorized_keys under C:\ProgramData\hermes
     with ACLs limited to SYSTEM / Administrators / hermes; owner hermes.
  5. Write hardened sshd_config, validate with `sshd -t`, then install.
  6. Replace stock OpenSSH firewall rules with one inbound 22/tcp rule
     scoped to the Hermes client IP; only then start sshd.
  7. Create the standard local user `hermes` LAST (never an Administrator),
     add to Event Log Readers + Performance Monitor Users.

Run elevated from the folder that contains hermes-shell.ps1:
    powershell -ExecutionPolicy Bypass -File .\10-deploy-monitor.ps1 -ExpectedHostname <name> -HermesClientIp <ip> -HermesPubKey '<key>'
Pass -AllowPendingReboot to skip the pending-reboot prompt and continue anyway
(default is fail-closed: anything but 'y' at the prompt aborts).

Rollback: see docs/windows-openssh.md.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [string]$ExpectedHostname,
    [Parameter(Mandatory=$true)]
    [string]$HermesClientIp,
    [Parameter(Mandatory=$true)]
    [string]$HermesPubKey,
    [switch]$AllowPendingReboot
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Step { param($m) Write-Host "`n=== $m" -ForegroundColor Cyan }
function Say { param($m) Write-Host "    $m" }
function Die { param($m) throw $m }

# ---------- 0. Preconditions ----------
Step 'Preconditions'
if ($env:COMPUTERNAME -ine $ExpectedHostname) {
    Die "hostname mismatch: got '$env:COMPUTERNAME', expected '$ExpectedHostname' (pass -ExpectedHostname <name> only if intentional)"
}
$os = Get-CimInstance Win32_OperatingSystem
if ($os.Caption -notmatch 'Windows 11') { Die "not Windows 11: $($os.Caption)" }
if ($HermesPubKey -notmatch '^ssh-(ed25519|rsa) [A-Za-z0-9+/=]{40,} \S+$') { Die 'HermesPubKey does not look like an SSH public key' }

$root     = 'C:\ProgramData\hermes'
$wrapper  = Join-Path $root 'hermes-shell.ps1'
$ak       = Join-Path $root 'authorized_keys'
$sshdDir  = Join-Path $env:ProgramData 'ssh'
$cfg      = Join-Path $sshdDir 'sshd_config'
$sshdExe  = Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'
$keygen   = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keygen.exe'
$adminGrp = 'BUILTIN\Administrators'

New-Item -ItemType Directory -Force -Path $root | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
Start-Transcript -Path (Join-Path $root "deploy-$stamp.log") -Append | Out-Null

Say "host=$env:COMPUTERNAME  os=$($os.Caption)  build=$($os.BuildNumber)"
Say "client IP allowed: $HermesClientIp"

# ---------- 0b. Pending reboot preflight ----------
# Add-WindowsCapability for OpenSSH.Server fails while a Windows Update /
# servicing reboot is pending ("...restart is pending" / 0x800f0922). The
# state lives in the registry; check it before doing anything and let the
# operator choose: reboot first (recommended) or continue anyway.
Step 'Pending reboot check'
$pending = @()
$cbs = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
if (Test-Path "$cbs\RebootPending")    { $pending += 'CBS RebootPending' }
if (Test-Path "$cbs\RebootInProgress") { $pending += 'CBS RebootInProgress' }
if (Test-Path "$cbs\PackagesPending")  { $pending += 'CBS PackagesPending' }
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
    $pending += 'WindowsUpdate RebootRequired'
}
$sm = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue
if ($sm -and ($sm.PendingFileRenameOperations -or $sm.PendingFileRenameOperations2)) {
    $pending += 'Session Manager PendingFileRenameOperations'
}
if ($pending.Count -gt 0) {
    Say ("PENDING REBOOT detected: " + ($pending -join '; '))
    Say 'OpenSSH Server (Add-WindowsCapability) fails until this reboot is done.'
    Say 'Recommended: reboot Windows, then re-run 10-deploy-monitor.ps1.'
    if ($AllowPendingReboot) {
        Say 'AllowPendingReboot specified - continuing despite pending reboot'
    } else {
        $answer = Read-Host '    Continue anyway? Type y to continue; anything else aborts [N]'
        if ($answer) { $answer = $answer.Trim() }
        if ($answer -notmatch '^(y|yes)$') {
            Die 'aborted: pending reboot detected - reboot Windows first, then re-run 10-deploy-monitor.ps1'
        }
        Say 'operator chose to continue despite pending reboot'
    }
} else {
    Say 'no pending reboot detected'
}

# ---------- 1. OpenSSH Server feature ----------
Step 'OpenSSH Server feature'
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
if (-not $cap) { Die 'OpenSSH.Server capability not found in this image' }
if ($cap.State -ne 'Installed') {
    Say "installing $($cap.Name) (needs Windows Update access) ..."
    try { Add-WindowsCapability -Online -Name $cap.Name | Out-Null }
    catch {
        Die "Add-WindowsCapability failed: $($_.Exception.Message). If Windows Update has a reboot pending, reboot and re-run; otherwise install 'OpenSSH Server' from Settings > System > Optional Features, then re-run."
    }
}
Say 'OpenSSH Server present'
if (-not (Test-Path $sshdExe)) { Die "sshd.exe not found at $sshdExe after install" }

# ---------- 2. Host key (before sshd ever starts) ----------
Step 'Host key'
$hostKey = Join-Path $sshdDir 'ssh_host_ed25519_key'
if (Test-Path $hostKey) {
    $pre = Get-Acl $hostKey
    $preBad = @($pre.Access | Where-Object { $_.IdentityReference.Value -notmatch 'SYSTEM|Administrators' })
    if ($preBad.Count -gt 0 -or $pre.Owner -notmatch 'SYSTEM|Administrators') {
        Say 'existing host key has a non-strict ACL - regenerating it'
        try {
            Remove-Item $hostKey -Force -ErrorAction Stop
            Remove-Item "$hostKey.pub" -Force -ErrorAction SilentlyContinue
        } catch { Die "cannot remove non-strict host key: $($_.Exception.Message)" }
    }
}
if (-not (Test-Path $hostKey)) {
    New-Item -ItemType Directory -Force -Path $sshdDir | Out-Null
    & $keygen -q -t ed25519 -N '""' -f $hostKey
    if ($LASTEXITCODE -ne 0) { Die "ssh-keygen failed (exit $LASTEXITCODE)" }
    Say "generated $hostKey"
} else {
    Say "host key exists: $hostKey"
}
# Win32-OpenSSH strict check: private host keys must be owned by SYSTEM or Administrators
# and not readable by anyone else. ssh-keygen run from an elevated admin session leaves the
# owner as that admin plus inherited read ACEs, and sshd then refuses the key with
# "bad permissions" / "no hostkeys available" at service start (SCM 1067, no logs).
foreach ($k in @($hostKey, "$hostKey.pub")) {
    if (-not (Test-Path $k)) { continue }
    icacls $k /inheritance:r 2>$null | Out-Null
    # ssh-keygen writes an explicit ACE for the creating admin on the private key.
    # /inheritance:r does not remove explicit ACEs, so replace the DACL wholesale with
    # SYSTEM + Administrators (both full), then hand ownership to SYSTEM.
    $sidSystem = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-18'
    $sidAdmins = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-544'
    $fs = New-Object System.Security.AccessControl.FileSecurity
    $fs.SetAccessRuleProtection($true, $false)
    $fs.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidSystem, 'FullControl', 'Allow')))
    $fs.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidAdmins, 'FullControl', 'Allow')))
    Set-Acl -Path $k -AclObject $fs
    icacls $k /setowner 'NT AUTHORITY\SYSTEM' 2>$null | Out-Null
}
$hkAcl = Get-Acl $hostKey
$badAces = @($hkAcl.Access | Where-Object { $_.IdentityReference.Value -notmatch 'SYSTEM|Administrators' })
if ($badAces.Count -gt 0 -or $hkAcl.Owner -notmatch 'SYSTEM|Administrators') {
    Die ("host key ACL not strict: owner=$($hkAcl.Owner); bad ACEs=" + (($badAces | ForEach-Object { $_.IdentityReference.Value }) -join ','))
}
Say "host key owner $($hkAcl.Owner); ACL SYSTEM/Administrators only"

# ---------- 3. Wrapper + authorized_keys + ACLs ----------
Step 'Confined wrapper and authorized key'
$src = Join-Path $PSScriptRoot 'hermes-shell.ps1'
if (-not (Test-Path $src)) { Die "hermes-shell.ps1 not found next to this script ($PSScriptRoot)" }
Copy-Item -Path $src -Destination $wrapper -Force
Set-Content -Path $ak -Value $HermesPubKey -Encoding ASCII
Say "wrapper : $wrapper"
Say "key     : $(($HermesPubKey -split ' ')[2])"

$adminGrp = 'BUILTIN\Administrators'
icacls $root /inheritance:r | Out-Null
icacls $root /grant:r 'SYSTEM:(OI)(CI)F' "${adminGrp}:(OI)(CI)F" | Out-Null
foreach ($f in @($wrapper, $ak)) {
    icacls $f /inheritance:r | Out-Null
    icacls $f /grant:r 'SYSTEM:F' "${adminGrp}:F" | Out-Null
}
Say 'ACLs: SYSTEM/Administrators full (hermes grant applied after account creation)'

# ---------- 4. sshd_config ----------
Step 'sshd_config (hardened)'
$configText = @'
# Managed by hermes-remote-access - 10-deploy-monitor.ps1 regenerates this file.
# Do not edit by hand; change the template in 10-deploy-monitor.ps1 and re-run it.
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
    ForceCommand C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\ProgramData\hermes\hermes-shell.ps1
Match all
'@

if (Test-Path $cfg) { Copy-Item $cfg "$cfg.bak-$stamp" -Force; Say "backup: $cfg.bak-$stamp" }
$newCfg = "$cfg.new"
Set-Content -Path $newCfg -Value $configText -Encoding ASCII
& $sshdExe -t -f $newCfg
if ($LASTEXITCODE -ne 0) { Die "sshd config validation failed; existing config untouched (new file kept at $newCfg)" }
Move-Item -Force $newCfg $cfg
Say 'config validated and installed'

# ---------- 4b. OpenSSH data ACLs (Win32-OpenSSH 9.4+ strict startup checks) ----------
# Known issue: sshd aborts at service start (SCM 1067 / event 7034) with no logs when
# C:\ProgramData\ssh or its logs subfolder grants write to a non-SYSTEM/Administrators
# principal, or when logs was created from an interactive admin session. Repaired here
# to Microsoft's documented layout: SYSTEM/Administrators full, Authenticated Users RX.
Step 'OpenSSH data ACLs (strict startup checks)'
$logsDir = Join-Path $sshdDir 'logs'
Say 'current ACLs (evidence):'
(icacls $sshdDir) | ForEach-Object { Say "  $_" }
if (Test-Path $logsDir) { (icacls $logsDir) | ForEach-Object { Say "  $_" } }
if (Test-Path $logsDir) { Remove-Item -Recurse -Force $logsDir; Say 'removed logs dir (recreated under strict ACLs)' }
New-Item -ItemType Directory -Force -Path $logsDir | Out-Null
foreach ($d in @($sshdDir, $logsDir)) {
    icacls $d /reset | Out-Null
    icacls $d /inheritance:r | Out-Null
    icacls $d /grant:r 'SYSTEM:(OI)(CI)F' "${adminGrp}:(OI)(CI)F" 'NT AUTHORITY\Authenticated Users:(OI)(CI)RX' | Out-Null
}
$sshFiles = @($cfg)
foreach ($f in $sshFiles) {
    if (-not (Test-Path $f)) { continue }
    icacls $f /reset 2>$null | Out-Null
    icacls $f /inheritance:r 2>$null | Out-Null
    icacls $f /grant:r 'SYSTEM:F' "${adminGrp}:F" 2>$null | Out-Null
    icacls $f /setowner 'NT AUTHORITY\SYSTEM' 2>$null | Out-Null
}
Say 'ACLs pinned: ssh/ + logs/ SYSTEM/Administrators full, Authenticated Users RX'

# ---------- 5. Firewall (before sshd starts listening) ----------
Step 'Firewall'
$stock = Get-NetFirewallRule -DisplayName '*OpenSSH*' -ErrorAction SilentlyContinue |
    Where-Object { $_.Direction -eq 'Inbound' }
if ($stock) {
    $stock | Disable-NetFirewallRule | Out-Null
    Say "disabled $((@($stock)).Count) stock OpenSSH inbound rule(s)"
}
Remove-NetFirewallRule -DisplayName 'Hermes SSH (Hermes client only)' -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName 'Hermes SSH (Hermes client only)' -Direction Inbound -Action Allow `
    -Protocol TCP -LocalPort 22 -RemoteAddress $HermesClientIp -Profile Any | Out-Null
Say "inbound 22/tcp allowed only from $HermesClientIp"

# ---------- 6. sshd service ----------
Step 'sshd service'
Set-Service -Name sshd -StartupType Automatic
if ((Get-Service sshd).Status -ne 'Running') { Start-Service sshd } else { Restart-Service sshd }
$listen = $null
for ($i = 0; $i -lt 10; $i++) {
    Start-Sleep -Milliseconds 500
    $listen = Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue
    if ($listen) { break }
}
if (-not $listen) {
    Die 'sshd is not listening on 22; check Event Viewer > Applications and Services Logs > OpenSSH > Operational'
}
Say "sshd running, listening on $((@($listen.LocalAddress | Sort-Object -Unique)) -join ', '):22"

# ---------- 7. Confined account LAST ----------
Step 'Confined account'
$user = Get-LocalUser -Name hermes -ErrorAction SilentlyContinue
if (-not $user) {
    $pw  = [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N') + '!Aa1'
    $sec = ConvertTo-SecureString $pw -AsPlainText -Force
    New-LocalUser -Name hermes -Password $sec -PasswordNeverExpires -AccountNeverExpires `
        -Description 'Hermes confined monitor account (key-only)' | Out-Null
    Say 'created local user hermes (random password discarded; key-only)'
} else {
    if (-not $user.Enabled) { Enable-LocalUser -Name hermes }
    Say 'local user hermes already exists'
}
$hermesSid = (Get-LocalUser -Name hermes).SID.Value

$admins = Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue
if ($admins | Where-Object { $_.SID.Value -eq $hermesSid }) {
    Remove-LocalGroupMember -SID 'S-1-5-32-544' -Member hermes
    Say 'removed hermes from Administrators (unexpected membership)'
}
foreach ($pair in @(@('S-1-5-32-573', 'Event Log Readers'), @('S-1-5-32-558', 'Performance Monitor Users'))) {
    $sid   = $pair[0]
    $label = $pair[1]
    $members = Get-LocalGroupMember -SID $sid -ErrorAction SilentlyContinue
    if (-not ($members | Where-Object { $_.SID.Value -eq $hermesSid })) {
        Add-LocalGroupMember -SID $sid -Member hermes
        Say "added hermes to '$label'"
    } else {
        Say "already in '$label'"
    }
}
# WMI/COM are unusable from a Windows network logon regardless (see wrapper header),
# so Distributed COM Users is not needed; remove it if a previous attempt added it.
$dcom = Get-LocalGroupMember -SID 'S-1-5-32-562' -ErrorAction SilentlyContinue
if ($dcom | Where-Object { $_.SID.Value -eq $hermesSid }) {
    Remove-LocalGroupMember -SID 'S-1-5-32-562' -Member hermes
    Say 'removed hermes from Distributed COM Users (not required)'
}

# The account exists now, so the hermes ACE can be resolved. Until this point
# (and this is deliberate) hermes cannot read the wrapper or the authorized key,
# so even if the account somehow existed it could not log in.
icacls $root /grant 'hermes:(OI)(CI)RX' | Out-Null
foreach ($f in @($wrapper, $ak)) {
    icacls $f /grant 'hermes:RX' | Out-Null
    icacls $f /setowner 'hermes' | Out-Null
}
Say 'ACLs: hermes read+execute on wrapper/authorized_keys (owner hermes)'

# ---------- 8. Summary ----------
Step 'Summary'
$svc  = Get-Service sshd
$fw   = Get-NetFirewallRule -DisplayName 'Hermes SSH (Hermes client only)'
$fwAddr = (@((Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $fw).RemoteAddress)) -join ','
$hostFp = (& $keygen -lf $hostKey) -join ''
$keyFp  = (& $keygen -lf $ak) -join ''
Say "service      : $($svc.Status) / $($svc.StartType)"
Say "host key     : $hostFp"
Say "deployed key : $keyFp"
Say "firewall     : enabled=$([string]$fw.Enabled) remote=$fwAddr"
Say "config       : $cfg"
Say "wrapper      : $wrapper"
Write-Host ''
Write-Host 'Next: run 20-verify.ps1 elevated, then verify from the Hermes host.' -ForegroundColor Green
Stop-Transcript | Out-Null
