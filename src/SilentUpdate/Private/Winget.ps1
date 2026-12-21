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
        try {
            $process = Start-Process -FilePath $FilePath -ArgumentList $argumentString -WindowStyle Hidden -PassThru `
                -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -ErrorAction Stop
        }
        catch {
            $startError = $_.Exception.Message
            Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
            return [pscustomobject]@{
                ExitCode       = $null
                StdOut         = ''
                StdErr         = $startError
                Combined       = $startError
                TimedOut       = $false
                ProcessId      = $null
                LeakingProcess = $false
                Error          = $startError
            }
        }
        try { [void]$process.Handle } catch { }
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
        $exitCodeError = $null
        if (-not $timedOut) {
            try {
                $rawExitCode = $process.ExitCode
                if ($null -ne $rawExitCode) { $exitCode = [int]$rawExitCode }
                else { $exitCodeError = 'exit_code_unavailable' }
            }
            catch {
                $exitCodeError = $_.Exception.Message
            }
        }
        $captureError = $exitCodeError
        if ([string]::IsNullOrEmpty($captureError) -and $timedOut) { $captureError = $null }
        return [pscustomobject]@{
            ExitCode       = $exitCode
            StdOut         = $stdout
            StdErr         = $stderr
            Combined       = ($stdout + "`n" + $stderr).Trim()
            TimedOut       = $timedOut
            ProcessId      = $process.Id
            LeakingProcess = $timedOut
            Error          = $captureError
        }
    }
    finally {
        if ($null -ne $process) {
            $hasExited = $true
            try { $hasExited = [bool]$process.HasExited } catch { }
            if ($hasExited) {
                Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
            }
            $process.Dispose()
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

function Get-SUConfigPropertyValue {
    param(
        [object]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [object]$Default = $null
    )
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $Default
}

function Test-SUConfigPropertyExists {
    param(
        [object]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )
    if ($null -eq $Object) { return $false }
    if ($Object -is [System.Collections.IDictionary]) {
        return [bool]$Object.Contains($Name)
    }
    return ($null -ne $Object.PSObject.Properties[$Name])
}

function ConvertFrom-SUWingetUpgradeOutput {
    param([AllowEmptyString()][string]$Text)

    $packages = New-Object 'System.Collections.Generic.List[object]'
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }

    $normalized = [string]$Text
    $normalized = $normalized -replace '\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)', ''
    $normalized = $normalized -replace '\x1B\[[0-9;?]*[ -/]*[@-~]', ''
    $normalized = $normalized -replace '\x1B[@-_]', ''
    $normalized = $normalized -replace '\uFEFF', ''
    while ($normalized -match '[^\r\n\x08]\x08') {
        $normalized = $normalized -replace '[^\r\n\x08]\x08', ''
    }
    $normalized = $normalized -replace '\x08', ''
    $normalized = $normalized -replace "`t", '    '
    $lines = $normalized -split "[\r\n]+"

    $inTable = $false
    $headerPattern = '^(?i)(?:Name|\u540D\u79F0|\u540D\u7A31)\s+(?:Id|ID)\s+(?:Version|\u7248\u672C)\s+(?:Available|\u53EF\u7528(?:\u7248\u672C|\u66F4\u65B0)?)(?:\s+(?:Source|\u6E90|\u4F86\u6E90|\u6765\u6E90))?\s*$'
    $idPart = '[A-Za-z0-9][A-Za-z0-9_.+\-]*(?:\.[A-Za-z0-9_.+\-]+)+'
    $rowPattern = '^(?<name>.+?)\s+(?<id>' + $idPart + ')\s+(?<version>\S+)\s+(?<available>\S+)(?:\s+(?<source>\S+))?\s*$'
    foreach ($rawLine in $lines) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $headerCandidate = $line -replace '^[\-\|/\\\s]+', ''
        if ($headerCandidate -match $headerPattern) {
            $inTable = $true
            continue
        }
        if (-not $inTable) { continue }
        if ($line -match '^[\-\u2500\u2501=_]{3,}$') { continue }
        if ($line -match '(?i)^\d+\s+upgrades?\s+available\.?$') { continue }
        if ($line -match $rowPattern) {
            $sourceValue = $null
            if ($Matches['source']) { $sourceValue = $Matches['source'].Trim() }
            $packages.Add([pscustomobject]@{
                Name      = $Matches['name'].Trim()
                Id        = $Matches['id'].Trim()
                Version   = $Matches['version'].Trim()
                Available = $Matches['available'].Trim()
                Source    = $sourceValue
            })
        }
    }
    return @($packages.ToArray())
}

function Test-SUWingetNoUpdatesOutput {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $english = $Text -match '(?i)(no installed package|no applicable update|no applicable installer|no available upgrades?|no upgrades? (?:are )?available|no updates? (?:are )?available|no new (?:upgrades?|updates?)|no packages? (?:found|available)|no update found|nothing to update|already up[ -]?to[ -]?date)'
    if ($english) { return $true }
    $chinese = $Text -match '(\u627E\u4E0D\u5230\u4E0E\u8F93\u5165\u6761\u4EF6\u5339\u914D|\u672A\u627E\u5230\u4E0E\u8F93\u5165\u6761\u4EF6\u5339\u914D|\u6CA1\u6709\u53EF\u7528\u7684\u5347\u7EA7|\u6CA1\u6709\u53EF\u7528\u5347\u7EA7|\u6CA1\u6709\u53EF\u7528\u7684\u66F4\u65B0|\u6CA1\u6709\u53EF\u7528\u66F4\u65B0|\u672A\u627E\u5230\u53EF\u7528\u7684?(?:\u5347\u7EA7|\u66F4\u65B0)|\u65E0\u9700\u66F4\u65B0|\u6CA1\u6709\u627E\u5230(?:\u5DF2\u5B89\u88C5|\u4E0E\u8F93\u5165\u6761\u4EF6\u5339\u914D))'
    return [bool]$chinese
}

function Get-SUWingetUpgrades {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath
    )

    try {
        $winget = Get-SUWingetExecutable
    }
    catch {
        return [pscustomobject]@{
            Ok        = $false
            Packages  = @()
            ErrorCode = 'winget_discovery_failed'
            ErrorText = $_.Exception.Message
            ExitCode  = $null
        }
    }

    $wingetConfig = Get-SUConfigPropertyValue -Object $Config -Name 'winget'
    if (-not (Test-SUConfigPropertyExists -Object $wingetConfig -Name 'sources')) {
        $configuredSources = @('winget')
    }
    else {
        $configuredSources = @(Get-SUConfigPropertyValue -Object $wingetConfig -Name 'sources' | Where-Object {
            $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
        } | ForEach-Object { ([string]$_).Trim() })
    }
    if (-not (Test-SUConfigPropertyExists -Object $wingetConfig -Name 'excludedSources')) {
        $excludedSources = @('msstore')
    }
    else {
        $excludedSources = @(Get-SUConfigPropertyValue -Object $wingetConfig -Name 'excludedSources' | Where-Object {
            $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
        } | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() })
    }
    $sources = @($configuredSources | Where-Object { $excludedSources -notcontains ([string]$_).ToLowerInvariant() })
    if ($sources.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Packages = @(); ErrorCode = 'no_enabled_sources'; ErrorText = 'No winget source is enabled.'; ExitCode = $null }
    }
    $timeoutSeconds = [int](Get-SUConfigPropertyValue -Object $wingetConfig -Name 'discoveryTimeoutSeconds' -Default 180)
    if ($timeoutSeconds -lt 1) { $timeoutSeconds = 180 }

    $all = New-Object 'System.Collections.Generic.List[object]'
    $errors = New-Object 'System.Collections.Generic.List[string]'
    foreach ($source in $sources) {
        $args = @(
            'upgrade', '--include-unknown', '--source', [string]$source,
            '--accept-source-agreements', '--disable-interactivity', '--output-locale', 'en-US'
        )
        $capture = $null
        try {
            $capture = Invoke-SUProcessCapture -FilePath $winget -Arguments $args -TimeoutSeconds $timeoutSeconds
        }
        catch {
            $errors.Add("${source}:exception:$($_.Exception.Message)")
            continue
        }
        if ($null -eq $capture) {
            $errors.Add("${source}:no_capture")
            continue
        }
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
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text ([string]$capture.StdOut))
        $exitCode = $capture.ExitCode
        if ($exitCode -eq 0) {
            if ($parsed.Count -gt 0) {
                foreach ($package in $parsed) {
                    $package.Source = [string]$source
                    $all.Add($package)
                }
                continue
            }
            if (Test-SUWingetNoUpdatesOutput -Text ([string]$capture.Combined)) { continue }
            $errors.Add("${source}:unrecognized_output")
            continue
        }
        if ($null -ne $exitCode -and $parsed.Count -eq 0 -and (Test-SUWingetNoUpdatesOutput -Text ([string]$capture.Combined))) { continue }
        $detail = if ($null -eq $exitCode) { 'failed' } else { [string]$exitCode }
        if ($capture.PSObject.Properties['Error'] -and -not [string]::IsNullOrWhiteSpace([string]$capture.Error)) {
            $detail = "${detail} ($($capture.Error))"
        }
        $errors.Add("${source}:$detail")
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

    try {
        $winget = Get-SUWingetExecutable
    }
    catch {
        return [pscustomobject]@{
            Ok             = $false
            Applicable     = $false
            InstallerTypes = @()
            SilentSafe     = $false
            Error          = $_.Exception.Message
            ProcessId      = $null
        }
    }
    $args = @(
        'show', '--id', [string]$Package.Id, '--exact', '--version', [string]$Package.Available,
        '--source', [string]$Package.Source, '--accept-source-agreements',
        '--disable-interactivity', '--output-locale', 'en-US'
    )
    $capture = $null
    $showTimeout = [int](Get-SUConfigPropertyValue -Object (Get-SUConfigPropertyValue -Object $Config -Name 'winget') -Name 'discoveryTimeoutSeconds' -Default 180)
    if ($showTimeout -lt 1) { $showTimeout = 180 }
    try {
        $capture = Invoke-SUProcessCapture -FilePath $winget -Arguments $args -TimeoutSeconds $showTimeout
    }
    catch {
        return [pscustomobject]@{
            Ok             = $false
            Applicable     = $false
            InstallerTypes = @()
            SilentSafe     = $false
            Error          = $_.Exception.Message
            ProcessId      = $null
        }
    }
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
    $normalizedStdout = [string]$capture.StdOut
    $normalizedStdout = $normalizedStdout -replace '\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)', ''
    $normalizedStdout = $normalizedStdout -replace '\x1B\[[0-9;?]*[ -/]*[@-~]', ''
    $normalizedStdout = $normalizedStdout -replace '\x1B[@-_]', ''
    foreach ($line in ($normalizedStdout -split "[\r\n]+")) {
        if ($line -match '^\s*(?:Installer Type|\u5B89\u88C5\u7A0B\u5E8F\u7C7B\u578B)\s*[:\uFF1A]\s*(.+?)\s*$') {
            $type = $Matches[1].Trim().ToLowerInvariant()
            if (-not [string]::IsNullOrWhiteSpace($type) -and -not $types.Contains($type)) {
                $types.Add($type)
            }
        }
    }
    $applicable = -not ($capture.Combined -match '(?i)(No applicable installer found|\u627E\u4E0D\u5230\u9002\u7528\u7684\u5B89\u88C5\u7A0B\u5E8F|\u627E\u4E0D\u5230\u53EF\u7528\u7684\u5B89\u88C5\u7A0B\u5E8F|\u6CA1\u6709\u9002\u7528\u4E8E\u6B64\u7535\u8111\u7684\u5B89\u88C5\u7A0B\u5E8F)')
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
        Ok             = ($capture.ExitCode -eq 0 -or -not $applicable)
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

    $winget = Get-SUConfigPropertyValue -Object $Config -Name 'winget'
    $excludeIds = @(Get-SUConfigPropertyValue -Object $winget -Name 'excludeIds' | Where-Object {
        $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
    } | ForEach-Object { ([string]$_).Trim() })
    foreach ($pattern in $excludeIds) {
        $wildcard = New-Object System.Management.Automation.WildcardPattern($pattern, [System.Management.Automation.WildcardOptions]::IgnoreCase)
        if ($wildcard.IsMatch([string]$Package.Id)) {
            return 'excluded_id'
        }
    }
    $namePatterns = @(Get-SUConfigPropertyValue -Object $winget -Name 'excludeNamePatterns' | Where-Object {
        $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
    } | ForEach-Object { [string]$_ })
    foreach ($pattern in $namePatterns) {
        try {
            if ([string]$Package.Name -match $pattern -or [string]$Package.Id -match $pattern) {
                return 'system_component_or_driver'
            }
        }
        catch { continue }
    }
    return $null
}

function Test-SUPackageFilter {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [AllowEmptyString()][string]$Id,
        [AllowEmptyString()][string]$Name,
        [AllowEmptyString()][string]$Source
    )

    $winget = Get-SUConfigPropertyValue -Object $Config -Name 'winget'
    $sourceText = ([string]$Source).Trim()
    $excludedSources = @(Get-SUConfigPropertyValue -Object $winget -Name 'excludedSources' | Where-Object {
        $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
    } | ForEach-Object { ([string]$_).Trim() })
    foreach ($excluded in $excludedSources) {
        if ($excluded.Equals($sourceText, [StringComparison]::OrdinalIgnoreCase)) {
            return 'excluded_source'
        }
    }
    if (Test-SUConfigPropertyExists -Object $winget -Name 'sources') {
        $sources = @(Get-SUConfigPropertyValue -Object $winget -Name 'sources' | Where-Object {
            $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
        } | ForEach-Object { ([string]$_).Trim() })
        $sourceAllowed = $false
        if ($sources.Count -gt 0) {
            foreach ($configured in $sources) {
                if ($configured.Equals($sourceText, [StringComparison]::OrdinalIgnoreCase)) {
                    $sourceAllowed = $true
                    break
                }
            }
        }
        if (-not $sourceAllowed) { return 'excluded_source' }
    }

    $exclusion = Test-SUExclusion -Package ([pscustomobject]@{ Id = $Id; Name = $Name; Source = $Source }) -Config $Config
    if ($exclusion) { return $exclusion }

    $includeIds = @(Get-SUConfigPropertyValue -Object $winget -Name 'includeIds' | Where-Object {
        $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
    } | ForEach-Object { ([string]$_).Trim() })
    if ($includeIds.Count -gt 0) {
        $included = $false
        foreach ($pattern in $includeIds) {
            $wildcard = New-Object System.Management.Automation.WildcardPattern($pattern, [System.Management.Automation.WildcardOptions]::IgnoreCase)
            if ($wildcard.IsMatch([string]$Id)) {
                $included = $true
                break
            }
        }
        if (-not $included) { return 'not_included' }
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

        $filterReason = Test-SUPackageFilter -Config $Config -Id $item.Id -Name $item.Name -Source $item.Source
        if ($filterReason) {
            $item.ReasonCode = $filterReason
            $item.Reason = Get-SUText "reason.$filterReason"
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        $item.Scope = Resolve-SUPackageScope -Package $item -ArpEntries $arp
        $onlyUserScopeValue = Get-SUConfigPropertyValue -Object $Config.winget -Name 'onlyUserScope' -Default $true
        $skipUnknownScopeValue = Get-SUConfigPropertyValue -Object $Config.winget -Name 'skipUnknownScope' -Default $true
        $skipUnsafeInstallerValue = Get-SUConfigPropertyValue -Object $Config.winget -Name 'skipUnsafeInstaller' -Default $true
        $onlyUserScope = if ($null -eq $onlyUserScopeValue) { $true } else { [bool]$onlyUserScopeValue }
        $skipUnknownScope = if ($null -eq $skipUnknownScopeValue) { $true } else { [bool]$skipUnknownScopeValue }
        $skipUnsafeInstaller = if ($null -eq $skipUnsafeInstallerValue) { $true } else { [bool]$skipUnsafeInstallerValue }
        $elevationEnabled = Test-SUAdminModeEnabled -Config $Config
        if ($onlyUserScope -and -not $elevationEnabled -and $item.Scope -ne 'User') {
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

        if ($item.Scope -eq 'Unknown' -and $skipUnknownScope) {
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
            $item.ReasonCode = if (-not $info.Ok) { 'inspection_failed' } else { 'no_applicable_installer' }
            $item.Reason = Get-SUText "reason.$($item.ReasonCode)"
            $all.Add($item)
            $skipped.Add($item)
            continue
        }
        if ($skipUnsafeInstaller -and -not $info.SilentSafe) {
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
        DiscoveryErrorText = $discovery.ErrorText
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

function Get-SUPackageUpdateScope {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )
    if (-not (Test-SUAdminModeEnabled -Config $Config)) { return 'User' }
    $scope = ''
    if ($null -ne $Package.PSObject.Properties['Scope'] -and $null -ne $Package.Scope) {
        $scope = ([string]$Package.Scope).Trim()
    }
    if ($scope.Equals('Machine', [StringComparison]::OrdinalIgnoreCase)) { return 'Machine' }
    if ($scope.Equals('User', [StringComparison]::OrdinalIgnoreCase)) { return 'User' }
    return 'Unknown'
}

function Get-SUPackageUpdateArguments {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )
    $arguments = @(
        'upgrade', '--id', [string]$Package.Id, '--exact', '--version', [string]$Package.ToVersion,
        '--source', [string]$Package.Source
    )
    $scope = Get-SUPackageUpdateScope -Package $Package -Config $Config
    if ($scope -eq 'Machine') { $arguments += @('--scope', 'machine') }
    elseif ($scope -eq 'User') { $arguments += @('--scope', 'user') }
    $arguments += @(
        '--silent', '--accept-package-agreements', '--accept-source-agreements',
        '--disable-interactivity', '--output-locale', 'en-US'
    )
    return $arguments
}

function Get-SUInstalledVersionForPackage {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )
    if (-not (Test-SUAdminModeEnabled -Config $Config)) {
        return (Get-SUInstalledVersionForScope -DisplayName ([string]$Package.Name) -Scope 'User')
    }
    $scope = Get-SUPackageUpdateScope -Package $Package -Config $Config
    if ($scope -eq 'Machine') {
        return (Get-SUInstalledVersionForScope -DisplayName ([string]$Package.Name) -Scope 'Machine')
    }
    if ($scope -eq 'User') {
        return (Get-SUInstalledVersionForScope -DisplayName ([string]$Package.Name) -Scope 'User')
    }
    $versions = New-Object 'System.Collections.Generic.List[string]'
    $userVersion = Get-SUInstalledVersionForScope -DisplayName ([string]$Package.Name) -Scope 'User'
    if (-not [string]::IsNullOrWhiteSpace($userVersion)) { $versions.Add([string]$userVersion) }
    $machineVersion = Get-SUInstalledVersionForScope -DisplayName ([string]$Package.Name) -Scope 'Machine'
    if (-not [string]::IsNullOrWhiteSpace($machineVersion)) { $versions.Add([string]$machineVersion) }
    if ($versions.Count -eq 0) { return $null }
    return (Get-SUHighestVersionText -Versions $versions.ToArray())
}

function Start-SUWingetProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$ArgumentList,
        [Parameter(Mandatory = $true)][string]$RedirectStandardOutput,
        [Parameter(Mandatory = $true)][string]$RedirectStandardError
    )
    return (Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $RedirectStandardOutput -RedirectStandardError $RedirectStandardError -ErrorAction Stop)
}

function Invoke-SUPackageUpdate {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config,
        [switch]$Manual
    )

    Initialize-SUDirectories
    $winget = Get-SUWingetExecutable
    $args = @(Get-SUPackageUpdateArguments -Package $Package -Config $Config)
    $id = [Guid]::NewGuid().ToString('N')
    $stdoutPath = Join-Path (Get-SUPath 'temp') "winget-$id.out"
    $stderrPath = Join-Path (Get-SUPath 'temp') "winget-$id.err"
    $argumentString = ConvertTo-SUArgumentString -Arguments $args
    $startedAt = Get-SUNowUtcString
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $process = $null
    try {
        $process = Start-SUWingetProcess -FilePath $winget -ArgumentList $argumentString `
            -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
        try { [void]$process.Handle } catch { }
    }
    catch {
        $endedAt = Get-SUNowUtcString
        Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
        return [pscustomobject]@{
            Status              = 'failed'
            ExitCode            = $null
            ExitCodeHex         = $null
            ErrorCode           = 'winget_failed'
            ErrorText           = Get-SUErrorSummary -Text ([string]$_.Exception.Message)
            FromVersion         = [string]$Package.FromVersion
            AfterVersion        = $null
            StartedAtUtc        = $startedAt
            EndedAtUtc          = $endedAt
            DurationSeconds     = [math]::Round($watch.Elapsed.TotalSeconds, 1)
            TimedOut            = $false
            LeavingProcess      = $false
            ProcessId           = $null
            UserInterrupted     = $false
            InterruptReason     = $null
            SafeCancelRequested = $false
        }
    }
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
            elseif ([bool]$Config.safety.requireIdle) {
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
        try {
            $rawExitCode = $process.ExitCode
            if ($null -ne $rawExitCode) { $exitCode = [int]$rawExitCode }
        }
        catch { $exitCode = $null }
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
        $afterVersion = Get-SUInstalledVersionForPackage -Package $Package -Config $Config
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

    $processId = $process.Id
    $process.Dispose()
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
        ProcessId           = $processId
        UserInterrupted     = $interrupted
        InterruptReason     = $interruptReason
        SafeCancelRequested = $safeCancelRequested
    }
}
