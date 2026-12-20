function Get-SULogConfig {
    param([object]$Config)
    if ($null -ne $Config -and $null -ne $Config.logging) {
        return $Config.logging
    }
    try {
        return (Read-SUConfig).logging
    }
    catch {
        return [pscustomobject]@{ maxFileBytes = 2097152; maxFiles = 5 }
    }
}

function Invoke-SULogRotation {
    param(
        [Parameter(Mandatory = $true)][string]$LogFile,
        [Parameter(Mandatory = $true)][long]$MaxBytes,
        [Parameter(Mandatory = $true)][int]$MaxFiles
    )

    if (-not (Test-Path -LiteralPath $LogFile)) { return $false }
    $item = Get-Item -LiteralPath $LogFile -Force
    if ($item.Length -lt $MaxBytes) { return $false }

    $oldest = "$LogFile.$MaxFiles"
    if (Test-Path -LiteralPath $oldest) {
        Remove-Item -LiteralPath $oldest -Force -ErrorAction SilentlyContinue
    }
    for ($i = $MaxFiles - 1; $i -ge 1; $i--) {
        $source = "$LogFile.$i"
        $destination = "$LogFile.$($i + 1)"
        if (Test-Path -LiteralPath $source) {
            Move-Item -LiteralPath $source -Destination $destination -Force -ErrorAction SilentlyContinue
        }
    }
    Move-Item -LiteralPath $LogFile -Destination "$LogFile.1" -Force -ErrorAction SilentlyContinue
    return $true
}

function Write-SULog {
    param(
        [Parameter(Mandatory = $true)][string]$Event,
        [ValidateSet('DEBUG', 'INFO', 'WARN', 'ERROR')][string]$Level = 'INFO',
        [string]$Message,
        [hashtable]$Data,
        [object]$Config
    )

    try {
        $root = Get-SURootPath
        Initialize-SUDirectories
        $logConfig = Get-SULogConfig -Config $Config
        if ([string]::IsNullOrWhiteSpace($Message)) {
            $Message = Get-SUText "log.$Event"
            if ($Message -eq "log.$Event") { $Message = $Event }
        }
        if ($null -ne $Data -and $Data.Count -gt 0) {
            $pairs = foreach ($key in ($Data.Keys | Sort-Object)) {
                $value = $Data[$key]
                if ($null -eq $value) { $value = '' }
                "$key=$value"
            }
            $Message = "$Message | " + ($pairs -join ' ')
        }
        $line = '{0} [{1}] [{2}] {3}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'), $Level, $Event, $Message
        $logFile = Get-SUPath 'logfile'
        $lock = Enter-SUResourceLock -Kind 'Log' -TimeoutMilliseconds 5000
        if ($null -eq $lock) { return }
        try {
            if (Invoke-SULogRotation -LogFile $logFile -MaxBytes ([long]$logConfig.maxFileBytes) -MaxFiles ([int]$logConfig.maxFiles)) {
                Write-SULog -Event 'log_rotated' -Level 'INFO' -Config $Config -Data @{ max_bytes = [long]$logConfig.maxFileBytes; max_files = [int]$logConfig.maxFiles }
                return
            }
            [IO.File]::AppendAllText($logFile, $line + "`r`n", (New-Object Text.UTF8Encoding($false)))
        }
        finally {
            Exit-SUResourceLock -Lock $lock
        }
    }
    catch {
        # Logging must never take maintenance down.
    }
}

function Get-SULogTail {
    param([int]$Lines = 80)

    $logFile = Get-SUPath 'logfile'
    $files = New-Object 'System.Collections.Generic.List[string]'
    $directory = Split-Path -Parent $logFile
    if (Test-Path -LiteralPath $directory) {
        $rotated = Get-ChildItem -LiteralPath $directory -Filter ((Split-Path -Leaf $logFile) + '.*') -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '\.\d+$' } |
            Sort-Object { [int]($_.Name -replace '^.*\.', '') } -Descending
        foreach ($file in $rotated) {
            if (-not $files.Contains($file.FullName)) { $files.Add($file.FullName) }
        }
    }
    if (Test-Path -LiteralPath $logFile) {
        $files.Add($logFile)
    }

    $all = New-Object 'System.Collections.Generic.List[string]'
    foreach ($file in $files) {
        try {
            $fileLines = [IO.File]::ReadAllLines($file, (New-Object Text.UTF8Encoding($false)))
            foreach ($logLine in $fileLines) { $all.Add($logLine) }
        }
        catch { }
    }
    if ($all.Count -le $Lines) {
        return @($all)
    }
    $start = $all.Count - $Lines
    $result = New-Object 'System.Collections.Generic.List[string]'
    for ($i = $start; $i -lt $all.Count; $i++) { $result.Add($all[$i]) }
    return @($result)
}
