$script:SUElevationCancelledRequests = @{}
$script:SULastElevationCancelled = $false

function Get-SUElevationRequestKey {
    param(
        [string]$Command,
        [string[]]$Arguments = @(),
        [string]$ScriptPath
    )
    $normalizedCommand = ([string]$Command).ToLowerInvariant()
    $normalizedScript = [IO.Path]::GetFullPath($ScriptPath)
    $argumentText = [string]::Join([string][char]1, @($Arguments | ForEach-Object { [string]$_ }))
    return ($normalizedCommand + "`n" + $normalizedScript + "`n" + $argumentText)
}

function Test-SUElevated {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch {
        return $false
    }
}

function Test-SUAdminModeEnabled {
    param([object]$Config)
    if ($null -eq $Config) { return $false }
    $elevationProperty = $Config.PSObject.Properties['elevation']
    if ($null -eq $elevationProperty -or $null -eq $elevationProperty.Value) { return $false }
    $enabledProperty = $elevationProperty.Value.PSObject.Properties['enabled']
    if ($null -eq $enabledProperty) { return $false }
    if (-not ($enabledProperty.Value -is [bool])) { return $false }
    return [bool]$enabledProperty.Value
}

function Get-SUMonitorTaskRunLevel {
    param([object]$Config)
    if (Test-SUAdminModeEnabled -Config $Config) { return 'Highest' }
    return 'Limited'
}

function Invoke-SUStartProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$ArgumentList = '',
        [string]$Verb,
        [switch]$Wait,
        [switch]$PassThru
    )
    $parameters = @{ FilePath = $FilePath; ArgumentList = $ArgumentList }
    if (-not [string]::IsNullOrWhiteSpace($Verb)) { $parameters['Verb'] = $Verb }
    if ($Wait) { $parameters['Wait'] = $true }
    if ($PassThru) { $parameters['PassThru'] = $true }
    return (Start-Process @parameters)
}

function Test-SUUninstallNeedsElevation {
    param(
        [object]$Config,
        [object]$Metadata
    )
    if (-not (Test-SUAdminModeEnabled -Config $Config)) { return $false }
    if ($null -ne $Metadata) {
        $runLevelProperty = $Metadata.PSObject.Properties['runLevel']
        if ($null -ne $runLevelProperty -and ([string]$runLevelProperty.Value).Equals('Highest', [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    try {
        $taskName = 'SilentUpdate-Monitor'
        if ($null -ne $Metadata) {
            $nameProperty = $Metadata.PSObject.Properties['taskName']
            if ($null -ne $nameProperty -and -not [string]::IsNullOrWhiteSpace([string]$nameProperty.Value)) {
                $taskName = [string]$nameProperty.Value
            }
        }
        if (-not [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($taskName)) {
            $status = Get-SUTaskStatus -TaskName $taskName
            if ($null -ne $status -and [bool]$status.Exists -and ([string]$status.RunLevel).Equals('Highest', [StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
    }
    catch { }
    return $false
}

function Invoke-SUSelfElevate {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory = $true)][string]$ScriptPath
    )

    $script:SULastElevationCancelled = $false
    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('SilentUpdate-elevate-' + [Guid]::NewGuid().ToString('N'))
    $wrapperPath = Join-Path $tempRoot 'run-elevated.ps1'
    $outputPath = Join-Path $tempRoot 'output.txt'
    $exitPath = Join-Path $tempRoot 'exit.txt'

    $quoteLiteral = {
        param([string]$Value)
        return ("'" + $Value.Replace("'", "''") + "'")
    }
    $scriptLiteral = & $quoteLiteral $ScriptPath
    $commandLiteral = & $quoteLiteral $Command
    $argumentLiterals = @($Arguments | ForEach-Object { & $quoteLiteral ([string]$_) })
    $argumentListLiteral = if ($argumentLiterals.Count -gt 0) { '@(' + ($argumentLiterals -join ', ') + ')' } else { '@()' }
    $outputLiteral = & $quoteLiteral $outputPath
    $exitLiteral = & $quoteLiteral $exitPath

    $wrapperLines = @(
        "`$ErrorActionPreference = 'Continue'"
        "`$env:SILENTUPDATE_ELEVATED_CHILD = '1'"
        '$code = 1'
        'try {'
        "    `$lines = New-Object 'System.Collections.Generic.List[string]'"
        "    `$cliArguments = $argumentListLiteral"
        "    & $scriptLiteral $commandLiteral @cliArguments *>&1 | ForEach-Object { `$lines.Add(`$_.ToString()) }"
        '    $code = $LASTEXITCODE'
        '    if ($null -eq $code) { $code = 0 }'
        '    [IO.File]::WriteAllLines(' + $outputLiteral + ', $lines.ToArray(), (New-Object Text.UTF8Encoding($false)))'
        '}'
        'catch {'
        '    $code = 1'
        '    try {'
        '        [IO.File]::WriteAllText(' + $outputLiteral + ', ($_ | Out-String), (New-Object Text.UTF8Encoding($false)))'
        '    }'
        '    catch { }'
        '}'
        'if ($null -eq $code) { $code = 1 }'
        '    [IO.File]::WriteAllText(' + $exitLiteral + ', [string][int]$code, (New-Object Text.UTF8Encoding($false)))'
    )

    try {
        [void](New-Item -ItemType Directory -Path $tempRoot -Force)
        # Windows PowerShell 5.1 reads scripts without a BOM using the ANSI code page,
        # which corrupts non-ASCII script paths and arguments on Chinese systems.
        [IO.File]::WriteAllText($wrapperPath, ($wrapperLines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($true)))
        [IO.File]::WriteAllText($outputPath, '', (New-Object Text.UTF8Encoding($false)))

        $powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (-not (Test-Path -LiteralPath $powerShell)) {
            $powerShell = (Get-Command 'powershell.exe' -ErrorAction Stop).Source
        }
        $escapedWrapper = $wrapperPath.Replace('"', '\"')
        $processArgument = '-NoLogo -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $escapedWrapper + '"'

        $previousMarker = $env:SILENTUPDATE_ELEVATED_CHILD
        $env:SILENTUPDATE_ELEVATED_CHILD = '1'
        try {
            $process = Invoke-SUStartProcess -FilePath $powerShell -ArgumentList $processArgument -Verb 'RunAs' -Wait -PassThru
        }
        catch {
            $cancelled = $false
            $currentException = $_.Exception
            while ($null -ne $currentException) {
                if ($currentException -is [System.ComponentModel.Win32Exception] -and $currentException.NativeErrorCode -eq 1223) { $cancelled = $true; break }
                if (([string]$currentException.Message) -match '(?i)canceled|cancelled|1223') { $cancelled = $true; break }
                $currentException = $currentException.InnerException
            }
            if ($cancelled) {
                $script:SULastElevationCancelled = $true
                Write-Host (Get-SUText 'elevation.cancelled')
                return 2
            }
            Write-Host (Get-SUText 'elevation.failed' @([string]$_.Exception.Message))
            return 1
        }
        finally {
            if ($null -eq $previousMarker) { Remove-Item Env:\SILENTUPDATE_ELEVATED_CHILD -ErrorAction SilentlyContinue }
            else { $env:SILENTUPDATE_ELEVATED_CHILD = $previousMarker }
        }

        $exitCode = $null
        if (Test-Path -LiteralPath $exitPath) {
            $exitText = ([IO.File]::ReadAllText($exitPath, (New-Object Text.UTF8Encoding($false)))).Trim()
            $parsed = 0
            if ([int]::TryParse($exitText, [ref]$parsed)) { $exitCode = $parsed }
        }
        if ($null -eq $exitCode -and $null -ne $process) {
            try {
                if ($null -ne $process.ExitCode) { $exitCode = [int]$process.ExitCode }
            }
            catch { }
        }
        if ($null -eq $exitCode) { $exitCode = 1 }

        $outputText = ''
        if (Test-Path -LiteralPath $outputPath) {
            $outputText = [IO.File]::ReadAllText($outputPath, (New-Object Text.UTF8Encoding($false)))
        }
        if (-not [string]::IsNullOrEmpty($outputText)) {
            Write-Host ($outputText.TrimEnd("`r", "`n"))
        }
        if (-not (Test-Path -LiteralPath $exitPath) -and $exitCode -ne 0 -and [string]::IsNullOrEmpty($outputText)) {
            Write-Host (Get-SUText 'elevation.failed' @(('exit code ' + $exitCode)))
        }
        return [int]$exitCode
    }
    finally {
        if (Test-Path -LiteralPath $tempRoot) {
            try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

function Invoke-SUCommandElevation {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [string[]]$Arguments = @(),
        [string]$ScriptPath
    )
    if ($env:SILENTUPDATE_ELEVATED_CHILD -eq '1') { return $null }
    $normalizedCommand = ([string]$Command).ToLowerInvariant()
    if ($normalizedCommand -ne 'update' -and $normalizedCommand -ne 'uninstall') { return $null }

    $config = $null
    try { $config = Read-SUConfig } catch { return $null }
    if (-not (Test-SUAdminModeEnabled -Config $config)) { return $null }
    if (Test-SUElevated) { return $null }

    if ($normalizedCommand -eq 'uninstall') {
        $metadata = $null
        try { $metadata = Get-SUInstalledMetadata } catch { }
        if (-not (Test-SUUninstallNeedsElevation -Config $config -Metadata $metadata)) { return $null }
    }
    if ([string]::IsNullOrWhiteSpace($ScriptPath)) { return $null }
    $requestKey = Get-SUElevationRequestKey -Command $Command -Arguments $Arguments -ScriptPath $ScriptPath
    if ($script:SUElevationCancelledRequests.ContainsKey($requestKey)) {
        Write-Host (Get-SUText 'elevation.cancelled')
        return 2
    }
    $script:SULastElevationCancelled = $false
    $result = Invoke-SUSelfElevate -Command $Command -Arguments $Arguments -ScriptPath $ScriptPath
    if ($script:SULastElevationCancelled) {
        $script:SUElevationCancelledRequests[$requestKey] = $true
    }
    return $result
}
