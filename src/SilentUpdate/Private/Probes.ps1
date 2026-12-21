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

function Get-SUConflictSources {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath
    )

    $sources = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if (-not [bool]$Config.safety.conflicts.enabled) { return @() }

    foreach ($name in (Find-SUProcessMatches -Names @($Config.safety.conflicts.processNames))) {
        [void]$sources.Add($name)
    }

    foreach ($serviceName in @($Config.safety.conflicts.serviceNames)) {
        try {
            $service = Get-Service -Name $serviceName -ErrorAction Stop
            if ($service.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Running -or
                $service.Status -eq [System.ServiceProcess.ServiceControllerStatus]::StartPending) {
                [void]$sources.Add("service:$serviceName")
            }
        }
        catch { }
    }

    if ([bool]$Config.safety.conflicts.detectWingetCommandLine) {
        try {
            $wingets = @(Get-CimInstance -ClassName 'Win32_Process' -Filter "Name='winget.exe'" -ErrorAction Stop)
            foreach ($winget in $wingets) {
                if ($winget.CommandLine -match '(?i)\b(install|upgrade|uninstall|add|remove)\b') {
                    [void]$sources.Add("winget:$($winget.ProcessId)")
                }
            }
        }
        catch { }
    }

    try {
        $state = Read-SUState
        if ($null -ne $state.orphanProcess -and $null -ne $state.orphanProcess.processId) {
            $orphan = Get-Process -Id ([int]$state.orphanProcess.processId) -ErrorAction SilentlyContinue
            if ($null -ne $orphan) {
                [void]$sources.Add("silentupdate-installer:$($state.orphanProcess.processId)")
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
    if ([bool]$Config.safety.transfer.enabled) {
        $transfer = @(Find-SUProcessMatches -Names @($Config.safety.transfer.processNames))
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

function Test-SUSafety {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath,
        [switch]$RequireIdle
    )

    $snapshot = Get-SUSystemSnapshot -Config $Config -RootPath $RootPath
    $decision = Get-SUSafetyDecision -Snapshot $snapshot -Config $Config -RequireIdle:$RequireIdle
    return [pscustomobject]@{
        Ok       = $decision.Ok
        Reasons  = $decision.Reasons
        Snapshot = $snapshot
    }
}

function Get-SUReasonText {
    param([string[]]$Reasons)
    $parts = foreach ($reason in @($Reasons)) {
        Get-SUText "reason.$reason"
    }
    return ($parts -join (Get-SUText 'common.list_separator'))
}
