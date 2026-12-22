if (-not ('SilentUpdateNative.InputProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace SilentUpdateNative {
    public static class InputProbe {
        [StructLayout(LayoutKind.Sequential)]
        private struct LASTINPUTINFO {
            public uint cbSize;
            public uint dwTime;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

        [DllImport("kernel32.dll")]
        private static extern uint GetTickCount();

        public static bool TryGetIdleMilliseconds(out uint idleMilliseconds) {
            LASTINPUTINFO info = new LASTINPUTINFO();
            info.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
            if (!GetLastInputInfo(ref info)) {
                idleMilliseconds = 0;
                return false;
            }
            uint now = GetTickCount();
            idleMilliseconds = unchecked(now - info.dwTime);
            return true;
        }
    }
}
'@
}

function Get-SUIdleSeconds {
    [uint32]$milliseconds = 0
    try {
        if (-not [SilentUpdateNative.InputProbe]::TryGetIdleMilliseconds([ref]$milliseconds)) {
            return $null
        }
        return [math]::Round(([double]$milliseconds / 1000.0), 2)
    }
    catch {
        return $null
    }
}

function Get-SUPowerStatus {
    try {
        $batteries = @(Get-CimInstance -Namespace 'root/wmi' -ClassName 'BatteryStatus' -ErrorAction Stop)
        if ($batteries.Count -eq 0) {
            return [pscustomobject]@{ Ok = $true; OnAcPower = $true; Source = 'no-battery' }
        }
        $onAc = $true
        foreach ($battery in $batteries) {
            if ($battery.PowerOnline -eq $false -or $battery.Discharging -eq $true) {
                $onAc = $false
                break
            }
        }
        return [pscustomobject]@{ Ok = $true; OnAcPower = $onAc; Source = 'root/wmi:BatteryStatus' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; OnAcPower = $null; Source = 'root/wmi:BatteryStatus' }
    }
}

function Get-SUAvailableMemoryMB {
    try {
        $memory = Get-CimInstance -ClassName 'Win32_PerfFormattedData_PerfOS_Memory' -ErrorAction Stop
        return [double]$memory.AvailableMBytes
    }
    catch {
        try {
            $os = Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop
            return [double]$os.FreePhysicalMemory / 1024.0
        }
        catch {
            return $null
        }
    }
}

function Read-SUResourceCounterSample {
    param(
        [switch]$ReadCpu,
        [switch]$ReadDisk
    )
    if (-not $ReadCpu -and -not $ReadDisk) {
        $ReadCpu = $true
        $ReadDisk = $true
    }
    $cpuIdleTicks = 0.0
    $cpuTimestamp = 0.0
    if ($ReadCpu) {
        $cpu = Get-CimInstance -ClassName 'Win32_PerfRawData_PerfOS_Processor' -Filter "Name='_Total'" -ErrorAction Stop
        if ($null -eq $cpu) { throw 'CPU performance counters are unavailable.' }
        $cpuIdleTicks = [double]$cpu.PercentProcessorTime
        $cpuTimestamp = [double]$cpu.Timestamp_Sys100NS
    }
    $diskMap = @{}
    $diskTimestamp = $null
    if ($ReadDisk) {
        $disks = @(Get-CimInstance -ClassName 'Win32_PerfRawData_PerfDisk_PhysicalDisk' -ErrorAction Stop |
            Where-Object { $_.Name -ne '_Total' })
        foreach ($disk in $disks) {
            $diskMap[$disk.Name] = [double]$disk.PercentDiskTime
        }
        if ($disks.Count -gt 0) {
            $diskTimestamp = [double]$disks[0].Timestamp_Sys100NS
        }
    }
    return [pscustomobject]@{
        CpuIdleTicks  = $cpuIdleTicks
        CpuTimestamp  = $cpuTimestamp
        DiskMap       = $diskMap
        DiskTimestamp = $diskTimestamp
    }
}

function Get-SUResourceAverages {
    param([Parameter(Mandatory = $true)][object]$Config)

    $cpuConfig = $Config.safety.cpu
    $diskConfig = $Config.safety.disk
    $cpuSamples = New-Object 'System.Collections.Generic.List[double]'
    $diskSamples = New-Object 'System.Collections.Generic.List[double]'
    $cpuEnabled = [bool]$cpuConfig.enabled
    $diskEnabled = [bool]$diskConfig.enabled
    $cpuIntervals = if ($cpuEnabled) { [int]$cpuConfig.sampleCount } else { 0 }
    $diskIntervals = if ($diskEnabled) { [int]$diskConfig.sampleCount } else { 0 }
    $intervalCount = [math]::Max($cpuIntervals, $diskIntervals)
    if ($intervalCount -le 0) {
        return [pscustomobject]@{
            Ok            = $true
            CpuAverage    = $null
            CpuSamples    = @()
            DiskAverage   = $null
            DiskSamples   = @()
            Error         = $null
        }
    }
    $cpuIntervalMs = if ($cpuEnabled) { [int]$cpuConfig.sampleIntervalMilliseconds } else { 0 }
    $diskIntervalMs = if ($diskEnabled) { [int]$diskConfig.sampleIntervalMilliseconds } else { 0 }
    $intervalMs = [math]::Max($cpuIntervalMs, $diskIntervalMs)

    try {
        $previous = Read-SUResourceCounterSample -ReadCpu:$cpuEnabled -ReadDisk:$diskEnabled
        for ($i = 1; $i -le $intervalCount; $i++) {
            Start-Sleep -Milliseconds $intervalMs
            $current = Read-SUResourceCounterSample -ReadCpu:$cpuEnabled -ReadDisk:$diskEnabled

            if ($i -le $cpuIntervals) {
                $timeDelta = $current.CpuTimestamp - $previous.CpuTimestamp
                if ($timeDelta -gt 0) {
                    $idleDelta = $current.CpuIdleTicks - $previous.CpuIdleTicks
                    $usage = (1.0 - ($idleDelta / $timeDelta)) * 100.0
                    $usage = [math]::Max(0.0, [math]::Min(100.0, $usage))
                    $cpuSamples.Add($usage)
                }
            }

            if ($i -le $diskIntervals -and
                $null -ne $previous.DiskTimestamp -and $null -ne $current.DiskTimestamp -and
                $current.DiskMap.Count -gt 0) {
                $timeDelta = $current.DiskTimestamp - $previous.DiskTimestamp
                if ($timeDelta -gt 0) {
                    $busyMax = 0.0
                    foreach ($name in $current.DiskMap.Keys) {
                        if ($previous.DiskMap.ContainsKey($name)) {
                            $busyDelta = $current.DiskMap[$name] - $previous.DiskMap[$name]
                            $busy = ($busyDelta / $timeDelta) * 100.0
                            $busy = [math]::Max(0.0, [math]::Min(100.0, $busy))
                            if ($busy -gt $busyMax) { $busyMax = $busy }
                        }
                    }
                    $diskSamples.Add($busyMax)
                }
            }
            $previous = $current
        }

        $cpuAverage = $null
        if ($cpuEnabled) {
            if ($cpuSamples.Count -gt 0) {
                $cpuAverage = ($cpuSamples | Measure-Object -Average).Average
            }
        }
        $diskAverage = $null
        if ($diskEnabled) {
            if ($diskSamples.Count -gt 0) {
                $diskAverage = ($diskSamples | Measure-Object -Average).Average
            }
        }
        return [pscustomobject]@{
            Ok            = $true
            CpuAverage    = $cpuAverage
            CpuSamples    = @($cpuSamples.ToArray())
            DiskAverage   = $diskAverage
            DiskSamples   = @($diskSamples.ToArray())
            Error         = $null
        }
    }
    catch {
        return [pscustomobject]@{
            Ok            = $false
            CpuAverage    = $null
            CpuSamples    = @()
            DiskAverage   = $null
            DiskSamples   = @()
            Error         = $_.Exception.Message
        }
    }
}

function Test-SUNetwork {
    param(
        [Parameter(Mandatory = $true)][object]$Config
    )

    if (-not [bool]$Config.safety.network.enabled) { return $true }
    $urls = @($Config.safety.network.probeUrls)
    if ($urls.Count -eq 0) { return $false }
    $timeout = [int]$Config.safety.network.timeoutSeconds
    foreach ($url in $urls) {
        try {
            $response = Invoke-WebRequest -Uri $url -Method Head -UseBasicParsing -TimeoutSec $timeout -MaximumRedirection 3 -ErrorAction Stop
            if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 500) {
                return $true
            }
        }
        catch {
            $response = $_.Exception.Response
            if ($null -ne $response) {
                try {
                    $code = [int]$response.StatusCode
                    if ($code -ge 200 -and $code -lt 500) { return $true }
                }
                catch { }
            }
        }
    }
    return $false
}

function Find-SUProcessMatches {
    param([string[]]$Names)
    if ($null -eq $Names -or $Names.Count -eq 0) { return @() }
    $wanted = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $Names) {
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            [void]$wanted.Add(($name -replace '\.exe$', ''))
        }
    }
    $matched = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($process in (Get-Process -ErrorAction SilentlyContinue)) {
        if ($wanted.Contains($process.ProcessName)) {
            [void]$matched.Add($process.ProcessName.ToLowerInvariant())
        }
    }
    return @($matched | Sort-Object)
}

function Get-SUConfigOptionalBool {
    param([object]$Object, [string]$Name, [bool]$Default)
    if ($null -eq $Object) { return $Default }
    $value = $null
    $found = $false
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { $value = $Object[$Name]; $found = $true }
    }
    else {
        $property = $Object.PSObject.Properties[$Name]
        if ($null -ne $property) { $value = $property.Value; $found = $true }
    }
    if (-not $found -or $null -eq $value -or -not ($value -is [bool])) { return $Default }
    return [bool]$value
}

function Get-SUConfigOptionalNumber {
    param([object]$Object, [string]$Name, [double]$Default)
    if ($null -eq $Object) { return $Default }
    $value = $null
    $found = $false
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { $value = $Object[$Name]; $found = $true }
    }
    else {
        $property = $Object.PSObject.Properties[$Name]
        if ($null -ne $property) { $value = $property.Value; $found = $true }
    }
    if (-not $found -or $null -eq $value -or $value -is [bool]) { return $Default }
    try {
        $number = [double]$value
        if ([double]::IsNaN($number) -or [double]::IsInfinity($number) -or $number -lt 0) { return $Default }
        return $number
    }
    catch {
        return $Default
    }
}

$script:SUResidentSyncProcessNames = @(
    'onedrive', 'dropbox', 'syncthing', 'rclone', 'googledrivefs', 'nextcloud',
    'icloudservices', 'box', 'sugarsync', 'mega', 'resilio', 'btsync', 'pcloud',
    'tresorit', 'seafile', 'writedrive', 'backupandsync', 'adobesync'
)

function Test-SUResidentSyncProcessName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    $key = ($Name -replace '\.exe$', '').Trim().ToLowerInvariant()
    return ($script:SUResidentSyncProcessNames -contains $key)
}

function Get-SUTransferProcessClassification {
    param(
        [object]$Config,
        [string[]]$Names
    )
    $blockResident = Get-SUConfigOptionalBool -Object $Config.safety.transfer -Name 'blockResidentSyncClients' -Default $false
    $blocking = New-Object 'System.Collections.Generic.List[string]'
    $resident = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in @($Names)) {
        if ($null -eq $name -or [string]::IsNullOrWhiteSpace([string]$name)) { continue }
        if ((-not $blockResident) -and (Test-SUResidentSyncProcessName -Name ([string]$name))) {
            $resident.Add([string]$name)
        }
        else {
            $blocking.Add([string]$name)
        }
    }
    return [pscustomobject]@{
        Blocking = @($blocking.ToArray())
        Resident = @($resident.ToArray())
    }
}

function ConvertTo-SUWingetTokens {
    param([string]$CommandLine)
    $tokens = New-Object 'System.Collections.Generic.List[string]'
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return @() }
    $current = New-Object System.Text.StringBuilder
    $inQuotes = $false
    for ($i = 0; $i -lt $CommandLine.Length; $i++) {
        $ch = $CommandLine[$i]
        if ($ch -eq '"') {
            $inQuotes = -not $inQuotes
            continue
        }
        if (-not $inQuotes -and [char]::IsWhiteSpace([char]$ch)) {
            if ($current.Length -gt 0) {
                $tokens.Add($current.ToString())
                [void]$current.Clear()
            }
            continue
        }
        [void]$current.Append($ch)
    }
    if ($current.Length -gt 0) { $tokens.Add($current.ToString()) }
    return @($tokens.ToArray())
}

function Get-SUWingetSubcommand {
    param([string]$CommandLine)
    $tokens = @(ConvertTo-SUWingetTokens -CommandLine $CommandLine)
    if ($tokens.Count -eq 0) { return $null }
    $startIndex = 0
    $first = [string]$tokens[0]
    if ($first -match '(?i)^winget(\.exe)?$' -or $first -match '(?i)\.exe$' -or $first -match '[\\/]') {
        $startIndex = 1
    }
    for ($i = $startIndex; $i -lt $tokens.Count; $i++) {
        $token = [string]$tokens[$i]
        if ([string]::IsNullOrWhiteSpace($token)) { continue }
        if ($token.StartsWith('-') -or $token.StartsWith('/')) { continue }
        return $token.ToLowerInvariant()
    }
    return $null
}

function Test-SUWingetOptionPresent {
    param([string[]]$Tokens, [string[]]$OptionNames)
    $wanted = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @($OptionNames)) {
        if (-not [string]::IsNullOrWhiteSpace($name)) { [void]$wanted.Add($name.ToLowerInvariant()) }
    }
    foreach ($token in @($Tokens)) {
        if ($null -eq $token) { continue }
        $text = [string]$token
        if (-not $text.StartsWith('-')) { continue }
        $name = $text
        $equalsIndex = $text.IndexOf('=')
        if ($equalsIndex -ge 0) { $name = $text.Substring(0, $equalsIndex) }
        if ($wanted.Contains($name.ToLowerInvariant())) { return $true }
    }
    return $false
}

function Test-SUWingetMutatingCommandLine {
    param([string]$CommandLine)
    $verb = Get-SUWingetSubcommand -CommandLine $CommandLine
    if ([string]::IsNullOrWhiteSpace($verb)) { return $false }
    switch ($verb) {
        'install' { return $true }
        'uninstall' { return $true }
        'remove' { return $true }
        'add' { return $true }
        'import' { return $true }
        'repair' { return $true }
        'upgrade' {
            $tokens = @(ConvertTo-SUWingetTokens -CommandLine $CommandLine)
            return (Test-SUWingetOptionPresent -Tokens $tokens -OptionNames @(
                '--all', '--id', '--name', '--moniker', '--exact', '--version',
                '--query', '--force', '--silent', '--accept-package-agreements'
            ))
        }
        default { return $false }
    }
}

function Test-SUSilentUpdateSelfCommandLine {
    param([string]$CommandLine, [string[]]$RootPaths = @())
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $false }
    $text = $CommandLine.Trim()
    foreach ($root in @($RootPaths)) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        try {
            $full = [IO.Path]::GetFullPath($root).TrimEnd('\')
            if (-not [string]::IsNullOrWhiteSpace($full) -and $text.IndexOf($full, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                return $true
            }
        }
        catch { }
    }
    if ($text -match '(?i)silentupdate[\\/][^"]*scripts[\\/](monitor|silentupdate)\.ps1') { return $true }
    return $false
}

function Test-SUWindowsUpdateInstallerActive {
    $installerNames = @('tiworker', 'trustedinstaller', 'wuauclt', 'mousocoreworker', 'usoshared', 'wuapihost')
    foreach ($process in (Get-Process -ErrorAction SilentlyContinue)) {
        if ($installerNames -contains $process.ProcessName.ToLowerInvariant()) { return $true }
    }
    return $false
}

function Test-SUMsiInstallerActive {
    try {
        $processes = @(Get-CimInstance -ClassName 'Win32_Process' -Filter "Name='msiexec.exe'" -ErrorAction SilentlyContinue)
        foreach ($process in $processes) {
            $commandLine = [string]$process.CommandLine
            if ($commandLine -match '(?i)(^|\s)/(i|package|x|uninstall|f[a-z]*|update|p|a|jm)(\s|$|:)') { return $true }
        }
    }
    catch { }
    return $false
}

function Get-SUConflictSources {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath
    )

    $sources = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if (-not [bool]$Config.safety.conflicts.enabled) { return @() }

    $wuauservRequiresActiveInstall = Get-SUConfigOptionalBool -Object $Config.safety.conflicts -Name 'wuauservRequiresActiveInstall' -Default $true
    $msiserverRequiresActiveInstall = Get-SUConfigOptionalBool -Object $Config.safety.conflicts -Name 'msiserverRequiresActiveInstall' -Default $true
    $processConflictNames = @($Config.safety.conflicts.processNames)
    if ($msiserverRequiresActiveInstall) {
        $processConflictNames = @($processConflictNames | Where-Object { -not ([string]$_).Trim().Equals('msiexec', [StringComparison]::OrdinalIgnoreCase) })
    }
    foreach ($name in (Find-SUProcessMatches -Names $processConflictNames)) {
        [void]$sources.Add($name)
    }
    if ($msiserverRequiresActiveInstall -and (Test-SUMsiInstallerActive)) {
        [void]$sources.Add('msiexec')
    }
    $windowsUpdateInstallActive = $null
    $msiInstallActive = $null
    foreach ($serviceName in @($Config.safety.conflicts.serviceNames)) {
        try {
            $service = Get-Service -Name $serviceName -ErrorAction Stop
            if ($service.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Running -or
                $service.Status -eq [System.ServiceProcess.ServiceControllerStatus]::StartPending) {
                if ($serviceName -ieq 'wuauserv' -and $wuauservRequiresActiveInstall) {
                    if ($null -eq $windowsUpdateInstallActive) { $windowsUpdateInstallActive = Test-SUWindowsUpdateInstallerActive }
                    if (-not $windowsUpdateInstallActive) { continue }
                }
                if ($serviceName -ieq 'msiserver' -and $msiserverRequiresActiveInstall) {
                    if ($null -eq $msiInstallActive) { $msiInstallActive = Test-SUMsiInstallerActive }
                    if (-not $msiInstallActive) { continue }
                }
                [void]$sources.Add("service:$serviceName")
            }
        }
        catch { }
    }

    $stateSnapshot = $null
    try { $stateSnapshot = Read-SUState } catch { }

    if ([bool]$Config.safety.conflicts.detectWingetCommandLine) {
        try {
            $selfProcessIds = New-Object 'System.Collections.Generic.HashSet[int]'
            [void]$selfProcessIds.Add([int]$PID)
            if ($null -ne $stateSnapshot -and $null -ne $stateSnapshot.monitor -and
                [bool]$stateSnapshot.monitor.running -and $null -ne $stateSnapshot.monitor.processId) {
                try { [void]$selfProcessIds.Add([int]$stateSnapshot.monitor.processId) } catch { }
            }
            $rootPaths = New-Object 'System.Collections.Generic.List[string]'
            if (-not [string]::IsNullOrWhiteSpace($RootPath)) { $rootPaths.Add($RootPath) }
            try {
                $currentRoot = Get-SURootPath
                if (-not [string]::IsNullOrWhiteSpace($currentRoot)) { $rootPaths.Add($currentRoot) }
            }
            catch { }
            try {
                $defaultRoot = Get-SUDefaultRoot
                if (-not [string]::IsNullOrWhiteSpace($defaultRoot)) { $rootPaths.Add($defaultRoot) }
            }
            catch { }

            $wingets = @(Get-CimInstance -ClassName 'Win32_Process' -Filter "Name='winget.exe'" -ErrorAction Stop)
            foreach ($winget in $wingets) {
                $commandLine = [string]$winget.CommandLine
                if (-not (Test-SUWingetMutatingCommandLine -CommandLine $commandLine)) { continue }
                $isSelf = $false
                $ancestorId = 0
                try { $ancestorId = [int]$winget.ParentProcessId } catch { $ancestorId = 0 }
                $depth = 0
                while ($ancestorId -gt 0 -and $depth -lt 4) {
                    if ($selfProcessIds.Contains($ancestorId)) {
                        $isSelf = $true
                        break
                    }
                    $parent = $null
                    try { $parent = Get-CimInstance -ClassName 'Win32_Process' -Filter "ProcessId=$ancestorId" -ErrorAction SilentlyContinue } catch { $parent = $null }
                    if ($null -eq $parent) { break }
                    if (Test-SUSilentUpdateSelfCommandLine -CommandLine ([string]$parent.CommandLine) -RootPaths @($rootPaths.ToArray())) {
                        $isSelf = $true
                        break
                    }
                    try { $ancestorId = [int]$parent.ParentProcessId } catch { $ancestorId = 0 }
                    $depth++
                }
                if ($isSelf) { continue }
                [void]$sources.Add("winget:$($winget.ProcessId)")
            }
        }
        catch { }
    }

    try {
        if ($null -eq $stateSnapshot) { $stateSnapshot = Read-SUState }
        if ($null -ne $stateSnapshot -and $null -ne $stateSnapshot.orphanProcess -and $null -ne $stateSnapshot.orphanProcess.processId) {
            $orphan = Get-Process -Id ([int]$stateSnapshot.orphanProcess.processId) -ErrorAction SilentlyContinue
            if ($null -ne $orphan) {
                [void]$sources.Add("silentupdate-installer:$($stateSnapshot.orphanProcess.processId)")
            }
        }
    }
    catch { }

    return @($sources | Sort-Object)
}

function Get-SUSystemSnapshot {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath
    )

    $errors = New-Object 'System.Collections.Generic.List[string]'
    $idleBefore = Get-SUIdleSeconds
    if ($null -eq $idleBefore) { $errors.Add('idle_probe_failed') }

    $power = Get-SUPowerStatus
    $acPower = $null
    if ($power.Ok) {
        $acPower = [bool]$power.OnAcPower
    }
    else {
        $errors.Add('power_probe_failed')
    }

    $resources = Get-SUResourceAverages -Config $Config
    if (-not $resources.Ok) {
        $errors.Add('resource_probe_failed')
    }
    if ([bool]$Config.safety.cpu.enabled -and $null -eq $resources.CpuAverage) {
        $errors.Add('cpu_probe_failed')
    }
    if ([bool]$Config.safety.disk.enabled -and $null -eq $resources.DiskAverage) {
        $errors.Add('disk_probe_failed')
    }

    $memory = Get-SUAvailableMemoryMB
    if ($null -eq $memory) { $errors.Add('memory_probe_failed') }

    $networkOk = $true
    if ([bool]$Config.safety.network.enabled) {
        $networkOk = Test-SUNetwork -Config $Config
    }

    $compute = @()
    if ([bool]$Config.safety.compute.enabled) {
        $compute = @(Find-SUProcessMatches -Names @($Config.safety.compute.processNames))
    }
    $transfer = @()
    $residentTransfer = @()
    if ([bool]$Config.safety.transfer.enabled) {
        $transferClassification = Get-SUTransferProcessClassification -Config $Config -Names @($Config.safety.transfer.processNames)
        $transfer = @(Find-SUProcessMatches -Names @($transferClassification.Blocking))
        if (@($transferClassification.Resident).Count -gt 0) {
            $residentTransfer = @(Find-SUProcessMatches -Names @($transferClassification.Resident))
        }
    }
    $conflicts = @(Get-SUConflictSources -Config $Config -RootPath $RootPath)

    $idleAfter = Get-SUIdleSeconds
    if ($null -eq $idleAfter) {
        $errors.Add('idle_probe_failed')
        $idle = $idleBefore
    }
    elseif ($null -eq $idleBefore) {
        $idle = $idleAfter
    }
    else {
        $idle = [math]::Min($idleBefore, $idleAfter)
    }

    return [pscustomobject]@{
        CapturedAtUtc          = Get-SUNowUtcString
        IdleSeconds            = $idle
        AcPowerOk              = $acPower
        CpuAveragePercent      = $resources.CpuAverage
        CpuSamples             = @($resources.CpuSamples)
        MemoryAvailableMB      = $memory
        DiskAveragePercent     = $resources.DiskAverage
        DiskSamples            = @($resources.DiskSamples)
        NetworkOk              = $networkOk
        ComputeProcesses       = @($compute)
        TransferProcesses      = @($transfer)
        ResidentTransferProcesses = @($residentTransfer)
        ConflictProcesses      = @($conflicts)
        Errors                 = @($errors.ToArray())
    }
}

function Get-SUSafetyDecision {
    param(
        [Parameter(Mandatory = $true)][object]$Snapshot,
        [Parameter(Mandatory = $true)][object]$Config,
        [switch]$RequireIdle
    )

    $reasons = New-Object 'System.Collections.Generic.List[string]'
    $errors = @($Snapshot.Errors)
    $idleThresholdSeconds = [double]$Config.monitor.idleThresholdMinutes * 60.0

    if ($RequireIdle -and [bool]$Config.safety.requireIdle) {
        if ($null -eq $Snapshot.IdleSeconds -or $errors -contains 'idle_probe_failed') {
            $reasons.Add('idle_probe_failed')
        }
        elseif ([double]$Snapshot.IdleSeconds -lt $idleThresholdSeconds) {
            $reasons.Add('user_active')
        }
    }

    if ([bool]$Config.safety.requireAcPower) {
        if ($null -eq $Snapshot.AcPowerOk -or $errors -contains 'power_probe_failed') {
            $reasons.Add('power_probe_failed')
        }
        elseif (-not [bool]$Snapshot.AcPowerOk) {
            $reasons.Add('on_battery')
        }
    }

    if ([bool]$Config.safety.cpu.enabled) {
        if ($null -eq $Snapshot.CpuAveragePercent -or $errors -contains 'cpu_probe_failed') {
            $reasons.Add('cpu_probe_failed')
        }
        elseif ([double]$Snapshot.CpuAveragePercent -ge [double]$Config.safety.cpu.thresholdPercent) {
            $reasons.Add('cpu_high')
        }
    }

    if ([bool]$Config.safety.memory.enabled) {
        if ($null -eq $Snapshot.MemoryAvailableMB -or $errors -contains 'memory_probe_failed') {
            $reasons.Add('memory_probe_failed')
        }
        elseif ([double]$Snapshot.MemoryAvailableMB -lt [double]$Config.safety.memory.minimumAvailableMB) {
            $reasons.Add('low_memory')
        }
    }

    if ([bool]$Config.safety.disk.enabled) {
        if ($null -eq $Snapshot.DiskAveragePercent -or $errors -contains 'disk_probe_failed') {
            $reasons.Add('disk_probe_failed')
        }
        elseif ([double]$Snapshot.DiskAveragePercent -ge [double]$Config.safety.disk.thresholdPercent) {
            $reasons.Add('disk_high')
        }
    }

    if ([bool]$Config.safety.network.enabled -and -not [bool]$Snapshot.NetworkOk) {
        $reasons.Add('network_unavailable')
    }
    if (@($Snapshot.ComputeProcesses).Count -gt 0) {
        $reasons.Add('compute_process')
    }
    if (@($Snapshot.TransferProcesses).Count -gt 0) {
        $reasons.Add('file_transfer')
    }
    if (@($Snapshot.ConflictProcesses).Count -gt 0) {
        $reasons.Add('installer_conflict')
    }

    return [pscustomobject]@{
        Ok      = ($reasons.Count -eq 0)
        Reasons = @($reasons.ToArray())
    }
}

function Get-SUMaxDeferralHours {
    param([object]$Config)
    if ($null -eq $Config) { return 72.0 }
    return (Get-SUConfigOptionalNumber -Object $Config.monitor -Name 'maxDeferralHours' -Default 72)
}

function Get-SUSafetyReasonClass {
    param([string]$Reason)
    $key = ([string]$Reason).Trim().ToLowerInvariant()
    switch ($key) {
        'installer_conflict' { return 'hard' }
        'on_battery' { return 'hard' }
        'power_probe_failed' { return 'hard' }
        'user_active' { return 'protected' }
        'idle_probe_failed' { return 'protected' }
        'cpu_high' { return 'waivable' }
        'cpu_probe_failed' { return 'waivable' }
        'low_memory' { return 'waivable' }
        'memory_probe_failed' { return 'waivable' }
        'disk_high' { return 'waivable' }
        'disk_probe_failed' { return 'waivable' }
        'network_unavailable' { return 'waivable' }
        'compute_process' { return 'waivable' }
        'file_transfer' { return 'waivable' }
        default { return 'hard' }
    }
}

function Get-SUSafetyReasonClassification {
    param([string[]]$Reasons = @())
    $hard = New-Object 'System.Collections.Generic.List[string]'
    $protected = New-Object 'System.Collections.Generic.List[string]'
    $waivable = New-Object 'System.Collections.Generic.List[string]'
    $soft = New-Object 'System.Collections.Generic.List[string]'
    foreach ($reason in @($Reasons)) {
        if ($null -eq $reason -or [string]::IsNullOrWhiteSpace([string]$reason)) { continue }
        $text = ([string]$reason).Trim()
        if ($hard.Contains($text) -or $protected.Contains($text) -or $waivable.Contains($text)) { continue }
        $kind = Get-SUSafetyReasonClass -Reason $text
        if ($kind -eq 'waivable') {
            $waivable.Add($text)
            $soft.Add($text)
        }
        elseif ($kind -eq 'protected') {
            $protected.Add($text)
            $soft.Add($text)
        }
        else {
            $hard.Add($text)
        }
    }
    return [pscustomobject]@{
        Hard      = @($hard.ToArray())
        Protected = @($protected.ToArray())
        Waivable  = @($waivable.ToArray())
        Soft      = @($soft.ToArray())
    }
}

function Update-SUSafetyBlockTracking {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string[]]$Reasons = @(),
        [switch]$Reset,
        [switch]$AllowDeferral
    )

    $trackedReasons = New-Object 'System.Collections.Generic.List[string]'
    foreach ($reason in @($Reasons)) {
        if ($null -eq $reason -or [string]::IsNullOrWhiteSpace([string]$reason)) { continue }
        $text = ([string]$reason).Trim()
        if (-not $trackedReasons.Contains($text)) { $trackedReasons.Add($text) }
    }
    $reasonArray = @($trackedReasons.ToArray())
    $classification = Get-SUSafetyReasonClassification -Reasons $reasonArray
    $now = [DateTime]::UtcNow
    $nowString = $now.ToString('o')
    $maxHours = Get-SUMaxDeferralHours -Config $Config
    $current = $null
    try { $current = Read-SUState } catch { $current = Get-SUDefaultState }

    $result = [pscustomobject]@{
        SafetyBlockedSinceUtc = $null
        SoftBlockedSinceUtc   = $null
        BlockedHours          = 0.0
        MaxDeferralHours      = $maxHours
        DeferralExpired       = $false
        DeferralGranted       = $false
        WaivedReasons         = @()
        ProtectedReasons      = @($classification.Protected)
        HardReasons           = @($classification.Hard)
        Logged                = $false
    }

    if ($Reset -or $reasonArray.Count -eq 0) {
        $hadState = ($null -ne $current.safetyBlockedSinceUtc) -or ($null -ne $current.softBlockedSinceUtc) -or
            (@($current.softBlockedReasons).Count -gt 0) -or ($null -ne $current.deferralOverrideAtUtc) -or
            ($null -ne $current.blockLogKey) -or ($null -ne $current.blockLogDate) -or ($null -ne $current.deferralThresholdHours)
        if ($hadState) {
            try {
                [void](Update-SUState -Mutate {
                    param($s)
                    $s.safetyBlockedSinceUtc = $null
                    $s.softBlockedSinceUtc = $null
                    $s.softBlockedReasons = @()
                    $s.deferralThresholdHours = $null
                    $s.deferralOverrideAtUtc = $null
                    $s.blockLogKey = $null
                    $s.blockLogDate = $null
                })
            }
            catch { }
        }
        return $result
    }

    $softOnly = (@($classification.Hard).Count -eq 0)

    $safetySinceUtc = $null
    $safetySinceString = $null
    if ($null -ne $current.safetyBlockedSinceUtc -and -not [string]::IsNullOrWhiteSpace([string]$current.safetyBlockedSinceUtc)) {
        try { $safetySinceUtc = ConvertTo-SUUtcDate -Value $current.safetyBlockedSinceUtc } catch { $safetySinceUtc = $null }
        if ($null -ne $safetySinceUtc) { $safetySinceString = [string]$current.safetyBlockedSinceUtc }
    }
    if ($null -eq $safetySinceUtc) {
        $safetySinceUtc = $now
        $safetySinceString = $nowString
    }

    $softSinceUtc = $null
    $softSinceString = $null
    if ($softOnly) {
        if ($null -ne $current.softBlockedSinceUtc -and -not [string]::IsNullOrWhiteSpace([string]$current.softBlockedSinceUtc)) {
            try { $softSinceUtc = ConvertTo-SUUtcDate -Value $current.softBlockedSinceUtc } catch { $softSinceUtc = $null }
            if ($null -ne $softSinceUtc) { $softSinceString = [string]$current.softBlockedSinceUtc }
        }
        if ($null -eq $softSinceUtc) {
            $softSinceUtc = $now
            $softSinceString = $nowString
        }
    }

    $sortedReasons = @($reasonArray | Sort-Object)
    $blockKey = ($sortedReasons -join ',')
    $localDate = $now.ToLocalTime().ToString('yyyy-MM-dd')
    $blockedHours = [math]::Round(($now - $safetySinceUtc).TotalHours, 2)
    $reasonText = Get-SUReasonText -Reasons $sortedReasons
    $logNeeded = ([string]$current.blockLogKey -ne $blockKey) -or
        ([string]$current.blockLogDate -ne $localDate) -or
        ($null -eq $current.safetyBlockedSinceUtc)

    $deferralExpired = $false
    $deferralGranted = $false
    $newOverride = $null
    $softHours = 0.0
    if ($softOnly -and $AllowDeferral -and $maxHours -gt 0 -and $null -ne $softSinceUtc) {
        $softHours = ($now - $softSinceUtc).TotalHours
        if ($softHours -ge $maxHours) {
            $deferralExpired = $true
            if (@($classification.Protected).Count -eq 0 -and @($classification.Waivable).Count -gt 0) {
                $deferralGranted = $true
                $existingOverrideUtc = $null
                if ($null -ne $current.deferralOverrideAtUtc -and -not [string]::IsNullOrWhiteSpace([string]$current.deferralOverrideAtUtc)) {
                    try { $existingOverrideUtc = ConvertTo-SUUtcDate -Value $current.deferralOverrideAtUtc } catch { $existingOverrideUtc = $null }
                }
                if ($null -eq $existingOverrideUtc -or $existingOverrideUtc -lt $softSinceUtc) {
                    $newOverride = $nowString
                }
                $result.WaivedReasons = @($classification.Waivable)
            }
        }
    }

    $desiredSoftSince = if ($softOnly) { $softSinceString } else { $null }
    $desiredSoftKey = if ($softOnly) { $blockKey } else { '' }
    $currentSoftKey = (@($current.softBlockedReasons) | Sort-Object) -join ','
    $desiredOverride = $null
    if ($deferralGranted) {
        if ($null -ne $newOverride) { $desiredOverride = $newOverride }
        else { $desiredOverride = [string]$current.deferralOverrideAtUtc }
    }

    $mutateNeeded = ([string]$current.safetyBlockedSinceUtc -ne [string]$safetySinceString) -or
        ([string]$current.softBlockedSinceUtc -ne [string]$desiredSoftSince) -or
        ($currentSoftKey -ne $desiredSoftKey) -or
        ([string]$current.deferralOverrideAtUtc -ne [string]$desiredOverride) -or
        ([string]$current.deferralThresholdHours -ne [string]$maxHours) -or
        ([string]$current.blockLogKey -ne $(if ($logNeeded) { $blockKey } else { [string]$current.blockLogKey })) -or
        ([string]$current.blockLogDate -ne $(if ($logNeeded) { $localDate } else { [string]$current.blockLogDate }))

    if ($mutateNeeded) {
        $desiredLogKey = if ($logNeeded) { $blockKey } else { $current.blockLogKey }
        $desiredLogDate = if ($logNeeded) { $localDate } else { $current.blockLogDate }
        try {
            [void](Update-SUState -Mutate {
                param($s)
                $s.safetyBlockedSinceUtc = $safetySinceString
                $s.softBlockedSinceUtc = $desiredSoftSince
                $s.softBlockedReasons = if ($softOnly) { @($sortedReasons) } else { @() }
                $s.deferralThresholdHours = $maxHours
                $s.deferralOverrideAtUtc = $desiredOverride
                $s.blockLogKey = $desiredLogKey
                $s.blockLogDate = $desiredLogDate
            })
        }
        catch { }
    }

    if ($logNeeded) {
        try {
            Write-SULog -Event 'safety_block_summary' -Level 'INFO' -Config $Config `
                -Message (Get-SUText 'log.safety_block_summary' -Arguments @($reasonText, $blockedHours, $maxHours)) `
                -Data @{
                    reasons = ($reasonArray -join ',')
                    blocked_hours = $blockedHours
                    max_deferral_hours = $maxHours
                    daily = ([string]$current.blockLogDate -ne $localDate)
                }
            $result.Logged = $true
        }
        catch { }
    }
    if ($null -ne $newOverride) {
        try {
            Write-SULog -Event 'safety_deferral_applied' -Level 'WARN' -Config $Config `
                -Message (Get-SUText 'log.safety_deferral_applied' -Arguments @(([math]::Round($softHours, 2)), $reasonText)) `
                -Data @{
                    reasons = ($reasonArray -join ',')
                    blocked_hours = [math]::Round($softHours, 2)
                    max_deferral_hours = $maxHours
                    waived_reasons = (@($classification.Waivable) -join ',')
                }
            $result.Logged = $true
        }
        catch { }
    }

    $result.SafetyBlockedSinceUtc = $safetySinceString
    $result.SoftBlockedSinceUtc = $desiredSoftSince
    $result.BlockedHours = $blockedHours
    $result.DeferralExpired = $deferralExpired
    $result.DeferralGranted = $deferralGranted
    return $result
}

function Test-SUSafety {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath,
        [switch]$RequireIdle
    )

    $snapshot = Get-SUSystemSnapshot -Config $Config -RootPath $RootPath
    $decision = Get-SUSafetyDecision -Snapshot $snapshot -Config $Config -RequireIdle:$RequireIdle
    $result = [pscustomobject]@{
        Ok               = [bool]$decision.Ok
        Reasons          = @($decision.Reasons)
        Snapshot         = $snapshot
        DeferralApplied  = $false
        DeferralExpired  = $false
        WaivedReasons    = @()
    }
    if ($RequireIdle) {
        try {
            $tracking = Update-SUSafetyBlockTracking -Config $Config -Reasons @($decision.Reasons) -AllowDeferral
            $result.DeferralExpired = [bool]$tracking.DeferralExpired
            if ((-not [bool]$decision.Ok) -and [bool]$tracking.DeferralGranted) {
                $result.Ok = $true
                $result.DeferralApplied = $true
                $result.WaivedReasons = @($tracking.WaivedReasons)
                $result.Reasons = @()
            }
        }
        catch { }
    }
    return $result
}

function Get-SUReasonText {
    param([string[]]$Reasons)
    $parts = foreach ($reason in @($Reasons)) {
        Get-SUText "reason.$reason"
    }
    return ($parts -join (Get-SUText 'common.list_separator'))
}
