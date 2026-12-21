function Get-SUNormalizedPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    if ($full.Length -gt 3) {
        $full = $full.TrimEnd('\')
    }
    return $full
}

function Test-SUPathSameOrChild {
    param(
        [Parameter(Mandatory = $true)][string]$Parent,
        [Parameter(Mandatory = $true)][string]$Child
    )
    $parentPath = Get-SUNormalizedPath -Path $Parent
    $childPath = Get-SUNormalizedPath -Path $Child
    if ($parentPath.Equals($childPath, [StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    $prefix = if ($parentPath.EndsWith('\')) { $parentPath } else { $parentPath + '\' }
    return $childPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-SUProtectedRuntimePath {
    param([Parameter(Mandatory = $true)][string]$RuntimeRoot)

    $runtime = Get-SUNormalizedPath -Path $RuntimeRoot
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    $rawCandidates = @(
        [IO.Path]::GetPathRoot($runtime),
        [IO.Path]::GetTempPath(),
        [Environment]::GetFolderPath('Windows'),
        [Environment]::GetFolderPath('System'),
        [Environment]::GetFolderPath('CommonApplicationData'),
        [Environment]::GetFolderPath('UserProfile'),
        [Environment]::GetFolderPath('LocalApplicationData'),
        [Environment]::GetFolderPath('ApplicationData'),
        [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('MyDocuments'),
        [Environment]::GetFolderPath('ProgramFiles'),
        [Environment]::GetFolderPath('ProgramFilesX86')
    )
    $windowsDir = [Environment]::GetFolderPath('Windows')
    if (-not [string]::IsNullOrWhiteSpace($windowsDir)) {
        $rawCandidates += (Join-Path $windowsDir 'System32')
    }
    foreach ($raw in $rawCandidates) {
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        try {
            $candidate = Get-SUNormalizedPath -Path $raw
            if (-not $candidates.Contains($candidate)) { $candidates.Add($candidate) }
        }
        catch { }
    }

    $prefix = if ($runtime.EndsWith('\')) { $runtime } else { $runtime + '\' }
    foreach ($candidate in $candidates) {
        if ($candidate.Equals($runtime, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to modify protected path: $runtime"
        }
        if ($candidate.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to modify a parent of a protected path: $runtime"
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($windowsDir)) {
        $windowsPath = Get-SUNormalizedPath -Path $windowsDir
        if (Test-SUPathSameOrChild -Parent $windowsPath -Child $runtime) {
            throw "Refusing to modify a path inside the Windows directory: $runtime"
        }
    }
}

function Assert-SUNoReparsePoints {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return }
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        $attributes = [IO.File]::GetAttributes($current)
        if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to touch a reparse point inside the runtime: $current"
        }
        if (($attributes -band [IO.FileAttributes]::Directory) -ne 0) {
            foreach ($entry in [IO.Directory]::GetFileSystemEntries($current)) {
                $stack.Push($entry)
            }
        }
    }
}

function Read-SUInstallMetadataStrict {
    param([Parameter(Mandatory = $true)][string]$RuntimeRoot)

    $metadataPath = Join-Path $RuntimeRoot 'install.json'
    if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) {
        return $null
    }
    $metadata = $null
    try {
        $metadata = Read-SUJsonFile -Path $metadataPath
    }
    catch {
        throw 'install.json is missing or invalid; refusing to modify an unverified runtime directory.'
    }
    if ($null -eq $metadata -or [string]$metadata.product -ne 'SilentUpdate') {
        throw 'install.json is missing or invalid; refusing to remove an unverified runtime directory.'
    }
    $declared = [string]$metadata.runtimeRoot
    if ([string]::IsNullOrWhiteSpace($declared)) {
        throw 'install.json does not declare runtimeRoot; refusing to modify an unverified runtime directory.'
    }
    $declaredPath = $null
    try { $declaredPath = Get-SUNormalizedPath -Path $declared } catch { $declaredPath = $null }
    if ($null -eq $declaredPath -or -not $declaredPath.Equals($RuntimeRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'install.json runtimeRoot does not match target directory; refusing to modify an unverified runtime directory.'
    }
    return $metadata
}

function Assert-SUInstallTarget {
    param([Parameter(Mandatory = $true)][string]$RuntimeRoot)

    Assert-SUProtectedRuntimePath -RuntimeRoot $RuntimeRoot
    if (Test-Path -LiteralPath $RuntimeRoot) {
        $item = Get-Item -LiteralPath $RuntimeRoot -Force -ErrorAction Stop
        if (-not $item.PSIsContainer) {
            throw "Runtime root is not a directory: $RuntimeRoot"
        }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to install into a reparse point: $RuntimeRoot"
        }
        if (Test-Path -LiteralPath (Join-Path $RuntimeRoot 'install.json')) {
            [void](Read-SUInstallMetadataStrict -RuntimeRoot $RuntimeRoot)
        }
        else {
            $entries = @(Get-ChildItem -LiteralPath $RuntimeRoot -Force -ErrorAction Stop)
            if ($entries.Count -gt 0) {
                throw "Refusing to install into a non-empty directory that is not a SilentUpdate runtime: $RuntimeRoot"
            }
        }
    }
}

function Get-SUControlStopState {
    param([Parameter(Mandatory = $true)][string]$RuntimeRoot)
    Initialize-SUEnvironment -RootPath $RuntimeRoot
    $control = Read-SUControl
    return [pscustomobject]@{
        StopRequested        = [bool]$control.stopRequested
        StopRequestedAtUtc   = $control.stopRequestedAtUtc
        ManualPaused         = [bool]$control.manualPaused
        PauseUntilUtc        = $control.pauseUntilUtc
    }
}

function Set-SUControlStopState {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeRoot,
        [Parameter(Mandatory = $true)][bool]$StopRequested,
        [object]$StopRequestedAtUtc
    )
    Initialize-SUEnvironment -RootPath $RuntimeRoot
    $requested = $StopRequested
    $requestedAt = $StopRequestedAtUtc
    [void](Update-SUControl -Mutate {
        param($c)
        $c.stopRequested = $requested
        $c.stopRequestedAtUtc = $requestedAt
    })
}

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

function Assert-SUCliShimTarget {
    param([string]$CommandDirectory)
    if ([string]::IsNullOrWhiteSpace($CommandDirectory)) { return }
    if (Test-Path -LiteralPath $CommandDirectory) {
        $dirItem = Get-Item -LiteralPath $CommandDirectory -Force -ErrorAction Stop
        if (-not $dirItem.PSIsContainer) {
            throw "Command directory path is not a directory: $CommandDirectory"
        }
        $shimPath = Join-Path $CommandDirectory 'silentupdate.cmd'
        if (Test-Path -LiteralPath $shimPath) {
            $shimItem = Get-Item -LiteralPath $shimPath -Force -ErrorAction Stop
            if (($shimItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to overwrite a reparse point: $shimPath"
            }
            if ($shimItem.PSIsContainer) {
                throw "Refusing to overwrite a directory named silentupdate.cmd: $shimPath"
            }
            $existing = $null
            try { $existing = [IO.File]::ReadAllText($shimPath) } catch { $existing = $null }
            if ($null -eq $existing -or $existing -notmatch 'SilentUpdate CLI shim') {
                throw "Refusing to overwrite an existing command that does not belong to SilentUpdate: $shimPath"
            }
        }
    }
}

function Get-SUShimEntry {
    param([string]$RuntimeRoot)
    # Keep the default command file ASCII even on a non-ASCII Windows profile.
    if ($RuntimeRoot -eq (Join-Path $env:LOCALAPPDATA 'SilentUpdate')) {
        return '%LOCALAPPDATA%\SilentUpdate\scripts\silentupdate.ps1'
    }
    return (Join-Path $RuntimeRoot 'scripts\silentupdate.ps1').Replace('%', '%%')
}

function Write-SUCliShim {
    param(
        [Parameter(Mandatory = $true)][string]$CommandDirectory,
        [Parameter(Mandatory = $true)][string]$RuntimeRoot
    )
    Assert-SUCliShimTarget -CommandDirectory $CommandDirectory
    if (-not (Test-Path -LiteralPath $CommandDirectory)) {
        [void](New-Item -ItemType Directory -Path $CommandDirectory -Force)
    }
    $shimPath = Join-Path $CommandDirectory 'silentupdate.cmd'
    $entry = Get-SUShimEntry -RuntimeRoot $RuntimeRoot
    $content = @(
        '@echo off'
        'rem SilentUpdate CLI shim'
        'setlocal DisableDelayedExpansion'
        # Leave the batch context before PowerShell runs: uninstall can delete the shim
        # and cmd.exe returns the child exit code without trying to read another line.
        "(goto) 2>nul & `"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoLogo -NoProfile -ExecutionPolicy Bypass -File `"$entry`" %*"
    ) -join "`r`n"
    [IO.File]::WriteAllText($shimPath, $content + "`r`n", (New-Object Text.UTF8Encoding($false)))
    return $shimPath
}

function Copy-SURuntimeFiles {
    param(
        [Parameter(Mandatory = $true)][string]$SourceRoot,
        [Parameter(Mandatory = $true)][string]$RuntimeRoot
    )
    $source = Get-SUNormalizedPath -Path $SourceRoot
    $runtime = Get-SUNormalizedPath -Path $RuntimeRoot
    Assert-SUProtectedRuntimePath -RuntimeRoot $runtime
    if (Test-SUPathSameOrChild -Parent $runtime -Child $source) {
        throw 'SourceRoot must not be inside RuntimeRoot.'
    }
    if (Test-SUPathSameOrChild -Parent $source -Child $runtime) {
        throw 'RuntimeRoot must not be inside SourceRoot.'
    }
    $sourceModule = Join-Path (Join-Path $source 'src') 'SilentUpdate'
    $sourceScripts = Join-Path $source 'scripts'
    $sourceResources = Join-Path $source 'resources'
    foreach ($path in @($sourceModule, $sourceScripts, $sourceResources)) {
        if (-not (Test-Path -LiteralPath $path -PathType Container)) {
            throw "Installation source is incomplete: $path"
        }
    }

    if (Test-Path -LiteralPath $runtime) {
        $runtimeItem = Get-Item -LiteralPath $runtime -Force -ErrorAction Stop
        if (-not $runtimeItem.PSIsContainer) {
            throw "Runtime root is not a directory: $runtime"
        }
        if (($runtimeItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to update a reparse point inside the runtime: $runtime"
        }
    }

    $modulesDir = Join-Path $runtime 'modules'
    $destModule = Join-Path $modulesDir 'SilentUpdate'
    $destScripts = Join-Path $runtime 'scripts'
    $destResources = Join-Path $runtime 'resources'
    foreach ($dest in @($modulesDir, $destModule, $destScripts, $destResources)) {
        if (Test-Path -LiteralPath $dest) {
            $item = Get-Item -LiteralPath $dest -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to update a reparse point inside the runtime: $dest"
            }
            if (-not $item.PSIsContainer) {
                throw "Refusing to replace a non-directory runtime entry: $dest"
            }
            Assert-SUNoReparsePoints -Path $dest
        }
    }

    $createdRuntime = $false
    if (-not (Test-Path -LiteralPath $runtime)) {
        [void](New-Item -ItemType Directory -Path $runtime -Force)
        $createdRuntime = $true
    }

    $suffix = [Guid]::NewGuid().ToString('N')
    $staging = Join-Path $runtime ('.install-stage-' + $suffix)
    $backup = Join-Path $runtime ('.install-backup-' + $suffix)
    $keepBackup = $false
    try {
        [void](New-Item -ItemType Directory -Path (Join-Path $staging 'scripts') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $staging 'resources') -Force)
        Copy-Item -LiteralPath $sourceModule -Destination (Join-Path $staging 'SilentUpdate') -Recurse -Force
        Copy-Item -Path (Join-Path $sourceScripts '*') -Destination (Join-Path $staging 'scripts') -Recurse -Force
        Copy-Item -Path (Join-Path $sourceResources '*') -Destination (Join-Path $staging 'resources') -Recurse -Force
        Assert-SUNoReparsePoints -Path $staging

        [void](New-Item -ItemType Directory -Path $backup -Force)
        $pairs = @(
            @{ Dest = $destModule; Backup = (Join-Path $backup 'SilentUpdate'); Stage = (Join-Path $staging 'SilentUpdate') },
            @{ Dest = $destScripts; Backup = (Join-Path $backup 'scripts'); Stage = (Join-Path $staging 'scripts') },
            @{ Dest = $destResources; Backup = (Join-Path $backup 'resources'); Stage = (Join-Path $staging 'resources') }
        )
        $movedOld = New-Object 'System.Collections.Generic.List[object]'
        $placedNew = New-Object 'System.Collections.Generic.List[string]'
        try {
            foreach ($pair in $pairs) {
                if (Test-Path -LiteralPath $pair.Dest) {
                    Move-Item -LiteralPath $pair.Dest -Destination $pair.Backup -Force
                    $movedOld.Add($pair)
                }
            }
            if (-not (Test-Path -LiteralPath $modulesDir)) {
                [void](New-Item -ItemType Directory -Path $modulesDir -Force)
            }
            foreach ($pair in $pairs) {
                Move-Item -LiteralPath $pair.Stage -Destination $pair.Dest -Force
                $placedNew.Add($pair.Dest)
            }
        }
        catch {
            for ($i = $placedNew.Count - 1; $i -ge 0; $i--) {
                $placed = $placedNew[$i]
                if (Test-Path -LiteralPath $placed) {
                    try { Remove-Item -LiteralPath $placed -Recurse -Force -ErrorAction SilentlyContinue } catch { }
                }
            }
            $restoreFailed = $false
            for ($i = $movedOld.Count - 1; $i -ge 0; $i--) {
                $pair = $movedOld[$i]
                try {
                    $parent = Split-Path -Parent $pair.Dest
                    if (-not (Test-Path -LiteralPath $parent)) {
                        [void](New-Item -ItemType Directory -Path $parent -Force)
                    }
                    if (Test-Path -LiteralPath $pair.Backup) {
                        Move-Item -LiteralPath $pair.Backup -Destination $pair.Dest -Force
                    }
                }
                catch { $restoreFailed = $true }
            }
            if ($restoreFailed) { $keepBackup = $true }
            throw
        }
    }
    finally {
        if (-not $keepBackup) {
            if (Test-Path -LiteralPath $backup) {
                try { Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
        if (Test-Path -LiteralPath $staging) {
            try { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
        if ($createdRuntime -and (Test-Path -LiteralPath $runtime)) {
            try {
                if (@(Get-ChildItem -LiteralPath $runtime -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                    Remove-Item -LiteralPath $runtime -Force -ErrorAction SilentlyContinue
                }
            }
            catch { }
        }
    }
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

    $source = Get-SUNormalizedPath -Path $SourceRoot
    $runtime = Get-SUNormalizedPath -Path $RuntimeRoot
    if ($source.Equals($runtime, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'SourceRoot and RuntimeRoot must be different directories.'
    }
    if (Test-SUPathSameOrChild -Parent $runtime -Child $source) {
        throw 'SourceRoot must not be inside RuntimeRoot.'
    }
    if (Test-SUPathSameOrChild -Parent $source -Child $runtime) {
        throw 'RuntimeRoot must not be inside SourceRoot.'
    }
    foreach ($relative in @('src\SilentUpdate', 'scripts', 'resources')) {
        $required = Join-Path $source $relative
        if (-not (Test-Path -LiteralPath $required -PathType Container)) {
            throw "Installation source is incomplete: $required"
        }
    }
    Assert-SUInstallTarget -RuntimeRoot $runtime
    if (-not $NoTask) {
        $task = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
        if ($task -and -not (Test-SUMonitorTaskOwner -Task $task -RuntimeRoot $runtime)) {
            throw "Refusing to overwrite an unrelated scheduled task: $TaskName"
        }
    }

    $commandDirectoryWasProvided = -not [string]::IsNullOrWhiteSpace($CommandDirectory)
    if ($commandDirectoryWasProvided) {
        $CommandDirectory = Get-SUNormalizedPath -Path $CommandDirectory
        Assert-SUCliShimTarget -CommandDirectory $CommandDirectory
    }

    $metadataPath = Join-Path $runtime 'install.json'
    $existingMetadata = $null
    $existingConfig = $null
    if (Test-Path -LiteralPath $metadataPath) {
        $existingMetadata = Read-SUInstallMetadataStrict -RuntimeRoot $runtime
        # Reject incompatible settings before stopping the old monitor or replacing its files.
        Assert-SUNoReparsePoints -Path $runtime
        Initialize-SUEnvironment -RootPath $runtime
        $existingConfig = Read-SUConfig
    }
    if (-not $NoTask -and $null -ne $existingConfig -and (Test-SUAdminModeEnabled -Config $existingConfig) -and -not (Test-SUElevated)) {
        throw (Get-SUText 'error.elevation_required_install')
    }
    $stopWaitSeconds = 45
    if ($null -ne $existingMetadata -and $null -ne $existingMetadata.stopWaitSeconds) {
        $stopWaitSeconds = [int]$existingMetadata.stopWaitSeconds
    }

    Initialize-SUEnvironment -RootPath $source
    $needsControlRestore = $false
    $previousStop = $null
    try {
        if (Test-Path -LiteralPath (Join-Path $runtime 'control.json')) {
            $previousStop = Get-SUControlStopState -RuntimeRoot $runtime
            Set-SUControlStopState -RuntimeRoot $runtime -StopRequested $true -StopRequestedAtUtc (Get-SUNowUtcString)
            $needsControlRestore = $true
            Write-SULog -Event 'install_stop_existing' -Data @{ runtime_root = $runtime }
            if (-not (Wait-SUServiceQuiescent -RuntimeRoot $runtime -TimeoutSeconds $stopWaitSeconds)) {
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
        $needsControlRestore = $false
    }
    catch {
        if ($needsControlRestore -and $null -ne $previousStop) {
            try {
                Set-SUControlStopState -RuntimeRoot $runtime -StopRequested $previousStop.StopRequested -StopRequestedAtUtc $previousStop.StopRequestedAtUtc
            }
            catch { }
        }
        throw
    }

    if (-not $commandDirectoryWasProvided) {
        if (-not [string]::IsNullOrWhiteSpace([string]$config.install.commandDirectory)) {
            $CommandDirectory = Get-SUNormalizedPath -Path ([string]$config.install.commandDirectory)
        }
        else {
            $CommandDirectory = Get-SUNormalizedPath -Path (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps')
        }
    }
    $commandDirectoryExisted = Test-Path -LiteralPath $CommandDirectory
    $shimPath = Join-Path $CommandDirectory 'silentupdate.cmd'
    $shimExisted = Test-Path -LiteralPath $shimPath
    $shimPath = Write-SUCliShim -CommandDirectory $CommandDirectory -RuntimeRoot $runtime

    $configuredRunLevel = Get-SUMonitorTaskRunLevel -Config $config
    $elevatedMetadata = Test-SUAdminModeEnabled -Config $config
    $metadata = [pscustomobject]@{
        product         = 'SilentUpdate'
        schemaVersion   = 1
        version         = (Get-SUModuleVersion)
        runtimeRoot     = $runtime
        commandPath     = $shimPath
        taskName        = $TaskName
        taskPath        = '\'
        userId          = $UserId
        runLevel        = $configuredRunLevel
        elevated        = $elevatedMetadata
        installedAtUtc  = Get-SUNowUtcString
        stopWaitSeconds = [int]$config.install.stopWaitSeconds
    }

    $taskStatus = $null
    $started = $false
    if (-not $NoTask) {
        try {
            $taskStatus = Register-SUMonitorTask -RuntimeRoot $runtime -TaskName $TaskName -Config $config -UserId $UserId
        }
        catch {
            if ($null -eq $existingMetadata) {
                try {
                    [void](Unregister-SUMonitorTask -TaskName $TaskName -RuntimeRoot $runtime -Config $config)
                }
                catch { }
                if (-not $shimExisted -and (Test-Path -LiteralPath $shimPath)) {
                    try { Remove-Item -LiteralPath $shimPath -Force -ErrorAction SilentlyContinue } catch { }
                }
                if (-not $commandDirectoryExisted -and (Test-Path -LiteralPath $CommandDirectory) -and
                    @(Get-ChildItem -LiteralPath $CommandDirectory -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                    try { Remove-Item -LiteralPath $CommandDirectory -Force -ErrorAction SilentlyContinue } catch { }
                }
                if (Test-Path -LiteralPath $runtime) {
                    try { Remove-Item -LiteralPath $runtime -Recurse -Force -ErrorAction SilentlyContinue } catch { }
                }
            }
            throw
        }
        Write-SUJsonAtomic -Path $metadataPath -Object $metadata -Depth 6
        if (-not $SkipStart) {
            $current = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction Stop
            if ($current.State -ne 'Running') {
                Start-ScheduledTask -TaskName $TaskName -TaskPath '\'
                $started = $true
            }
        }
        $taskStatus = Get-SUTaskStatus -TaskName $TaskName
    }
    else {
        Write-SUJsonAtomic -Path $metadataPath -Object $metadata -Depth 6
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

    $runtime = Get-SUNormalizedPath -Path $RuntimeRoot
    Assert-SUProtectedRuntimePath -RuntimeRoot $runtime

    if (Test-Path -LiteralPath $runtime) {
        $runtimeItem = Get-Item -LiteralPath $runtime -Force -ErrorAction Stop
        if (-not $runtimeItem.PSIsContainer) {
            throw "Runtime root is not a directory: $runtime"
        }
        if (($runtimeItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to recursively remove a reparse point: $runtime"
        }
        Assert-SUNoReparsePoints -Path $runtime
    }

    $metadataPath = Join-Path $runtime 'install.json'
    $metadata = $null
    if (Test-Path -LiteralPath $metadataPath) {
        $metadata = Read-SUInstallMetadataStrict -RuntimeRoot $runtime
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

    $previousStop = Get-SUControlStopState -RuntimeRoot $runtime
    Set-SUControlStopState -RuntimeRoot $runtime -StopRequested $true -StopRequestedAtUtc (Get-SUNowUtcString)
    $restoreStopOnFailure = $true
    try {
        Write-SULog -Event 'uninstall_started' -Data @{ runtime_root = $runtime; task_name = $effectiveTaskName }
        if (-not (Wait-SUServiceQuiescent -RuntimeRoot $runtime -TimeoutSeconds $waitSeconds)) {
            throw (Get-SUText 'error.uninstall_busy' @($waitSeconds))
        }

        $taskRemoved = 0
        if (-not [string]::IsNullOrWhiteSpace($effectiveTaskName)) {
            $taskRemoved = Unregister-SUMonitorTask -TaskName $effectiveTaskName -RuntimeRoot $runtime -Config $null
        }

        $shimRemoved = $false
        if (-not [string]::IsNullOrWhiteSpace($shimPath) -and (Test-Path -LiteralPath $shimPath -PathType Leaf)) {
            try {
                $shimText = [IO.File]::ReadAllText($shimPath)
                $entry = Get-SUShimEntry -RuntimeRoot $runtime
                $oldEntry = Join-Path $runtime 'scripts\silentupdate.ps1'
                if ($shimText -match 'SilentUpdate CLI shim' -and
                    ($shimText.IndexOf($entry, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                     $shimText.IndexOf($oldEntry, [StringComparison]::OrdinalIgnoreCase) -ge 0)) {
                    Remove-Item -LiteralPath $shimPath -Force
                    $shimRemoved = $true
                }
            }
            catch { }
        }

        Assert-SUProtectedRuntimePath -RuntimeRoot $runtime
        $finalItem = Get-Item -LiteralPath $runtime -Force -ErrorAction Stop
        if (-not $finalItem.PSIsContainer) {
            throw "Runtime root is not a directory: $runtime"
        }
        if (($finalItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to recursively remove a reparse point: $runtime"
        }
        Assert-SUNoReparsePoints -Path $runtime
        [void](Read-SUInstallMetadataStrict -RuntimeRoot $runtime)
        Write-SULog -Event 'uninstall_complete' -Data @{ runtime_root = $runtime; task_name = $effectiveTaskName }
        Remove-Item -LiteralPath $runtime -Recurse -Force
        $restoreStopOnFailure = $false
    }
    catch {
        if ($restoreStopOnFailure -and (Test-Path -LiteralPath (Join-Path $runtime 'control.json'))) {
            try {
                Set-SUControlStopState -RuntimeRoot $runtime -StopRequested $previousStop.StopRequested -StopRequestedAtUtc $previousStop.StopRequestedAtUtc
            }
            catch { }
        }
        throw
    }

    return [pscustomobject]@{
        RuntimeRemoved = (-not (Test-Path -LiteralPath $runtime))
        TaskRemoved    = $taskRemoved
        ShimRemoved    = $shimRemoved
        AlreadyAbsent  = $false
        TaskName       = $effectiveTaskName
        RuntimeRoot    = $runtime
    }
}
