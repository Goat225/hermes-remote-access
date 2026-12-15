# hermes-shell.ps1 - Hermes confined command shell (Windows 11, MONITOR tier)
#
# Installed by 10-deploy-monitor.ps1 to C:\ProgramData\hermes\hermes-shell.ps1 and
# invoked by sshd ForceCommand (see sshd_config Match User hermes).
#
# Reads SSH_ORIGINAL_COMMAND and executes ONLY an exact-match allowlist of
# read-only diagnostics. No Invoke-Expression, no parameter passthrough
# except a strictly validated event-log count (1-1000).
#
# DESIGN NOTE: Windows OpenSSH authenticates a local account with a NETWORK
# logon token (NT AUTHORITY\NETWORK, no INTERACTIVE). SCM and WMI default ACLs
# are written for interactive users, so Get-Service/Get-CimInstance fail with
# "Access denied" even for a plain standard account. This wrapper therefore
# uses registry reads, .NET APIs, and native tools (netstat/schtasks/netsh)
# instead of WMI/SCM/COM wherever possible. `selftest` reports which
# primitives are available under the live token.
#
# ACT variant: adds allowlisted service restarts + one writable config dir.
# Exit codes: 0 ok / help, 3 denied, 4 command error.

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

function Show-Table($InputObject) {
    ($InputObject | Format-Table -AutoSize | Out-String -Width 220).TrimEnd()
}

function Show-Help {
    @'
Hermes monitor shell - read-only diagnostics.
Commands (exact string; arguments only where shown):
  identity                              who am I / group membership
  sysinfo                               OS build, CPU, RAM, boot time
  uptime                                boot time and uptime
  disk                                  fixed-drive usage
  volumes                               all ready drives
  services                              service inventory (registry) + running state
  processes                             top 20 processes by CPU
  eventlog system|application|security <1-1000>
  events <log> <1-168>                  time-bounded summary (log = system/application/security)
  errors <log> <1-168>                  time-bounded Error/Critical + audit-failure list
  act list                              show ACT grants (services + config dir)
  act restart <service>                 restart an allowlisted service
  act config-list                       list files in the ACT config dir
  act config-read <key>                 read a config value
  act config-write <key> <value>        write a config value (key [a-z0-9-], .txt only)
  net                                   interfaces, IP config, network profiles
  net-listen                            listening TCP ports (netstat)
  perf                                  3-sample CPU/memory/disk counters
  updates                               Windows Update history (COM) or registry fallback
  hotfix                                installed KBs from the registry
  tasks                                 scheduled tasks (schtasks)
  firewall                              firewall profiles (netsh)
  selftest                              probe which APIs work under this token
'@
}

function Deny($cmd) {
    Write-Output "DENIED: '$cmd' is not in the Hermes allowlist"
    exit 3
}

function Get-ServiceStateMap {
    $running = @{}
    try {
        $rows = & tasklist.exe /svc /fo csv /nh 2>$null | ConvertFrom-Csv -Header 'Image', 'PID', 'Services'
        foreach ($r in $rows) {
            foreach ($s in (([string]$r.Services) -split ',')) {
                $name = $s.Trim()
                if ($name -and $name -ne 'N/A') { $running[$name] = $true }
            }
        }
    } catch { }
    return $running
}

function Get-KbList {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    Get-ItemProperty $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match 'KB\d{6,7}' } |
        Select-Object DisplayName, DisplayVersion, InstallDate
}

function Get-BootTime {
    # Kernel-General event 12 is logged at every boot and is readable under a
    # network logon. Fall back to EventLog 6005, then to Environment.TickCount
    # (int32; TickCount64 does NOT exist in Windows PowerShell 5.1/.NET Framework
    # and silently returns $null, which made uptime read as 0).
    try {
        $e = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 12; ProviderName = 'Microsoft-Windows-Kernel-General' } -MaxEvents 1 -ErrorAction Stop
        if ($e) { return $e.TimeCreated }
    } catch { }
    try {
        $e = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 6005 } -MaxEvents 1 -ErrorAction Stop
        if ($e) { return $e.TimeCreated }
    } catch { }
    try {
        $ms = [int64][Environment]::TickCount
        if ($ms -lt 0) { $ms += 4294967296 }
        return (Get-Date).AddMilliseconds(-$ms)
    } catch { }
    return $null
}

# ---- ACT tier grants (installed by 20-deploy-act.ps1) ----
$actServices = @('Spooler', 'BITS', 'W32Time')
$actConfig   = 'C:\ProgramData\hermes-act\config'

$cmd = ([string]$env:SSH_ORIGINAL_COMMAND).Trim()

if ([string]::IsNullOrWhiteSpace($cmd)) {
    Show-Help
    exit 0
}

try {
    # eventlog is the only command with arguments: strictly bounded.
    if ($cmd -match '^eventlog (system|application|security) ([0-9]{1,4})$') {
        $log = $Matches[1]
        $n = [int]$Matches[2]
        if ($n -lt 1 -or $n -gt 1000) { Deny $cmd }
        $events = Get-WinEvent -LogName $log -MaxEvents $n -ErrorAction Stop
        Write-Output (Show-Table ($events | Select-Object TimeCreated, Id, LevelDisplayName, ProviderName,
            @{ n = 'Message'; e = { (($_.Message -split "\r?\n")[0]) } }))
        exit 0
    }
    elseif ($cmd -match '^(events|errors) (system|application|security) ([0-9]{1,3})$') {
        # Time-bounded queries: no 1,000-event cap. StartTime filtering returns the
        # whole window; `events` summarizes, `errors` lists Error/Critical rows.
        # Security audit failures are Level=Information, so detect them via the
        # StandardEventKeywords.AuditFailure flag (0x0010000000000000) instead.
        $mode  = $Matches[1]
        $log   = $Matches[2]
        $hours = [int]$Matches[3]
        if ($hours -lt 1 -or $hours -gt 168) { Deny $cmd }
        $start = (Get-Date).AddHours(-$hours)
        if ($log -eq 'security') {
            # Security is too large to enumerate for a 48h window (a StartTime pull
            # ran >300s). Query only failure IDs + Level=Error, server-side.
            $failIds = 4625, 4771, 4772, 4776, 4740, 1102, 4719
            $fails = @()
            try { $fails = @(Get-WinEvent -FilterHashtable @{ LogName = 'security'; StartTime = $start; Id = $failIds } -ErrorAction Stop) } catch { }
            $lvlErr = @()
            try { $lvlErr = @(Get-WinEvent -FilterHashtable @{ LogName = 'security'; StartTime = $start; Level = 2 } -ErrorAction Stop) } catch { }
            $counts = $fails | Group-Object Id | Sort-Object { [int]$_.Name }
            if ($mode -eq 'events') {
                Write-Output 'Log      : security'
                Write-Output ("Window   : last {0}h (since {1:MM/dd HH:mm})" -f $hours, $start)
                if ($counts) { Write-Output ("Failures : " + (($counts | ForEach-Object { "$($_.Name)x$($_.Count)" }) -join ', ') + " (total $($fails.Count))") }
                else { Write-Output 'Failures : none of 4625/4771/4772/4776/4740/1102/4719' }
                Write-Output "Errors   : $($lvlErr.Count) (Level=Error)"
                Write-Output 'Note     : full Security volume not enumerated; failure IDs only'
                exit 0
            }
            Write-Output "Log=security window=${hours}h failures=$($fails.Count) level_errors=$($lvlErr.Count)"
            if ($fails.Count -eq 0 -and $lvlErr.Count -eq 0) { Write-Output 'No audit failures or Level=Error events in window'; exit 0 }
            $rows = @($fails + $lvlErr) | Sort-Object TimeCreated -Descending | Select-Object -First 300 | Select-Object TimeCreated, Id,
                @{ n = 'Level'; e = { $l = [string]$_.LevelDisplayName; if ($l -eq 'Error' -or $l -eq 'Critical') { $l } else { 'AuditFailure' } } },
                ProviderName,
                @{ n = 'Message'; e = { (($_.Message -split "\r?\n")[0]) } }
            Write-Output (Show-Table $rows)
            if (($fails.Count + $lvlErr.Count) -gt 300) { Write-Output '(showing newest 300)' }
            exit 0
        }
        $all   = @(Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $start } -ErrorAction Stop)
        $total = $all.Count
        if ($total -eq 0) { Write-Output "No events in $log for the last ${hours}h"; exit 0 }
        $af = [int64][System.Diagnostics.Eventing.Reader.StandardEventKeywords]::AuditFailure
        $isErr = {
            param($e)
            $lvl = [string]$e.LevelDisplayName
            if ($lvl -eq 'Error' -or $lvl -eq 'Critical') { return $true }
            try { return ((([int64]$e.Keywords) -band $af) -ne 0) } catch { return $false }
        }
        $errs  = @($all | Where-Object { & $isErr $_ })
        $warns = @($all | Where-Object { [string]$_.LevelDisplayName -eq 'Warning' }).Count
        if ($mode -eq 'events') {
            $levels = $all | Group-Object { $l = [string]$_.LevelDisplayName; if ($l) { $l } else { 'Unknown' } } |
                Sort-Object Count -Descending
            Write-Output "Log      : $log"
            Write-Output ("Window   : last {0}h (since {1:MM/dd HH:mm})" -f $hours, $start)
            Write-Output "Total    : $total"
            Write-Output ("Levels   : " + (($levels | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '))
            if ($log -eq 'security') { Write-Output "AuditFail: $($errs.Count)" }
            $top = $all | Group-Object Id | Sort-Object Count -Descending | Select-Object -First 10
            Write-Output ("Top IDs  : " + (($top | ForEach-Object { "$($_.Name)x$($_.Count)" }) -join ', '))
            Write-Output ("Span     : {0:MM/dd HH:mm} -> {1:MM/dd HH:mm}" -f $all[-1].TimeCreated, $all[0].TimeCreated)
            exit 0
        }
        Write-Output "Log=$log window=${hours}h total=$total errors=$($errs.Count) warnings=$warns"
        if ($errs.Count -eq 0) { Write-Output 'No Error/Critical (or audit-failure) events in window'; exit 0 }
        $rows = $errs | Select-Object -First 300 | Select-Object TimeCreated, Id,
            @{ n = 'Level'; e = { $l = [string]$_.LevelDisplayName; if ($l -eq 'Error' -or $l -eq 'Critical') { $l } else { 'AuditFailure' } } },
            ProviderName,
            @{ n = 'Message'; e = { (($_.Message -split "\r?\n")[0]) } }
        Write-Output (Show-Table $rows)
        if ($errs.Count -gt 300) { Write-Output "(showing newest 300 of $($errs.Count); narrow the window for the rest)" }
        exit 0
    }
    elseif ($cmd -eq 'help') { Show-Help; exit 0 }
    elseif ($cmd -eq 'identity') {
        $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        Write-Output "User   : $($id.Name)"
        Write-Output 'Groups :'
        $id.Groups | ForEach-Object {
            try { $_.Translate([System.Security.Principal.NTAccount]).Value } catch { }
        } | Sort-Object | ForEach-Object { Write-Output "  $_" }
        exit 0
    }
    elseif ($cmd -eq 'sysinfo') {
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $cpu = Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction SilentlyContinue
        $boot = Get-BootTime
        $osName = [string]$cv.ProductName
        if ([int]$cv.CurrentBuild -ge 22000) { $osName = $osName -replace 'Windows 10', 'Windows 11' }
        Write-Output "Host      : $env:COMPUTERNAME"
        Write-Output "OS        : $osName $($cv.DisplayVersion) (build $($cv.CurrentBuild).$($cv.UBR))"
        if ($cv.InstallDate) {
            try { Write-Output "Installed : $([DateTimeOffset]::FromUnixTimeSeconds([int64]$cv.InstallDate).LocalDateTime)" } catch { }
        }
        Write-Output "Boot      : $(if ($boot) { $boot } else { 'unknown' })"
        if ($cpu) { Write-Output "CPU       : $($cpu.ProcessorNameString)" }
        Write-Output "Cores     : $([Environment]::ProcessorCount)"
        $ram = $null
        try {
            Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
            $ci = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
            $ram = $ci.TotalPhysicalMemory
        } catch { }
        if ($ram) { Write-Output ("RAM       : {0:N1} GiB" -f ($ram / 1GB)) }
        else { Write-Output 'RAM       : unavailable under this token' }
        exit 0
    }
    elseif ($cmd -eq 'uptime') {
        $boot = Get-BootTime
        if (-not $boot) { Write-Output 'Boot time unavailable under this token'; exit 4 }
        $up = (Get-Date) - $boot
        Write-Output "Booted : $boot"
        Write-Output ("Uptime : {0}d {1}h {2}m" -f $up.Days, $up.Hours, $up.Minutes)
        exit 0
    }
    elseif ($cmd -eq 'disk') {
        $rows = [System.IO.DriveInfo]::GetDrives() |
            Where-Object { $_.IsReady -and $_.DriveType -eq [System.IO.DriveType]::Fixed } |
            ForEach-Object {
                $label = ''
                try { $label = $_.VolumeLabel } catch { }
                [pscustomobject]@{
                    Drive = $_.Name; Label = $label; Format = $_.DriveFormat
                    SizeGB = [math]::Round($_.TotalSize / 1GB, 1)
                    FreeGB = [math]::Round($_.AvailableFreeSpace / 1GB, 1)
                    FreePct = if ($_.TotalSize -gt 0) { [math]::Round(100 * $_.AvailableFreeSpace / $_.TotalSize, 1) } else { 0 }
                }
            }
        Write-Output (Show-Table $rows)
        exit 0
    }
    elseif ($cmd -eq 'volumes') {
        $rows = [System.IO.DriveInfo]::GetDrives() |
            Where-Object { $_.IsReady } |
            ForEach-Object {
                $label = ''
                try { $label = $_.VolumeLabel } catch { }
                [pscustomobject]@{
                    Drive = $_.Name; Label = $label; Format = $_.DriveFormat; Type = [string]$_.DriveType
                    SizeGB = [math]::Round($_.TotalSize / 1GB, 1)
                    FreeGB = [math]::Round($_.AvailableFreeSpace / 1GB, 1)
                }
            }
        Write-Output (Show-Table ($rows | Sort-Object Drive))
        exit 0
    }
    elseif ($cmd -eq 'services') {
        $running = Get-ServiceStateMap
        $rows = Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' | ForEach-Object {
            $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            $type = 0
            [void][int]::TryParse([string]$p.Type, [ref]$type)
            if (($type -band 0x30) -eq 0) { return }   # skip kernel/file-system drivers
            $start = switch ([int]$p.Start) {
                0 { 'Boot' } 1 { 'System' } 2 { 'Auto' } 3 { 'Manual' } 4 { 'Disabled' }
                default { [string]$p.Start }
            }
            [pscustomobject]@{
                Name    = $_.PSChildName
                Start   = $start
                State   = if ($running.ContainsKey($_.PSChildName)) { 'Running' } else { '' }
                Display = [string]$p.DisplayName
            }
        }
        Write-Output (Show-Table ($rows | Sort-Object Start, Name))
        exit 0
    }
    elseif ($cmd -eq 'processes') {
        Write-Output (Show-Table (Get-Process | Sort-Object CPU -Descending | Select-Object -First 20 Name, Id,
            @{ n = 'CPU_s'; e = { [math]::Round($_.CPU, 0) } },
            @{ n = 'WS_MB'; e = { [math]::Round($_.WorkingSet64 / 1MB, 0) } }))
        exit 0
    }
    elseif ($cmd -eq 'net') {
        $rows = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            Where-Object { $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -ne 'Loopback' } |
            ForEach-Object {
                $props = $_.GetIPProperties()
                $v4 = @($props.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } |
                    ForEach-Object { "$($_.Address)/$($_.PrefixLength)" })
                $gw = @($props.GatewayAddresses | ForEach-Object { $_.Address.ToString() } | Where-Object { $_ -ne '0.0.0.0' })
                $dns = @($props.DnsAddresses | ForEach-Object { $_.ToString() })
                [pscustomobject]@{
                    Name = $_.Name; Type = [string]$_.NetworkInterfaceType
                    SpeedMbps = [math]::Round($_.Speed / 1MB, 0)
                    IPv4 = ($v4 -join ','); Gateway = ($gw -join ','); DNS = ($dns -join ',')
                }
            }
        Write-Output (Show-Table $rows)
        $profiles = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\NetworkList\Profiles' -ErrorAction SilentlyContinue |
            ForEach-Object { Get-ItemProperty $_.PSPath } |
            Select-Object ProfileName, Managed, @{ n = 'Category'; e = {
                switch ([int]$_.Category) { 0 { 'Public' } 1 { 'Private' } 2 { 'Domain' } default { $_.Category } } } }
        if ($profiles) { Write-Output (Show-Table $profiles) }
        exit 0
    }
    elseif ($cmd -eq 'net-listen') {
        $procs = @{}
        Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $procs[$_.Id] = $_.ProcessName }
        $rows = & netstat.exe -ano 2>$null | Select-String 'LISTENING' | ForEach-Object {
            $parts = ($_.Line.Trim() -split '\s+')
            if ($parts.Count -ge 5) {
                $procId = [int]$parts[4]
                [pscustomobject]@{
                    Proto = $parts[0]; Local = $parts[1]; PID = $procId
                    Process = if ($procs.ContainsKey($procId)) { $procs[$procId] } else { '' }
                }
            }
        }
        Write-Output (Show-Table ($rows | Sort-Object Local))
        exit 0
    }
    elseif ($cmd -eq 'perf') {
        $samples = Get-Counter -Counter '\Processor(_Total)\% Processor Time', '\Memory\Available MBytes',
            '\LogicalDisk(_Total)\% Disk Time', '\System\Processor Queue Length' -SampleInterval 1 -MaxSamples 3 -ErrorAction Stop
        foreach ($s in $samples) {
            Write-Output ('--- {0:HH:mm:ss}' -f $s.Timestamp)
            foreach ($c in $s.CounterSamples) {
                Write-Output ('{0} = {1:N2}' -f $c.Path, $c.CookedValue)
            }
        }
        exit 0
    }
    elseif ($cmd -eq 'updates') {
        try {
            $session = New-Object -ComObject Microsoft.Update.Session
            $searcher = $session.CreateUpdateSearcher()
            $total = $searcher.GetTotalHistoryCount()
            $take = [Math]::Min($total, 30)
            Write-Output "Windows Update history: $total entries, showing $take"
            Write-Output (Show-Table ($searcher.QueryHistory(0, $take) | Select-Object Date,
                @{ n = 'Result'; e = { switch ($_.ResultCode) { 2 { 'Succeeded' } 3 { 'SucceededWithErrors' } 4 { 'Failed' } 5 { 'Aborted' } default { "Code$($_.ResultCode)" } } } },
                Title))
        } catch {
            Write-Output "Windows Update COM unavailable: $($_.Exception.Message)"
            Write-Output 'Installed KB updates from registry:'
            Write-Output (Show-Table (Get-KbList))
        }
        exit 0
    }
    elseif ($cmd -eq 'hotfix') {
        Write-Output (Show-Table (Get-KbList | Sort-Object DisplayName))
        exit 0
    }
    elseif ($cmd -eq 'tasks') {
        $out = & schtasks.exe /query /fo CSV /nh 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $out) { Write-Output 'schtasks query unavailable under this token'; exit 4 }
        $rows = $out | ConvertFrom-Csv -Header 'TaskName', 'NextRun', 'Status' | Select-Object -First 250
        Write-Output (Show-Table $rows)
        exit 0
    }
    elseif ($cmd -eq 'firewall') {
        $out = & netsh.exe advfirewall show allprofiles 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $out) { Write-Output 'netsh firewall query unavailable under this token'; exit 4 }
        $out
        exit 0
    }
    elseif ($cmd -eq 'selftest') {
        $tests = [ordered]@{
            'registry OS'   = { $v = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'; $n = [string]$v.ProductName; if ([int]$v.CurrentBuild -ge 22000) { $n = $n -replace 'Windows 10', 'Windows 11' }; $n }
            'drives'        = { ([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady } | Select-Object -First 1).Name }
            'netif'         = { ([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Select-Object -First 1).Name }
            'tasklist /svc' = { (& tasklist.exe /svc /fo csv /nh 2>$null | Select-Object -First 1) }
            'netstat'       = { (& netstat.exe -ano 2>$null | Select-Object -First 1) }
            'schtasks'      = { (& schtasks.exe /query /fo CSV /nh 2>$null | Select-Object -First 1) }
            'netsh fw'      = { (& netsh.exe advfirewall show allprofiles 2>$null | Select-Object -First 1) }
            'pdh counter'   = { (Get-Counter '\Memory\Available MBytes' -MaxSamples 1).CounterSamples[0].CookedValue }
            'boot time'     = { (Get-BootTime) }
            'update COM'    = { (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher().GetTotalHistoryCount() }
            'ComputerInfo'  = { Add-Type -AssemblyName Microsoft.VisualBasic; (New-Object Microsoft.VisualBasic.Devices.ComputerInfo).TotalPhysicalMemory }
        }
        foreach ($k in $tests.Keys) {
            try {
                $r = & $tests[$k]
                Write-Output ("PASS  {0,-14} {1}" -f $k, (([string]$r).Trim()))
            } catch {
                Write-Output ("FAIL  {0,-14} {1}" -f $k, $_.Exception.Message)
            }
        }
        exit 0
    }
    elseif ($cmd -eq 'act list') {
        Write-Output "ACT services : $($actServices -join ', ')"
        Write-Output "ACT config   : $actConfig"
        exit 0
    }
    elseif ($cmd -match '^act restart ([A-Za-z0-9_.-]+)$') {
        $svc = $Matches[1]
        if ($actServices -notcontains $svc) { Deny $cmd }
        $q = & sc.exe query $svc 2>&1
        if ($LASTEXITCODE -ne 0) { Write-Output "ERROR: service '$svc' not queryable"; exit 4 }
        $state = (($q | Select-String 'STATE') -join ' ').Trim()
        Write-Output "before : $state"
        if ($state -notmatch 'STOPPED') {
            & sc.exe stop $svc | Out-Null
            $rc = $LASTEXITCODE
            if ($rc -ne 0 -and $rc -ne 1062) { Write-Output "ERROR: sc stop returned $rc"; exit 4 }
            $done = $false
            for ($i = 0; $i -lt 20; $i++) {
                Start-Sleep -Milliseconds 500
                $s = ((& sc.exe query $svc 2>&1 | Select-String 'STATE') -join ' ')
                if ($s -match 'STOPPED') { $done = $true; break }
            }
            if (-not $done) { Write-Output "ERROR: '$svc' did not reach STOPPED"; exit 4 }
            Write-Output 'stopped'
        } else { Write-Output 'already stopped; starting' }
        & sc.exe start $svc | Out-Null
        $rc = $LASTEXITCODE
        if ($rc -ne 0 -and $rc -ne 1056) { Write-Output "ERROR: sc start returned $rc"; exit 4 }
        $done = $false
        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Milliseconds 500
            $s = ((& sc.exe query $svc 2>&1 | Select-String 'STATE') -join ' ')
            if ($s -match 'RUNNING') { $done = $true; break }
        }
        if (-not $done) { Write-Output "ERROR: '$svc' did not reach RUNNING"; exit 4 }
        Write-Output "after  : $(((& sc.exe query $svc 2>&1 | Select-String 'STATE') -join ' ').Trim())"
        exit 0
    }
    elseif ($cmd -eq 'act config-list') {
        if (-not (Test-Path $actConfig)) { Write-Output 'ACT config dir missing (run 20-deploy-act.ps1)'; exit 4 }
        Write-Output (Show-Table (Get-ChildItem $actConfig -File | Select-Object Name, Length, LastWriteTime))
        exit 0
    }
    elseif ($cmd -match '^act config-read ([a-z0-9-]{1,32})$') {
        $key = $Matches[1]
        $p = Join-Path $actConfig "$key.txt"
        if (-not (Test-Path $p)) { Write-Output "No such key: $key"; exit 4 }
        Get-Content $p -Raw
        exit 0
    }
    elseif ($cmd -match '^act config-write ([a-z0-9-]{1,32}) ([A-Za-z0-9 ._-]{0,200})$') {
        $key = $Matches[1]
        $val = $Matches[2]
        if (-not (Test-Path $actConfig)) { Write-Output 'ACT config dir missing (run 20-deploy-act.ps1)'; exit 4 }
        $p = Join-Path $actConfig "$key.txt"
        Set-Content -Path $p -Value $val -Encoding ASCII
        Write-Output "wrote $p ($($val.Length) chars)"
        exit 0
    }
    else {
        Deny $cmd
    }
}
catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    exit 4
}
