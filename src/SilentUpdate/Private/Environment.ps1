function Get-SUDefaultRoot {
    return (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'SilentUpdate')
}

function Initialize-SUEnvironment {
    param(
        [Parameter(Mandatory = $true)][string]$RootPath,
        [string]$MessagesPath
    )

    $script:SURoot = [IO.Path]::GetFullPath($RootPath).TrimEnd('\')
    if ([string]::IsNullOrWhiteSpace($MessagesPath)) {
        $candidate = Join-Path $script:SURoot 'resources\messages.json'
        if (Test-Path -LiteralPath $candidate) {
            $MessagesPath = $candidate
        }
        else {
            $projectCandidate = Join-Path (Split-Path -Parent (Split-Path -Parent $script:SUModuleDir)) 'resources\messages.json'
            $MessagesPath = $projectCandidate
        }
    }
    $script:SUMessagesPath = [IO.Path]::GetFullPath($MessagesPath)
    $script:SUMessages = $null
}

function Get-SURootPath {
    if ([string]::IsNullOrWhiteSpace($script:SURoot)) {
        $fallback = Join-Path (Split-Path -Parent (Split-Path -Parent $script:SUModuleDir)) ''
        if (Test-Path -LiteralPath (Join-Path $fallback 'resources\messages.json')) {
            Initialize-SUEnvironment -RootPath $fallback
        }
        else {
            Initialize-SUEnvironment -RootPath (Get-SUDefaultRoot)
        }
    }
    return $script:SURoot
}

function Get-SUPath {
    param([Parameter(Mandatory = $true)][string]$Name)

    $root = Get-SURootPath
    switch ($Name.ToLowerInvariant()) {
        'root'       { return $root }
        'config'     { return (Join-Path $root 'config.json') }
        'state'      { return (Join-Path $root 'state.json') }
        'control'    { return (Join-Path $root 'control.json') }
        'history'    { return (Join-Path $root 'history.json') }
        'logs'       { return (Join-Path $root 'logs') }
        'logfile'    { return (Join-Path (Join-Path $root 'logs') 'silentupdate.log') }
        'modules'    { return (Join-Path $root 'modules') }
        'scripts'    { return (Join-Path $root 'scripts') }
        'resources'  { return (Join-Path $root 'resources') }
        'messages'   { return (Join-Path (Join-Path $root 'resources') 'messages.json') }
        'install'    { return (Join-Path $root 'install.json') }
        'temp'       { return (Join-Path $root 'tmp') }
    }
    throw "Unknown SilentUpdate path name: $Name"
}

function Test-SUMonitorSuspended {
    return [IO.File]::Exists((Join-Path (Get-SURootPath) 'monitor.suspended'))
}

function Initialize-SUDirectories {
    $root = Get-SURootPath
    foreach ($dir in @($root, (Get-SUPath 'logs'), (Get-SUPath 'temp'))) {
        if (-not (Test-Path -LiteralPath $dir)) {
            [void](New-Item -ItemType Directory -Path $dir -Force)
        }
    }
}

function Import-SUMessages {
    if ($null -ne $script:SUMessages) {
        return $script:SUMessages
    }

    $path = $script:SUMessagesPath
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) {
        $script:SUMessages = [pscustomobject]@{}
        return $script:SUMessages
    }

    $text = [IO.File]::ReadAllText($path, (New-Object Text.UTF8Encoding($false)))
    $script:SUMessages = $text | ConvertFrom-Json
    return $script:SUMessages
}

function Get-SUText {
    param(
        [Parameter(Mandatory = $true)][string]$Key,
        [object[]]$Arguments
    )

    $messages = Import-SUMessages
    $value = $null
    if ($null -ne $messages) {
        $prop = $messages.PSObject.Properties[$Key]
        if ($null -ne $prop) {
            $value = [string]$prop.Value
        }
    }
    if ($null -eq $value) {
        $value = $Key
    }
    if ($null -ne $Arguments -and $Arguments.Count -gt 0) {
        try {
            return ($value -f $Arguments)
        }
        catch {
            return $value
        }
    }
    return $value
}

function Get-SUNowUtcString {
    return [DateTime]::UtcNow.ToString('o')
}

function ConvertTo-SUUtcDate {
    param([object]$Value)
    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        return $null
    }
    try {
        if ($Value -is [DateTime]) {
            return ([DateTime]$Value).ToUniversalTime()
        }
        return [DateTimeOffset]::Parse([string]$Value).UtcDateTime
    }
    catch {
        return $null
    }
}

function Get-SULocalDateText {
    param([DateTime]$Time = (Get-Date))
    return $Time.ToLocalTime().ToString('yyyy-MM-dd')
}

function Format-SUDateText {
    param([object]$Value)
    $date = ConvertTo-SUUtcDate -Value $Value
    if ($null -eq $date) {
        return (Get-SUText 'common.none')
    }
    return $date.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
}

function Format-SUDurationText {
    param([int]$Seconds)
    if ($Seconds -lt 60) {
        return (Get-SUText 'common.seconds' @($Seconds))
    }
    if ($Seconds -lt 3600) {
        return (Get-SUText 'common.minutes_seconds' @([int]($Seconds / 60), ($Seconds % 60)))
    }
    return (Get-SUText 'common.hours_minutes' @([int]($Seconds / 3600), [int](($Seconds % 3600) / 60)))
}

function Read-SUJsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$AllowMissing
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        if ($AllowMissing) {
            return $null
        }
        throw "JSON file not found: $Path"
    }
    $text = $null
    $attempt = 0
    while ($true) {
        $stream = $null
        $reader = $null
        try {
            $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
            $reader = New-Object IO.StreamReader($stream, (New-Object Text.UTF8Encoding($false)), $true)
            $text = $reader.ReadToEnd()
            break
        }
        catch [IO.IOException] {
            $attempt++
            if ($attempt -ge 5) { throw }
            Start-Sleep -Milliseconds 30
        }
        finally {
            if ($null -ne $reader) { $reader.Dispose() }
            elseif ($null -ne $stream) { $stream.Dispose() }
        }
    }
    if ([string]::IsNullOrWhiteSpace($text)) {
        throw "JSON file is empty: $Path"
    }
    return ($text | ConvertFrom-Json)
}

function Write-SUJsonAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$Object,
        [int]$Depth = 12
    )

    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }
    $json = $Object | ConvertTo-Json -Depth $Depth
    $encoding = New-Object Text.UTF8Encoding($false)
    $temp = "$Path.tmp.$PID.$([Guid]::NewGuid().ToString('N'))"
    $attempt = 0
    try {
        [IO.File]::WriteAllText($temp, $json, $encoding)
        while ($true) {
            try {
                if (Test-Path -LiteralPath $Path) {
                    [IO.File]::Replace($temp, $Path, [NullString]::Value)
                }
                else {
                    [IO.File]::Move($temp, $Path)
                }
                break
            }
            catch [IO.IOException] {
                $attempt++
                if ($attempt -ge 12) { throw }
                Start-Sleep -Milliseconds 30
            }
        }
    }
    finally {
        if (Test-Path -LiteralPath $temp) {
            Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-SUStringHash {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text.ToLowerInvariant())
        $hash = $sha.ComputeHash($bytes)
        return (-join ($hash[0..5] | ForEach-Object { $_.ToString('x2') }))
    }
    finally {
        $sha.Dispose()
    }
}

function Get-SUScopedResourceName {
    param(
        [Parameter(Mandatory = $true)][string]$Kind,
        [string]$RootPath
    )
    $root = if ($RootPath) { [IO.Path]::GetFullPath($RootPath).TrimEnd('\') } else { Get-SURootPath }
    $defaultRoot = [IO.Path]::GetFullPath((Get-SUDefaultRoot)).TrimEnd('\')
    if ($root.Equals($defaultRoot, [StringComparison]::OrdinalIgnoreCase)) {
        return "Local\SilentUpdate.$Kind"
    }
    $suffix = Get-SUStringHash -Text $root
    return "Local\SilentUpdate.$Kind.$suffix"
}
