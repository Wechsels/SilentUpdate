function Read-SUTextFileAuto {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $bytes = [IO.File]::ReadAllBytes($Path)
        if ($bytes.Length -eq 0) { return '' }
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            return [Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
        }
        if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
            return [Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
        }
        if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
            return [Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2)
        }
        try {
            $strictUtf8 = New-Object Text.UTF8Encoding($false, $true)
            return $strictUtf8.GetString($bytes)
        }
        catch {
            return [Text.Encoding]::Default.GetString($bytes)
        }
    }
    catch {
        return ''
    }
}

function ConvertTo-SUQuotedArgument {
    param([AllowEmptyString()][string]$Value)
    if ($Value -notmatch '[\s"]' -and $Value.Length -gt 0) { return $Value }
    $escaped = $Value -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function ConvertTo-SUArgumentString {
    param([string[]]$Arguments)
    return ((@($Arguments) | ForEach-Object { ConvertTo-SUQuotedArgument -Value $_ }) -join ' ')
}

function Invoke-SUProcessCapture {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][int]$TimeoutSeconds
    )

    Initialize-SUDirectories
    $id = [Guid]::NewGuid().ToString('N')
    $stdoutPath = Join-Path (Get-SUPath 'temp') "capture-$id.out"
    $stderrPath = Join-Path (Get-SUPath 'temp') "capture-$id.err"
    $argumentString = ConvertTo-SUArgumentString -Arguments $Arguments
    $process = $null
    try {
        $process = Start-Process -FilePath $FilePath -ArgumentList $argumentString -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -ErrorAction Stop
        $timedOut = $false
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not $process.HasExited) {
            if ($watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $timedOut = $true
                break
            }
            Start-Sleep -Milliseconds 100
            try { [void]$process.Refresh() } catch { }
        }
        if (-not $timedOut) {
            try { $process.WaitForExit() } catch { }
        }
        $stdout = Read-SUTextFileAuto -Path $stdoutPath
        $stderr = Read-SUTextFileAuto -Path $stderrPath
        $exitCode = $null
        if (-not $timedOut) {
            try { $exitCode = [int]$process.ExitCode } catch { }
        }
        return [pscustomobject]@{
            ExitCode      = $exitCode
            StdOut        = $stdout
            StdErr        = $stderr
            Combined      = ($stdout + "`n" + $stderr).Trim()
            TimedOut      = $timedOut
            ProcessId     = $process.Id
            LeakingProcess = $timedOut
        }
    }
    finally {
        if ($null -ne $process -and -not $process.HasExited) {
            # The caller receives the PID; discovery captures are never force-killed.
        }
        if ($null -ne $process -and $process.HasExited) {
            Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-SUWingetExecutable {
    $command = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
    if ($null -eq $command) {
        throw (Get-SUText 'error.winget_missing')
    }
    return $command.Source
}

function ConvertFrom-SUWingetUpgradeOutput {
    param([AllowEmptyString()][string]$Text)

    $packages = New-Object 'System.Collections.Generic.List[object]'
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $lines = $Text -split "`r?`n"
    $inTable = $false
    $pattern = '^(?<name>.+?)\s+(?<id>[A-Za-z0-9][A-Za-z0-9_.+\-]*(?:\.[A-Za-z0-9_.+\-]+)+)\s+(?<version>\S+)\s+(?<available>\S+)\s*$'
    foreach ($rawLine in $lines) {
        $line = $rawLine.TrimEnd()
        if (-not $inTable) {
            if ($line -match '^Name\s+Id\s+Version\s+Available\s*$') {
                $inTable = $true
            }
            continue
        }
        if ($line -match '^\-{5,}\s*$') { continue }
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match '^\d+\s+upgrades?\s+available\.?\s*$') { continue }
        if ($line -match $pattern) {
            $packages.Add([pscustomobject]@{
                Name      = $Matches.name.Trim()
                Id        = $Matches.id.Trim()
                Version   = $Matches.version.Trim()
                Available = $Matches.available.Trim()
                Source    = $null
            })
        }
    }
    return @($packages.ToArray())
}

function Test-SUWingetNoUpdatesOutput {
    param([string]$Text)
    return ($Text -match '(?i)(no installed package|no applicable update|no applicable installer|no upgrades|找不到与输入条件匹配|没有可用的升级)')
}

function Get-SUWingetUpgrades {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath
    )

    $winget = Get-SUWingetExecutable
    $excludedSources = @($Config.winget.excludedSources | ForEach-Object { ([string]$_).ToLowerInvariant() })
    $sources = @($Config.winget.sources | Where-Object { $excludedSources -notcontains ([string]$_).ToLowerInvariant() })
    if ($sources.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Packages = @(); ErrorCode = 'no_enabled_sources'; ErrorText = 'No winget source is enabled.'; ExitCode = $null }
    }

    $all = New-Object 'System.Collections.Generic.List[object]'
    $errors = New-Object 'System.Collections.Generic.List[string]'
    foreach ($source in $sources) {
        $args = @(
            'upgrade', '--include-unknown', '--source', [string]$source,
            '--accept-source-agreements', '--disable-interactivity', '--output-locale', 'en-US'
        )
        $capture = Invoke-SUProcessCapture -FilePath $winget -Arguments $args -TimeoutSeconds ([int]$Config.winget.discoveryTimeoutSeconds)
        if ($capture.TimedOut) {
            return [pscustomobject]@{
                Ok        = $false
                Packages  = @($all.ToArray())
                ErrorCode = 'winget_discovery_timeout'
                ErrorText = 'winget discovery timed out.'
                ExitCode  = $null
                ProcessId = $capture.ProcessId
            }
        }
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $capture.StdOut)
        if ($capture.ExitCode -ne 0 -and $parsed.Count -eq 0 -and -not (Test-SUWingetNoUpdatesOutput -Text $capture.Combined)) {
            $errors.Add("${source}:$($capture.ExitCode)")
            continue
        }
        foreach ($package in $parsed) {
            $package.Source = [string]$source
            $all.Add($package)
        }
    }

    if ($errors.Count -gt 0 -and $all.Count -eq 0) {
        return [pscustomobject]@{
            Ok        = $false
            Packages  = @()
            ErrorCode = 'winget_discovery_failed'
            ErrorText = ($errors -join '; ')
            ExitCode  = $null
        }
    }
    return [pscustomobject]@{
        Ok        = $true
        Packages  = @($all.ToArray())
        ErrorCode = $null
        ErrorText = if ($errors.Count -gt 0) { $errors -join '; ' } else { $null }
        ExitCode  = 0
    }
}

function Get-SUArpEntries {
    param([ValidateSet('User', 'Machine')][string[]]$Scopes = @('User', 'Machine'))

    $paths = @()
    if ($Scopes -contains 'User') {
        $paths += [pscustomobject]@{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'; Scope = 'User' }
    }
    if ($Scopes -contains 'Machine') {
        $paths += [pscustomobject]@{ Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'; Scope = 'Machine' }
        $paths += [pscustomobject]@{ Path = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'; Scope = 'Machine' }
    }
    $entries = New-Object 'System.Collections.Generic.List[object]'
    foreach ($spec in $paths) {
        foreach ($item in (Get-ItemProperty -Path $spec.Path -ErrorAction SilentlyContinue)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$item.DisplayName)) {
                $entries.Add([pscustomobject]@{
                    DisplayName    = ([string]$item.DisplayName).Trim()
                    DisplayVersion = if ($null -ne $item.DisplayVersion) { ([string]$item.DisplayVersion).Trim() } else { '' }
                    Scope          = $spec.Scope
                    RegistryKey    = $item.PSChildName
                })
            }
        }
    }
    return @($entries.ToArray())
}

function Resolve-SUPackageScope {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [object[]]$ArpEntries
    )

    $name = ([string]$Package.Name).Trim()
    $matches = @($ArpEntries | Where-Object { $_.DisplayName.Trim().Equals($name, [StringComparison]::OrdinalIgnoreCase) })
    if ($matches.Count -eq 0) { return 'Unknown' }

    $versionMatches = @($matches | Where-Object { $_.DisplayVersion -and $_.DisplayVersion.Equals(([string]$Package.Version).Trim(), [StringComparison]::OrdinalIgnoreCase) })
    $candidate = if ($versionMatches.Count -gt 0) { $versionMatches } else { $matches }
    $scopes = @($candidate | ForEach-Object { $_.Scope } | Sort-Object -Unique)
    if ($scopes.Count -eq 1) { return [string]$scopes[0] }
    return 'Unknown'
}

function Get-SUWingetPackageInfo {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )

    $winget = Get-SUWingetExecutable
    $args = @(
        'show', '--id', [string]$Package.Id, '--exact', '--version', [string]$Package.Available,
        '--source', [string]$Package.Source, '--accept-source-agreements',
        '--disable-interactivity', '--output-locale', 'en-US'
    )
    $capture = Invoke-SUProcessCapture -FilePath $winget -Arguments $args -TimeoutSeconds ([int]$Config.winget.discoveryTimeoutSeconds)
    if ($capture.TimedOut) {
        return [pscustomobject]@{
            Ok             = $false
            Applicable     = $false
            InstallerTypes = @()
            SilentSafe     = $false
            Error          = 'winget_show_timeout'
            ProcessId      = $capture.ProcessId
        }
    }
    $types = New-Object 'System.Collections.Generic.List[string]'
    foreach ($line in ($capture.StdOut -split "`r?`n")) {
        if ($line -match '^\s*Installer Type:\s*(.+?)\s*$') {
            $type = $Matches[1].Trim().ToLowerInvariant()
            if (-not [string]::IsNullOrWhiteSpace($type) -and -not $types.Contains($type)) {
                $types.Add($type)
            }
        }
    }
    $applicable = -not ($capture.Combined -match '(?i)No applicable installer found')
    $allowed = @($Config.winget.allowedSilentInstallerTypes | ForEach-Object { ([string]$_).ToLowerInvariant() })
    $silentSafe = $false
    if ($applicable -and $types.Count -gt 0) {
        $silentSafe = $true
        foreach ($type in $types) {
            if ($type -eq 'null' -or $allowed -notcontains $type) {
                $silentSafe = $false
                break
            }
        }
    }
    return [pscustomobject]@{
        Ok             = ($capture.ExitCode -eq 0 -or $types.Count -gt 0 -or -not $applicable)
        Applicable     = $applicable
        InstallerTypes = @($types.ToArray())
        SilentSafe     = $silentSafe
        Error          = if ($capture.ExitCode -eq 0) { $null } else { "exit:$($capture.ExitCode)" }
        ProcessId      = $capture.ProcessId
    }
}

function Test-SUExclusion {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )

    foreach ($pattern in @($Config.winget.excludeIds)) {
        $wildcard = New-Object System.Management.Automation.WildcardPattern([string]$pattern, [System.Management.Automation.WildcardOptions]::IgnoreCase)
        if ($wildcard.IsMatch([string]$Package.Id)) {
            return 'excluded_id'
        }
    }
    foreach ($pattern in @($Config.winget.excludeNamePatterns)) {
        if ([string]$Package.Name -match [string]$pattern -or [string]$Package.Id -match [string]$pattern) {
            return 'system_component_or_driver'
        }
    }
    return $null
}

function Get-SUUpgradePlan {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath
    )

    $discovery = Get-SUWingetUpgrades -Config $Config -RootPath $RootPath
    if (-not $discovery.Ok) {
        return [pscustomobject]@{
            DiscoverySucceeded = $false
            DiscoveryErrorCode = $discovery.ErrorCode
            DiscoveryErrorText = $discovery.ErrorText
            All                 = @()
            Eligible            = @()
            Skipped             = @()
        }
    }

    $arp = @(Get-SUArpEntries)
    $all = New-Object 'System.Collections.Generic.List[object]'
    $eligible = New-Object 'System.Collections.Generic.List[object]'
    $skipped = New-Object 'System.Collections.Generic.List[object]'

    foreach ($package in @($discovery.Packages)) {
        $item = [pscustomobject]@{
            Name           = $package.Name
            Id             = $package.Id
            Source         = $package.Source
            Version        = $package.Version
            Available      = $package.Available
            Scope          = 'Unknown'
            InstallerTypes = @()
            SilentSafe     = $false
            Eligible       = $false
            Status         = 'skipped'
            ReasonCode     = $null
            Reason         = $null
        }

        $exclusion = Test-SUExclusion -Package $item -Config $Config
        if ($exclusion) {
            $item.ReasonCode = $exclusion
            $item.Reason = Get-SUText "reason.$exclusion"
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        $item.Scope = Resolve-SUPackageScope -Package $item -ArpEntries $arp
        if ([bool]$Config.winget.onlyUserScope -and $item.Scope -ne 'User') {
            if ($item.Scope -eq 'Machine') {
                $item.ReasonCode = 'scope_machine'
            }
            else {
                $item.ReasonCode = 'scope_unknown'
            }
            $item.Reason = Get-SUText "reason.$($item.ReasonCode)"
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        if ($item.Scope -eq 'Unknown' -and [bool]$Config.winget.skipUnknownScope) {
            $item.ReasonCode = 'scope_unknown'
            $item.Reason = Get-SUText "reason.$($item.ReasonCode)"
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        $info = Get-SUWingetPackageInfo -Package $item -Config $Config
        $item.InstallerTypes = @($info.InstallerTypes)
        $item.SilentSafe = [bool]$info.SilentSafe
        if (-not $info.Ok -or -not $info.Applicable) {
            $item.ReasonCode = if (-not $info.Applicable) { 'no_applicable_installer' } else { 'inspection_failed' }
            $item.Reason = Get-SUText "reason.$($item.ReasonCode)"
            $all.Add($item)
            $skipped.Add($item)
            continue
        }
        if ([bool]$Config.winget.skipUnsafeInstaller -and -not $info.SilentSafe) {
            $item.ReasonCode = 'unsafe_interactive_installer'
            $item.Reason = Get-SUText "reason.$($item.ReasonCode)"
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        $item.Eligible = $true
        $item.Status = 'eligible'
        $all.Add($item)
        $eligible.Add($item)
    }

    return [pscustomobject]@{
        DiscoverySucceeded = $true
        DiscoveryErrorCode = $null
        DiscoveryErrorText = $null
        All                 = @($all.ToArray())
        Eligible            = @($eligible.ToArray())
        Skipped             = @($skipped.ToArray())
    }
}

function Get-SUHighestVersionText {
    param([string[]]$Versions)
    $best = $null
    $bestParsed = $null
    foreach ($text in @($Versions | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)) {
        $parsed = $null
        try { $parsed = [version]($text -replace '[^0-9\.].*$', '') } catch { }
        if ($null -eq $best) {
            $best = $text
            $bestParsed = $parsed
        }
        elseif ($null -ne $parsed -and ($null -eq $bestParsed -or $parsed -gt $bestParsed) -and $parsed -ne $bestParsed) {
            $best = $text
            $bestParsed = $parsed
        }
        elseif ($null -ne $parsed -and $null -ne $bestParsed -and $parsed -eq $bestParsed -and [string]::CompareOrdinal($text, $best) -gt 0) {
            $best = $text
        }
    }
    return $best
}

function Get-SUInstalledVersionForScope {
    param(
        [Parameter(Mandatory = $true)][string]$DisplayName,
        [ValidateSet('User', 'Machine')][string]$Scope = 'User'
    )
    $entries = @(Get-SUArpEntries -Scopes @($Scope) | Where-Object {
        $_.DisplayName.Equals($DisplayName.Trim(), [StringComparison]::OrdinalIgnoreCase) -and
        -not [string]::IsNullOrWhiteSpace($_.DisplayVersion)
    })
    if ($entries.Count -eq 0) { return $null }
    return (Get-SUHighestVersionText -Versions @($entries | ForEach-Object { $_.DisplayVersion }))
}

function Get-SUExitCodeHex {
    param([int]$ExitCode)
    try {
        $unsigned = [BitConverter]::ToUInt32([BitConverter]::GetBytes($ExitCode), 0)
        return ('0x{0:X8}' -f $unsigned)
    }
    catch {
        return ('0x{0:X8}' -f ($ExitCode -band 0xFFFFFFFFL))
    }
}

function Get-SUErrorSummary {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $lines = @($Text -split "`r?`n" | ForEach-Object { ($_ -replace '[\x00-\x1F]', '').Trim() } | Where-Object {
        $_ -and $_ -notmatch '^[\-\\|/ ]+$' -and $_ -notmatch '^\s*[\d\.]+ [KMGT]?B\s+'
    })
    if ($lines.Count -eq 0) { return '' }
    $summary = ($lines | Select-Object -Last 3) -join ' | '
    if ($summary.Length -gt 1200) { $summary = $summary.Substring($summary.Length - 1200) }
    return $summary
}

function Invoke-SUPackageUpdate {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config,
        [switch]$Manual
    )

    Initialize-SUDirectories
    $winget = Get-SUWingetExecutable
    $args = @(
        'upgrade', '--id', [string]$Package.Id, '--exact', '--version', [string]$Package.ToVersion,
        '--source', [string]$Package.Source, '--scope', 'user', '--silent',
        '--accept-package-agreements', '--accept-source-agreements',
        '--disable-interactivity', '--output-locale', 'en-US'
    )
    $id = [Guid]::NewGuid().ToString('N')
    $stdoutPath = Join-Path (Get-SUPath 'temp') "winget-$id.out"
    $stderrPath = Join-Path (Get-SUPath 'temp') "winget-$id.err"
    $argumentString = ConvertTo-SUArgumentString -Arguments $args
    $startedAt = Get-SUNowUtcString
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process -FilePath $winget -ArgumentList $argumentString -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -ErrorAction Stop
    $pollMs = [math]::Max(100, [int]$Config.interruption.pollIntervalMilliseconds)
    $timeoutSeconds = [double]$Config.winget.packageTimeoutMinutes * 60.0
    $idleThresholdSeconds = [double]$Config.monitor.idleThresholdMinutes * 60.0
    $interrupted = $false
    $interruptReason = $null
    $timedOut = $false
    $safeCancelRequested = $false
    $safeCancelIds = @($Config.interruption.safeCancelPackageIds)

    while ($true) {
        try { [void]$process.Refresh() } catch { }
        if ($process.HasExited) { break }
        if ($watch.Elapsed.TotalSeconds -ge $timeoutSeconds) {
            $timedOut = $true
            break
        }

        if (-not $Manual -and -not $interrupted) {
            $control = Read-SUControl
            if ($control.stopRequested) {
                $interrupted = $true
                $interruptReason = 'stop_requested'
            }
            elseif ($control.manualPaused) {
                $interrupted = $true
                $interruptReason = 'pause_requested'
            }
            else {
                $idle = Get-SUIdleSeconds
                if ($null -eq $idle -or [double]$idle -lt $idleThresholdSeconds) {
                    $interrupted = $true
                    $interruptReason = 'user_active'
                }
            }
            if ($interrupted) {
                Write-SULog -Event 'user_interrupt_waiting' -Config $Config -Data @{
                    package_id = $Package.Id; process_id = $process.Id; reason = $interruptReason
                }
                if (($safeCancelIds -contains [string]$Package.Id)) {
                    $requested = $false
                    try { $requested = $process.CloseMainWindow() } catch { }
                    if ($requested) {
                        $safeCancelRequested = $true
                        Write-SULog -Event 'safe_cancel_requested' -Config $Config -Data @{ package_id = $Package.Id; process_id = $process.Id }
                    }
                }
            }
        }
        Start-Sleep -Milliseconds $pollMs
    }

    $exitCode = $null
    $combined = ''
    if (-not $timedOut) {
        try { $process.WaitForExit() } catch { }
        try { $exitCode = [int]$process.ExitCode } catch { }
        Start-Sleep -Milliseconds 150
        $stdout = Read-SUTextFileAuto -Path $stdoutPath
        $stderr = Read-SUTextFileAuto -Path $stderrPath
        $combined = ($stdout + "`n" + $stderr).Trim()
        Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
    }
    else {
        $combined = (Read-SUTextFileAuto -Path $stdoutPath) + "`n" + (Read-SUTextFileAuto -Path $stderrPath)
    }
    $endedAt = Get-SUNowUtcString

    $afterVersion = $null
    if (-not $timedOut) {
        $afterVersion = Get-SUInstalledVersionForScope -DisplayName ([string]$Package.Name) -Scope 'User'
    }

    $status = 'failed'
    $errorCode = $null
    if ($timedOut) {
        $errorCode = 'package_timeout'
    }
    elseif ($exitCode -eq 0) {
        if (-not [string]::IsNullOrWhiteSpace($afterVersion) -and
            $afterVersion.Equals([string]$Package.FromVersion, [StringComparison]::OrdinalIgnoreCase) -and
            -not ([string]$Package.FromVersion).Equals([string]$Package.ToVersion, [StringComparison]::OrdinalIgnoreCase)) {
            $errorCode = 'version_not_changed'
        }
        elseif ($combined -match '(?i)No applicable (update|installer) found') {
            $errorCode = 'no_applicable_update'
        }
        else {
            $status = 'success'
        }
    }
    else {
        $errorCode = 'winget_failed'
    }

    return [pscustomobject]@{
        Status              = $status
        ExitCode            = $exitCode
        ExitCodeHex         = if ($null -ne $exitCode) { Get-SUExitCodeHex -ExitCode $exitCode } else { $null }
        ErrorCode           = $errorCode
        ErrorText           = if ($status -eq 'success') { '' } else { Get-SUErrorSummary -Text $combined }
        FromVersion         = [string]$Package.FromVersion
        AfterVersion        = $afterVersion
        StartedAtUtc        = $startedAt
        EndedAtUtc          = $endedAt
        DurationSeconds     = [math]::Round($watch.Elapsed.TotalSeconds, 1)
        TimedOut            = $timedOut
        LeavingProcess      = $timedOut
        ProcessId           = $process.Id
        UserInterrupted     = $interrupted
        InterruptReason     = $interruptReason
        SafeCancelRequested = $safeCancelRequested
    }
}
