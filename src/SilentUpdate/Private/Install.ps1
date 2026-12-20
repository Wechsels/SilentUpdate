function Wait-SUServiceQuiescent {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeRoot,
        [int]$TimeoutSeconds = 45
    )
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        if ((Test-SUResourceLockAvailable -Kind 'Monitor' -RootPath $RuntimeRoot) -and
            (Test-SUResourceLockAvailable -Kind 'Maintenance' -RootPath $RuntimeRoot)) {
            return $true
        }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Write-SUCliShim {
    param(
        [Parameter(Mandatory = $true)][string]$CommandDirectory,
        [Parameter(Mandatory = $true)][string]$RuntimeRoot
    )
    if (-not (Test-Path -LiteralPath $CommandDirectory)) {
        [void](New-Item -ItemType Directory -Path $CommandDirectory -Force)
    }
    $shimPath = Join-Path $CommandDirectory 'silentupdate.cmd'
    $entry = Join-Path (Join-Path $RuntimeRoot 'scripts') 'silentupdate.ps1'
    $content = @(
        '@echo off'
        'rem SilentUpdate CLI shim'
        "`"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoLogo -NoProfile -ExecutionPolicy Bypass -File `"$entry`" %*"
        'exit /b %ERRORLEVEL%'
    ) -join "`r`n"
    [IO.File]::WriteAllText($shimPath, $content + "`r`n", (New-Object Text.UTF8Encoding($false)))
    return $shimPath
}

function Copy-SURuntimeFiles {
    param(
        [Parameter(Mandatory = $true)][string]$SourceRoot,
        [Parameter(Mandatory = $true)][string]$RuntimeRoot
    )
    $sourceModule = Join-Path (Join-Path $SourceRoot 'src') 'SilentUpdate'
    $sourceScripts = Join-Path $SourceRoot 'scripts'
    $sourceResources = Join-Path $SourceRoot 'resources'
    foreach ($path in @($sourceModule, $sourceScripts, $sourceResources)) {
        if (-not (Test-Path -LiteralPath $path)) {
            throw "Installation source is incomplete: $path"
        }
    }

    $destModule = Join-Path (Join-Path $RuntimeRoot 'modules') 'SilentUpdate'
    $destScripts = Join-Path $RuntimeRoot 'scripts'
    $destResources = Join-Path $RuntimeRoot 'resources'
    foreach ($dest in @((Join-Path $RuntimeRoot 'modules'), $destModule, $destScripts, $destResources)) {
        if (Test-Path -LiteralPath $dest) {
            $item = Get-Item -LiteralPath $dest -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to update a reparse point inside the runtime: $dest"
            }
        }
    }

    foreach ($dest in @($destModule, $destScripts, $destResources)) {
        if (Test-Path -LiteralPath $dest) {
            Remove-Item -LiteralPath $dest -Recurse -Force
        }
    }
    foreach ($dir in @($RuntimeRoot, (Join-Path $RuntimeRoot 'modules'), $destScripts, $destResources)) {
        if (-not (Test-Path -LiteralPath $dir)) {
            [void](New-Item -ItemType Directory -Path $dir -Force)
        }
    }
    Copy-Item -LiteralPath $sourceModule -Destination $destModule -Recurse -Force
    Copy-Item -Path (Join-Path $sourceScripts '*') -Destination $destScripts -Recurse -Force
    Copy-Item -Path (Join-Path $sourceResources '*') -Destination $destResources -Recurse -Force
}

function Install-SUDeployment {
    param(
        [Parameter(Mandatory = $true)][string]$SourceRoot,
        [Parameter(Mandatory = $true)][string]$RuntimeRoot,
        [string]$CommandDirectory,
        [string]$TaskName = 'SilentUpdate-Monitor',
        [string]$UserId = "$env:USERDOMAIN\$env:USERNAME",
        [switch]$NoTask,
        [switch]$SkipStart
    )

    $source = [IO.Path]::GetFullPath($SourceRoot).TrimEnd('\')
    $runtime = [IO.Path]::GetFullPath($RuntimeRoot).TrimEnd('\')
    if ($source.Equals($runtime, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'SourceRoot and RuntimeRoot must be different directories.'
    }
    $commandDirectoryWasProvided = -not [string]::IsNullOrWhiteSpace($CommandDirectory)
    if ($commandDirectoryWasProvided) {
        $CommandDirectory = [IO.Path]::GetFullPath($CommandDirectory).TrimEnd('\')
    }

    $metadataPath = Join-Path $runtime 'install.json'
    $existingMetadata = $null
    if (Test-Path -LiteralPath $metadataPath) {
        try { $existingMetadata = Read-SUJsonFile -Path $metadataPath } catch { }
    }
    $stopWaitSeconds = 45
    if ($null -ne $existingMetadata -and $null -ne $existingMetadata.stopWaitSeconds) {
        $stopWaitSeconds = [int]$existingMetadata.stopWaitSeconds
    }

    Initialize-SUEnvironment -RootPath $source
    if (Test-Path -LiteralPath (Join-Path $runtime 'control.json')) {
        Initialize-SUEnvironment -RootPath $runtime
        [void](Update-SUControl -Mutate {
            param($c)
            $c.stopRequested = $true
            $c.stopRequestedAtUtc = Get-SUNowUtcString
        })
        Write-SULog -Event 'install_stop_existing' -Data @{ runtime_root = $runtime }
        if (-not (Wait-SUServiceQuiescent -RuntimeRoot $runtime -TimeoutSeconds $stopWaitSeconds)) {
            [void](Update-SUControl -Mutate {
                param($c)
                $c.stopRequested = $false
                $c.stopRequestedAtUtc = $null
            })
            throw (Get-SUText 'error.install_busy' @($stopWaitSeconds))
        }
        Initialize-SUEnvironment -RootPath $source
    }

    Copy-SURuntimeFiles -SourceRoot $source -RuntimeRoot $runtime
    Initialize-SUEnvironment -RootPath $runtime
    Initialize-SUDirectories
    Write-SUDefaultConfigIfMissing
    $config = Read-SUConfig
    Initialize-SUStateFileIfMissing
    Initialize-SUControlIfMissing
    Initialize-SUHistoryFileIfMissing
    [void](Update-SUControl -Mutate {
        param($c)
        $c.stopRequested = $false
        $c.stopRequestedAtUtc = $null
    })

    if (-not $commandDirectoryWasProvided) {
        if (-not [string]::IsNullOrWhiteSpace([string]$config.install.commandDirectory)) {
            $CommandDirectory = [IO.Path]::GetFullPath([string]$config.install.commandDirectory).TrimEnd('\')
        }
        else {
            $CommandDirectory = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps')).TrimEnd('\')
        }
    }
    $shimPath = Write-SUCliShim -CommandDirectory $CommandDirectory -RuntimeRoot $runtime

    $metadata = [pscustomobject]@{
        product         = 'SilentUpdate'
        schemaVersion   = 1
        version         = '1.1.0'
        runtimeRoot     = $runtime
        commandPath     = $shimPath
        taskName        = $TaskName
        taskPath        = '\'
        userId          = $UserId
        installedAtUtc  = Get-SUNowUtcString
        stopWaitSeconds = [int]$config.install.stopWaitSeconds
    }
    Write-SUJsonAtomic -Path $metadataPath -Object $metadata -Depth 6

    $taskStatus = $null
    $started = $false
    if (-not $NoTask) {
        $taskStatus = Register-SUMonitorTask -RuntimeRoot $runtime -TaskName $TaskName -Config $config -UserId $UserId
        if (-not $SkipStart) {
            $current = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction Stop
            if ($current.State -ne 'Running') {
                Start-ScheduledTask -TaskName $TaskName -TaskPath '\'
                $started = $true
            }
        }
        $taskStatus = Get-SUTaskStatus -TaskName $TaskName
    }

    Write-SULog -Event 'installed' -Config $config -Data @{
        runtime_root = $runtime; command = $shimPath; task_name = $TaskName; task_enabled = (-not $NoTask)
    }
    return [pscustomobject]@{
        RuntimeRoot   = $runtime
        CommandPath   = $shimPath
        TaskName      = $TaskName
        TaskStatus    = $taskStatus
        Started       = $started
        ConfigPath    = Join-Path $runtime 'config.json'
    }
}

function Remove-SUDeployment {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeRoot,
        [string]$TaskName,
        [int]$WaitTimeoutSeconds = 45
    )

    $runtime = [IO.Path]::GetFullPath($RuntimeRoot).TrimEnd('\')
    $metadataPath = Join-Path $runtime 'install.json'
    $metadata = $null
    if (Test-Path -LiteralPath $metadataPath) {
        $metadata = Read-SUJsonFile -Path $metadataPath
    }
    if ($null -eq $metadata -or [string]$metadata.product -ne 'SilentUpdate') {
        if (-not (Test-Path -LiteralPath $runtime)) {
            $effectiveTaskName = if (-not [string]::IsNullOrWhiteSpace($TaskName)) { $TaskName } else { 'SilentUpdate-Monitor' }
            $taskRemoved = Unregister-SUMonitorTask -TaskName $effectiveTaskName -RuntimeRoot $runtime -Config $null
            return [pscustomobject]@{
                RuntimeRemoved = $false; TaskRemoved = $taskRemoved; ShimRemoved = $false
                AlreadyAbsent = $true; TaskName = $effectiveTaskName; RuntimeRoot = $runtime
            }
        }
        throw 'install.json is missing or invalid; refusing to remove an unverified runtime directory.'
    }

    if (-not [string]::IsNullOrWhiteSpace($TaskName)) {
        $effectiveTaskName = $TaskName
    }
    else {
        $effectiveTaskName = [string]$metadata.taskName
    }
    $shimPath = [string]$metadata.commandPath
    $waitSeconds = if ($WaitTimeoutSeconds -gt 0) { $WaitTimeoutSeconds } else { [int]$metadata.stopWaitSeconds }

    Initialize-SUEnvironment -RootPath $runtime
    [void](Update-SUControl -Mutate {
        param($c)
        $c.stopRequested = $true
        $c.stopRequestedAtUtc = Get-SUNowUtcString
    })
    Write-SULog -Event 'uninstall_started' -Data @{ runtime_root = $runtime; task_name = $effectiveTaskName }
    if (-not (Wait-SUServiceQuiescent -RuntimeRoot $runtime -TimeoutSeconds $waitSeconds)) {
        throw (Get-SUText 'error.uninstall_busy' @($waitSeconds))
    }

    $taskRemoved = 0
    if (-not [string]::IsNullOrWhiteSpace($effectiveTaskName)) {
        $taskRemoved = Unregister-SUMonitorTask -TaskName $effectiveTaskName -RuntimeRoot $runtime
    }

    $shimRemoved = $false
    if (-not [string]::IsNullOrWhiteSpace($shimPath) -and (Test-Path -LiteralPath $shimPath)) {
        try {
            $shimText = [IO.File]::ReadAllText($shimPath)
            if ($shimText -match 'SilentUpdate CLI shim' -and $shimText.IndexOf($runtime, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                Remove-Item -LiteralPath $shimPath -Force
                $shimRemoved = $true
            }
        }
        catch { }
    }

    Write-SULog -Event 'uninstall_complete' -Data @{ runtime_root = $runtime; task_name = $effectiveTaskName }

    $protected = @(
        [IO.Path]::GetPathRoot($runtime).TrimEnd('\'),
        ([Environment]::GetFolderPath('Windows')).TrimEnd('\'),
        ([Environment]::GetFolderPath('CommonApplicationData')).TrimEnd('\'),
        ([Environment]::GetFolderPath('UserProfile')).TrimEnd('\')
    )
    if ($protected -contains $runtime) {
        throw "Refusing to remove protected path: $runtime"
    }
    $runtimeItem = Get-Item -LiteralPath $runtime -Force -ErrorAction Stop
    if (($runtimeItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to recursively remove a reparse point: $runtime"
    }
    Remove-Item -LiteralPath $runtime -Recurse -Force

    return [pscustomobject]@{
        RuntimeRemoved = (-not (Test-Path -LiteralPath $runtime))
        TaskRemoved    = $taskRemoved
        ShimRemoved    = $shimRemoved
        AlreadyAbsent  = $false
        TaskName       = $effectiveTaskName
        RuntimeRoot    = $runtime
    }
}
