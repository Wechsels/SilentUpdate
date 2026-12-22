if ($env:SILENTUPDATE_UTF8 -eq '1') {
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
}

function ConvertTo-SULogSafeText {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    $text = [string]$Value
    $builder = New-Object System.Text.StringBuilder
    foreach ($character in $text.ToCharArray()) {
        $code = [int]$character
        if ($character -eq "`r") { [void]$builder.Append('\r') }
        elseif ($character -eq "`n") { [void]$builder.Append('\n') }
        elseif ($character -eq "`t") { [void]$builder.Append('\t') }
        elseif ($code -lt 0x20 -or $code -eq 0x7F) { [void]$builder.Append('\x' + $code.ToString('X2')) }
        else { [void]$builder.Append($character) }
    }
    $safe = $builder.ToString()
    if ($safe.Length -gt 16384) {
        $safe = $safe.Substring(0, 16384) + '...[truncated]'
    }
    return $safe
}

function Get-SULogConfig {
    param([object]$Config)
    $result = [pscustomobject]@{ maxFileBytes = [long]2097152; maxFiles = 5 }
    $logging = $null
    if ($null -ne $Config -and $Config -is [System.Management.Automation.PSCustomObject]) {
        $loggingProp = $Config.PSObject.Properties['logging']
        if ($null -ne $loggingProp -and $loggingProp.Value -is [System.Management.Automation.PSCustomObject]) {
            $logging = $loggingProp.Value
        }
    }
    if ($null -eq $logging) {
        try {
            $loaded = Read-SUConfig
            if ($null -ne $loaded -and $null -ne $loaded.PSObject.Properties['logging']) {
                $logging = $loaded.logging
            }
        }
        catch { $logging = $null }
    }
    if ($null -ne $logging -and $logging -is [System.Management.Automation.PSCustomObject]) {
        $bytesProp = $logging.PSObject.Properties['maxFileBytes']
        if ($null -ne $bytesProp -and (Test-SUConfigIntegerValue -Value $bytesProp.Value)) {
            $bytes = [long]$bytesProp.Value
            if ($bytes -ge 1024 -and $bytes -le 67108864) { $result.maxFileBytes = $bytes }
        }
        $filesProp = $logging.PSObject.Properties['maxFiles']
        if ($null -ne $filesProp -and (Test-SUConfigIntegerValue -Value $filesProp.Value)) {
            $files = [int]$filesProp.Value
            if ($files -ge 1 -and $files -le 100) { $result.maxFiles = $files }
        }
    }
    return $result
}

function Invoke-SULogRotation {
    param(
        [Parameter(Mandatory = $true)][string]$LogFile,
        [Parameter(Mandatory = $true)][long]$MaxBytes,
        [Parameter(Mandatory = $true)][int]$MaxFiles
    )

    if ($MaxFiles -lt 1) { $MaxFiles = 1 }
    if ($MaxFiles -gt 100) { $MaxFiles = 100 }
    if ($MaxBytes -lt 1024) { $MaxBytes = 1024 }
    if (-not (Test-Path -LiteralPath $LogFile)) { return 'none' }
    $item = Get-Item -LiteralPath $LogFile -Force -ErrorAction SilentlyContinue
    if ($null -eq $item -or $item.PSIsContainer) { return 'unsafe' }
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return 'unsafe' }
    if ($item.Length -lt $MaxBytes) { return 'none' }

    try {
        $oldest = "$LogFile.$MaxFiles"
        if (Test-Path -LiteralPath $oldest) {
            Remove-Item -LiteralPath $oldest -Force -ErrorAction Stop
        }
        for ($i = $MaxFiles - 1; $i -ge 1; $i--) {
            $source = "$LogFile.$i"
            $destination = "$LogFile.$($i + 1)"
            if (Test-Path -LiteralPath $source) {
                $sourceItem = Get-Item -LiteralPath $source -Force -ErrorAction SilentlyContinue
                if ($null -ne $sourceItem -and (($sourceItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                    Move-Item -LiteralPath $source -Destination $destination -Force -ErrorAction Stop
                }
            }
        }
        Move-Item -LiteralPath $LogFile -Destination "$LogFile.1" -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $LogFile) { return 'failed' }
        return 'rotated'
    }
    catch {
        return 'failed'
    }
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
        $safeEvent = ConvertTo-SULogSafeText -Value $Event
        $safeMessage = ConvertTo-SULogSafeText -Value $Message
        if ($null -ne $Data -and $Data.Count -gt 0) {
            $pairs = foreach ($key in ($Data.Keys | Sort-Object)) {
                $value = $Data[$key]
                if ($null -eq $value) { $value = '' }
                $safeKey = ConvertTo-SULogSafeText -Value $key
                if ($safeKey.Length -gt 128) { $safeKey = $safeKey.Substring(0, 128) }
                "$safeKey=$(ConvertTo-SULogSafeText -Value $value)"
            }
            $safeMessage = "$safeMessage | " + ($pairs -join ' ')
        }
        $line = '{0} [{1}] [{2}] {3}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'), $Level, $safeEvent, $safeMessage
        $logFile = Get-SUPath 'logfile'
        $existingLog = Get-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
        if ($null -ne $existingLog -and
            (($existingLog.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $existingLog.PSIsContainer)) {
            return
        }
        $lock = Enter-SUResourceLock -Kind 'Log' -TimeoutMilliseconds 5000
        if ($null -eq $lock) { return }
        try {
            $lockedLog = Get-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
            if ($null -ne $lockedLog -and
                (($lockedLog.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $lockedLog.PSIsContainer)) {
                return
            }
            $rotation = Invoke-SULogRotation -LogFile $logFile -MaxBytes ([long]$logConfig.maxFileBytes) -MaxFiles ([int]$logConfig.maxFiles)
            if ($rotation -eq 'unsafe') { return }
            $utf8 = New-Object Text.UTF8Encoding($false)
            if ($rotation -eq 'rotated') {
                $rotatedLine = '{0} [INFO] [log_rotated] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'), (ConvertTo-SULogSafeText -Value (Get-SUText 'log.log_rotated'))
                [IO.File]::AppendAllText($logFile, $rotatedLine + "`r`n", $utf8)
            }
            [IO.File]::AppendAllText($logFile, $line + "`r`n", $utf8)
        }
        finally {
            Exit-SUResourceLock -Lock $lock
        }
    }
    catch {
        # Logging must never take maintenance down.
    }
}

function Get-SUTransactionLogDirectory {
    return (Join-Path (Get-SUPath 'logs') 'transactions')
}

function Remove-SUOldTransactionLogs {
    param([int]$Keep = 60)
    try {
        $directory = Get-SUTransactionLogDirectory
        if (-not (Test-Path -LiteralPath $directory)) { return }
        $files = @(Get-ChildItem -LiteralPath $directory -Filter '*.log' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending)
        if ($files.Count -le $Keep) { return }
        foreach ($file in $files[$Keep..($files.Count - 1)]) {
            try { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
    catch { }
}

function Write-SUTransactionLog {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Body
    )
    # Per-run transcripts keep the complete raw WinGet output that the summary log cannot hold.
    try {
        $directory = Get-SUTransactionLogDirectory
        if (-not (Test-Path -LiteralPath $directory)) { [void](New-Item -ItemType Directory -Path $directory -Force) }
        $safeName = ($Name -replace '[^A-Za-z0-9\.\-]', '_')
        if ([string]::IsNullOrWhiteSpace($safeName)) { $safeName = 'transaction' }
        if ($safeName.Length -gt 80) { $safeName = $safeName.Substring(0, 80) }
        $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss-fff')
        $path = Join-Path $directory "$stamp-$safeName.log"
        [IO.File]::WriteAllText($path, $Body, (New-Object Text.UTF8Encoding($false)))
        Remove-SUOldTransactionLogs
        return $path
    }
    catch {
        return $null
    }
}

function Get-SUTransactionLogTail {
    param([int]$Lines = 200)
    if ($Lines -lt 1) { $Lines = 1 }
    if ($Lines -gt 100000) { $Lines = 100000 }

    $directory = Get-SUTransactionLogDirectory
    if (-not (Test-Path -LiteralPath $directory)) { return @() }
    try {
        $files = @(Get-ChildItem -LiteralPath $directory -Filter '*.log' -File -ErrorAction SilentlyContinue |
            Where-Object { ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0 } |
            Sort-Object -Property @{ Expression = { $_.LastWriteTimeUtc }; Ascending = $true },
                @{ Expression = { $_.Name }; Ascending = $true })
        if ($files.Count -eq 0) { return @() }

        # Walk newest -> oldest until we have enough lines, then restore chronological order and take the tail.
        # This keeps the newest transaction intact and never lets older files push it out.
        $chunks = New-Object 'System.Collections.Generic.List[object]'
        $collected = 0
        for ($fileIndex = $files.Count - 1; $fileIndex -ge 0; $fileIndex--) {
            $file = $files[$fileIndex]
            $fileLines = $null
            try {
                $fileLines = [IO.File]::ReadAllLines($file.FullName, (New-Object Text.UTF8Encoding($false)))
            }
            catch { $fileLines = $null }
            if ($null -eq $fileLines -or $fileLines.Length -eq 0) { continue }
            $chunks.Add([pscustomobject]@{ Name = $file.Name; Lines = $fileLines })
            $collected += $fileLines.Length
            if ($collected -ge $Lines) { break }
        }
        if ($chunks.Count -eq 0) { return @() }

        $all = New-Object 'System.Collections.Generic.List[string]'
        for ($chunkIndex = $chunks.Count - 1; $chunkIndex -ge 0; $chunkIndex--) {
            $chunk = $chunks[$chunkIndex]
            $prefix = '[' + $chunk.Name + '] '
            foreach ($line in $chunk.Lines) {
                $all.Add($prefix + $line)
            }
        }
        if ($all.Count -le $Lines) { return @($all) }
        $start = $all.Count - $Lines
        $result = New-Object 'System.Collections.Generic.List[string]'
        for ($i = $start; $i -lt $all.Count; $i++) { $result.Add($all[$i]) }
        return @($result)
    }
    catch {
        return @()
    }
}

function Get-SULogTail {
    param([int]$Lines = 80)
    if ($Lines -lt 1) { $Lines = 1 }
    if ($Lines -gt 10000) { $Lines = 10000 }

    $logFile = Get-SUPath 'logfile'
    $leafName = Split-Path -Leaf $logFile
    $files = New-Object 'System.Collections.Generic.List[string]'
    $rotatedFiles = New-Object 'System.Collections.Generic.List[object]'
    $directory = Split-Path -Parent $logFile
    try {
        if (Test-Path -LiteralPath $directory) {
            $pattern = $leafName + '.*'
            foreach ($candidate in @(Get-ChildItem -LiteralPath $directory -Filter $pattern -File -ErrorAction SilentlyContinue)) {
                if ($null -eq $candidate) { continue }
                if (($candidate.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if (-not $candidate.Name.StartsWith(($leafName + '.'), [StringComparison]::OrdinalIgnoreCase)) { continue }
                if ($candidate.Name.Length -le ($leafName.Length + 1)) { continue }
                $suffixText = $candidate.Name.Substring($leafName.Length + 1)
                $rotationIndex = 0
                if (-not [int]::TryParse($suffixText, [ref]$rotationIndex)) { continue }
                if ($rotationIndex -lt 1) { continue }
                $rotatedFiles.Add([pscustomobject]@{ Path = $candidate.FullName; Index = $rotationIndex })
            }
        }
    }
    catch { }
    foreach ($rotated in @($rotatedFiles | Sort-Object -Property Index -Descending)) {
        if (-not $files.Contains($rotated.Path)) { $files.Add($rotated.Path) }
    }
    if (Test-Path -LiteralPath $logFile) {
        $logItem = Get-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
        if ($null -ne $logItem -and (($logItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
            $files.Add($logFile)
        }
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
