#Requires -RunAsAdministrator
<#
20-verify.ps1 - on-host verification for the Hermes Windows monitor access.
Read-only: asserts deployed state and exercises the wrapper's allow/deny logic.
The wrapper runs here as the current ADMIN, so this proves the allowlist branch,
not the confinement; real confinement is proven by the external SSH sweep from
the Hermes host (tests/windows_verify.sh).

Exit 0 = all checks passed, 1 = failures.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [string]$ExpectedHostname,
    [Parameter(Mandatory=$true)]
    [string]$HermesClientIp
)
$ErrorActionPreference = 'Continue'
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
    if ($ok) { Write-Host ("PASS  {0}  {1}" -f $name, $detail) -ForegroundColor Green }
    else { Write-Host ("FAIL  {0}  {1}" -f $name, $detail) -ForegroundColor Red; $script:fail++ }
}

$root     = 'C:\ProgramData\hermes'
$wrapper  = Join-Path $root 'hermes-shell.ps1'
$ak       = Join-Path $root 'authorized_keys'
$sshdExe  = Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'
$cfg      = Join-Path $env:ProgramData 'ssh\sshd_config'
$hostKey  = Join-Path $env:ProgramData 'ssh\ssh_host_ed25519_key'

Check "hostname $ExpectedHostname" ($env:COMPUTERNAME -ieq $ExpectedHostname) $env:COMPUTERNAME

$u = Get-LocalUser -Name hermes -ErrorAction SilentlyContinue
Check 'user hermes exists' ($null -ne $u) ''
if ($u) {
    Check 'user enabled' $u.Enabled ''
    $sid = $u.SID.Value
    $admins = Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue
    Check 'NOT in Administrators' (-not ($admins | Where-Object { $_.SID.Value -eq $sid })) ''
    foreach ($pair in @(@('S-1-5-32-573', 'Event Log Readers'), @('S-1-5-32-558', 'Performance Monitor Users'))) {
        $m = Get-LocalGroupMember -SID $pair[0] -ErrorAction SilentlyContinue
        Check "in $($pair[1])" ([bool]($m | Where-Object { $_.SID.Value -eq $sid })) ''
    }
}

$svc = Get-Service sshd -ErrorAction SilentlyContinue
Check 'sshd running' ($null -ne $svc -and $svc.Status -eq 'Running') "$($svc.Status)/$($svc.StartType)"
Check 'sshd automatic' ($null -ne $svc -and $svc.StartType -eq 'Automatic') ''

if (Test-Path $sshdExe) {
    try {
        $eff = (& $sshdExe -T 2>&1) -join "`n"
        Check 'effective: password auth off' ($eff -match '(?m)^passwordauthentication no') ''
        Check 'effective: pubkey on'          ($eff -match '(?m)^pubkeyauthentication yes') ''
        Check 'effective: allowusers hermes'  ($eff -match '(?m)^allowusers hermes') ''
        Check 'effective: tcp forwarding off' ($eff -match '(?m)^allowtcpforwarding no') ''
    } catch {
        Check 'sshd -T parse' $false $_.Exception.Message
    }
    # ForceCommand lives inside Match User, which plain `sshd -T` does not expand.
    $cfgText = if (Test-Path $cfg) { Get-Content -Raw $cfg } else { '' }
    Check 'forcecommand configured' ($cfgText -match '(?m)^\s*ForceCommand .*hermes-shell\.ps1') ''
} else {
    Check 'sshd.exe present' $false $sshdExe
}

Check 'wrapper present' (Test-Path $wrapper) ''
if (Test-Path $hostKey) {
    $hk = Get-Acl -Path $hostKey
    Check 'host key owner SYSTEM/Admins' ($hk.Owner -match 'SYSTEM|Administrators') $hk.Owner
} else {
    Check 'host key present' $false $hostKey
}
try { $null = [scriptblock]::Create((Get-Content -Raw $wrapper)); Check 'wrapper parses' $true '' }
catch { Check 'wrapper parses' $false $_.Exception.Message }

if (Test-Path $ak) {
    $aclObj = Get-Acl -Path $ak
    $badAce = $aclObj.Access | Where-Object { $_.IdentityReference.Value -match '(^|\\)(Users|Everyone|Authenticated Users)$' }
    Check 'authorized_keys ACL hermetic' (-not $badAce) ((@($badAce | ForEach-Object { $_.IdentityReference.Value })) -join ',')
    Check 'authorized_keys owner hermes' ($aclObj.Owner -match '\\hermes$') $aclObj.Owner
} else {
    Check 'authorized_keys present' $false $ak
}

$rule = Get-NetFirewallRule -DisplayName 'Hermes SSH (Hermes client only)' -ErrorAction SilentlyContinue
Check 'firewall rule present' ($null -ne $rule) ''
if ($rule) {
    Check 'firewall rule enabled' ([string]$rule.Enabled -eq 'True') ''
    $addr = (Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $rule).RemoteAddress
    Check 'firewall source pinned' (@($addr) -contains $HermesClientIp) ((@($addr)) -join ',')
}
$stockOn = Get-NetFirewallRule -DisplayName '*OpenSSH*' -ErrorAction SilentlyContinue |
    Where-Object { $_.Direction -eq 'Inbound' -and [string]$_.Enabled -eq 'True' } |
    Select-Object -ExpandProperty DisplayName
Check 'no stock OpenSSH inbound rule enabled' (-not $stockOn) ((@($stockOn)) -join ',')

$env:SSH_ORIGINAL_COMMAND = 'identity'
$out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $wrapper 2>&1
Check 'wrapper allows identity' ($LASTEXITCODE -eq 0 -and (($out -join ' ') -match ([regex]::Escape($ExpectedHostname)))) ((@($out)) -join ' ')
$env:SSH_ORIGINAL_COMMAND = 'definitely-not-allowed'
$out2 = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $wrapper 2>&1
Check 'wrapper denies unknown' ($LASTEXITCODE -eq 3 -and (($out2 -join ' ') -match 'DENIED')) ''
Remove-Item Env:\SSH_ORIGINAL_COMMAND -ErrorAction SilentlyContinue

Write-Host ''
if ($fail -eq 0) {
    Write-Host 'RESULT: all checks passed' -ForegroundColor Green
    exit 0
}
Write-Host "RESULT: $fail check(s) failed" -ForegroundColor Red
exit 1
