# 00-discover.ps1 - read-only inventory for Hermes access design.
# Run in an ELEVATED PowerShell inside the Windows VM. Changes nothing.
$ErrorActionPreference = 'SilentlyContinue'

"=== OS ==="
$os = Get-CimInstance Win32_OperatingSystem
"Caption : $($os.Caption)"
"Version : $($os.Version)   Build: $($os.BuildNumber)"
"CSName  : $env:COMPUTERNAME"
"Arch    : $($os.OSArchitecture)"
""
"=== Pending reboot markers ==="
$cbs = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
foreach ($p in @("$cbs\RebootPending", "$cbs\RebootInProgress", "$cbs\PackagesPending",
                 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')) {
    "  {0} : {1}" -f (Split-Path $p -Leaf), (Test-Path $p)
}
$sm = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue
$pfro = [bool]($sm -and ($sm.PendingFileRenameOperations -or $sm.PendingFileRenameOperations2))
"  PendingFileRenameOperations : $pfro"
""

"=== OpenSSH Server capability ==="
Get-WindowsCapability -Online -Name 'OpenSSH.Server*' |
    Select-Object Name, State | Format-List
"sshd service:"
Get-Service sshd | Select-Object Name, Status, StartType | Format-List
Get-Command sshd.exe | Select-Object Source | Format-List
""

"=== Admin group members ==="
Get-LocalGroupMember -SID S-1-5-32-544 |
    Select-Object Name, ObjectClass | Format-Table -AutoSize
"Local users:"
Get-LocalUser | Select-Object Name, Enabled, LastLogon |
    Format-Table -AutoSize
"hermes user present?"
Get-LocalUser -Name hermes | Select-Object Name, Enabled, Description | Format-List
""

"=== Network ==="
Get-NetIPConfiguration |
    Select-Object InterfaceAlias, @{n = 'IPv4'; e = { $_.IPv4Address.IPAddress } },
        @{n = 'GW'; e = { $_.IPv4DefaultGateway.NextHop } } | Format-Table -AutoSize
Get-NetConnectionProfile | Select-Object Name, InterfaceAlias, NetworkCategory |
    Format-Table -AutoSize
""

"=== Firewall rules mentioning OpenSSH/SSH ==="
Get-NetFirewallRule -DisplayName '*OpenSSH*' |
    Select-Object DisplayName, Enabled, Direction, Action, Profile |
    Format-Table -AutoSize
"Firewall profiles:"
Get-NetFirewallProfile | Select-Object Name, Enabled, DefaultInboundAction |
    Format-Table -AutoSize
""

"=== Existing sshd_config (first 40 lines) ==="
$cfg = "$env:ProgramData\ssh\sshd_config"
if (Test-Path $cfg) { Get-Content $cfg -TotalCount 40 } else { "no sshd_config yet" }
""

"=== Uptime ==="
"LastBootUpTime: $($os.LastBootUpTime)"
"Now           : $(Get-Date)"
