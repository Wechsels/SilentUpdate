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

$script:SUProgressEnabled = $false
$script:SUProgressPackageStarted = 0
$script:SUProgressPackageTotal = 0

function Set-SUProgressMode {
    param([switch]$Enabled)
    $script:SUProgressEnabled = [bool]$Enabled
}

function Test-SUProgressEnabled {
    return [bool]$script:SUProgressEnabled
}

function Reset-SUProgressPackageCounter {
    param([int]$Total = 0)
    $script:SUProgressPackageStarted = 0
    $script:SUProgressPackageTotal = if ($Total -gt 0) { $Total } else { 0 }
}

function Write-SUProgressEvent {
    param(
        [Parameter(Mandatory = $true)][string]$Event,
        [hashtable]$Data = @{}
    )
    if (-not $script:SUProgressEnabled) { return }
    $json = $null
    try {
        $payload = [ordered]@{ event = $Event }
        foreach ($key in @($Data.Keys)) {
            $payload[[string]$key] = $Data[$key]
        }
        $json = ConvertTo-Json -InputObject ([pscustomobject]$payload) -Compress -Depth 6
    }
    catch { return }
    if ([string]::IsNullOrWhiteSpace($json)) { return }
    $line = 'SU-PROGRESS ' + $json
    $progressFile = [Environment]::GetEnvironmentVariable('SILENTUPDATE_PROGRESS_FILE')
    if (-not [string]::IsNullOrWhiteSpace($progressFile)) {
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($line + "`n")
            $stream = New-Object -TypeName IO.FileStream -ArgumentList @(
                $progressFile,
                [IO.FileMode]::Append,
                [IO.FileAccess]::Write,
                ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            )
            try {
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Flush()
            }
            finally { try { $stream.Dispose() } catch { } }
        }
        catch { }
    }
    try {
        [Console]::Error.WriteLine($line)
        [Console]::Error.Flush()
    }
    catch { }
}

function New-SUWingetProgressState {
    param(
        [AllowEmptyString()][string]$PackageId,
        [AllowEmptyString()][string]$Name,
        [AllowEmptyString()][string]$StdOutPath,
        [AllowEmptyString()][string]$StdErrPath,
        [int]$Index = 0,
        [int]$Total = 0
    )
    return [pscustomobject]@{
        PackageId      = $PackageId
        Name           = $Name
        Index          = $Index
        Total          = $Total
        Phase          = 'preparing'
        Indeterminate  = $true
        Percent        = $null
        Message        = ''
        LastSignature  = ''
        LastEmittedUtc = [DateTime]::MinValue
        StdOutPath     = $StdOutPath
        StdErrPath     = $StdErrPath
        StdOutOffset   = [long]0
        StdErrOffset   = [long]0
        StdOutBuffer   = ''
        StdErrBuffer   = ''
    }
}

function Read-SUWingetProgressChunk {
    param(
        [AllowEmptyString()][string]$Path,
        [long]$Offset = 0
    )
    if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return @{ Text = ''; Offset = $Offset }
    }
    $stream = $null
    try {
        $stream = New-Object -TypeName IO.FileStream -ArgumentList @(
            $Path,
            [IO.FileMode]::Open,
            [IO.FileAccess]::Read,
            ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        )
        $length = $stream.Length
        if ($Offset -gt $length) { $Offset = $length }
        if ($length -le $Offset) { return @{ Text = ''; Offset = $Offset } }
        [void]$stream.Seek($Offset, [IO.SeekOrigin]::Begin)
        $remaining = [int]([Math]::Min([long]($length - $Offset), [long]65536))
        if ($remaining -le 0) { return @{ Text = ''; Offset = $Offset } }
        $buffer = New-Object byte[] $remaining
        $read = 0
        while ($read -lt $remaining) {
            $count = $stream.Read($buffer, $read, $remaining - $read)
            if ($count -le 0) { break }
            $read += $count
        }
        return @{
            Text   = [Text.Encoding]::UTF8.GetString($buffer, 0, $read)
            Offset = $Offset + $read
        }
    }
    catch {
        return @{ Text = ''; Offset = $Offset }
    }
    finally {
        if ($null -ne $stream) { try { $stream.Dispose() } catch { } }
    }
}

function ConvertTo-SUWingetByteProgressPercent {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $match = [regex]::Match(
        $Text,
        '^(?:[\u2580-\u259F\s]*)(\d+(?:\.\d+)?)\s*(B|KB|MB|GB|TB)\s*/\s*(\d+(?:\.\d+)?)\s*(B|KB|MB|GB|TB)\s*$',
        [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $match.Success) { return $null }
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    $current = 0.0
    $total = 0.0
    if (-not [double]::TryParse($match.Groups[1].Value, [Globalization.NumberStyles]::Float, $invariant, [ref]$current)) { return $null }
    if (-not [double]::TryParse($match.Groups[3].Value, [Globalization.NumberStyles]::Float, $invariant, [ref]$total)) { return $null }
    if ($current -lt 0 -or $total -le 0) { return $null }
    $factors = @{
        B = 1.0; KB = 1024.0; MB = 1048576.0; GB = 1073741824.0; TB = 1099511627776.0
    }
    $unitCurrent = $match.Groups[2].Value.ToUpperInvariant()
    $unitTotal = $match.Groups[4].Value.ToUpperInvariant()
    if (-not $factors.ContainsKey($unitCurrent) -or -not $factors.ContainsKey($unitTotal)) { return $null }
    $currentBytes = $current * $factors[$unitCurrent]
    $totalBytes = $total * $factors[$unitTotal]
    if ($totalBytes -le 0) { return $null }
    $ratio = $currentBytes / $totalBytes
    if ([double]::IsNaN($ratio) -or [double]::IsInfinity($ratio)) { return $null }
    $percent = [int][math]::Floor(($ratio * 100.0) + 0.000001)
    if ($percent -lt 0) { $percent = 0 }
    if ($percent -gt 100) { $percent = 100 }
    return $percent
}

function Update-SUWingetProgressLine {
    param(
        [Parameter(Mandatory = $true)][object]$State,
        [AllowEmptyString()][string]$Line
    )
    if ([string]::IsNullOrEmpty($Line)) { return }
    $clean = Remove-SUAnsiText -Text $Line
    $clean = ($clean -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', '') -replace '\s+', ' '
    $clean = $clean.Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return }
    if ($clean -match '^[\-\\|/]+$') { return }
    if ($clean.Length -gt 200) { $clean = $clean.Substring(0, 200) }

    $phase = [string]$State.Phase
    $indeterminate = [bool]$State.Indeterminate
    $percent = $State.Percent
    $message = $clean
    $changed = $false

    if ($clean -match '(?i)(successfully installed|successfully upgraded|installed successfully)') {
        $phase = 'verifying'
        $indeterminate = $true
        $percent = $null
        $changed = $true
    }
    elseif ($clean -match '(?i)\b(installing|starting package|starting installer|extracting|configuring|registering)\b') {
        $phase = 'installing'
        $indeterminate = $true
        $percent = $null
        $changed = $true
    }
    elseif ($clean -match '(?i)\b(downloading|download)\b' -or $clean -match '\b\d+(?:\.\d+)?\s*[KMGT]?B\s*/\s*\d+(?:\.\d+)?\s*[KMGT]?B\b') {
        $phase = 'downloading'
        $indeterminate = $true
        $percent = $null
        $changed = $true
    }

    $percentMatch = [regex]::Match($clean, '(?<!\d)(\d{1,3})\s*%')
    if ($percentMatch.Success) {
        $parsedPercent = [int]$percentMatch.Groups[1].Value
        if ($parsedPercent -ge 0 -and $parsedPercent -le 100) {
            if ($phase -eq 'preparing') { $phase = 'downloading' }
            if ($phase -ne 'verifying') {
                $indeterminate = $false
                $percent = $parsedPercent
                $changed = $true
            }
        }
    }
    elseif ($null -ne ($bytePercent = ConvertTo-SUWingetByteProgressPercent -Text $clean)) {
        if ($phase -eq 'preparing') { $phase = 'downloading' }
        if ($phase -ne 'verifying') {
            $indeterminate = $false
            $percent = [int]$bytePercent
            $changed = $true
        }
    }
    elseif ($clean -notmatch '(?i)(error|failed|0x[0-9a-f]{6,})') {
        # Plain status lines without a numeric percentage stay indeterminate.
        if ($changed) {
            $indeterminate = $true
            $percent = $null
        }
    }

    if (-not $changed) { return }
    if ($phase -eq [string]$State.Phase -and $indeterminate -eq [bool]$State.Indeterminate -and $null -eq $percent -and $null -eq $State.Percent) {
        # Same indeterminate phase repeated; avoid noisy duplicate events.
        return
    }
    $signature = $phase + '|' + ([string][bool]$indeterminate) + '|' + $(if ($null -eq $percent) { '' } else { [string]$percent })
    if ($signature -eq [string]$State.LastSignature) { return }
    $now = [DateTime]::UtcNow
    $phaseChanged = ($phase -ne [string]$State.Phase) -or ($indeterminate -ne [bool]$State.Indeterminate) -or ($percent -ne $State.Percent)
    if (-not $phaseChanged -and (($now - $State.LastEmittedUtc).TotalMilliseconds -lt 150)) { return }

    $State.Phase = $phase
    $State.Indeterminate = $indeterminate
    $State.Percent = $percent
    $State.Message = $message
    $State.LastSignature = $signature
    $State.LastEmittedUtc = $now
    Write-SUProgressEvent -Event 'package_progress' -Data @{
        packageId     = [string]$State.PackageId
        name          = [string]$State.Name
        phase         = $phase
        indeterminate = [bool]$indeterminate
        percent       = $percent
        message       = $message
        index         = [int]$State.Index
        total         = [int]$State.Total
    }
}

function Read-SUWingetProgressOutput {
    param(
        [AllowNull()][object]$State,
        [switch]$Flush
    )
    if ($null -eq $State -or -not $script:SUProgressEnabled) { return }
    foreach ($streamName in @('StdOut', 'StdErr')) {
        $pathProperty = $streamName + 'Path'
        $offsetProperty = $streamName + 'Offset'
        $bufferProperty = $streamName + 'Buffer'
        $path = [string]$State.$pathProperty
        $offset = [long]$State.$offsetProperty
        $chunk = Read-SUWingetProgressChunk -Path $path -Offset $offset
        if ($chunk.Offset -ne $offset) { $State.$offsetProperty = [long]$chunk.Offset }
        $buffer = [string]$State.$bufferProperty
        if (-not [string]::IsNullOrEmpty($chunk.Text)) {
            $buffer += [string]$chunk.Text
            $parts = [regex]::Split($buffer, "\r\n|\r|\n")
            if ($parts.Count -le 1) {
                $State.$bufferProperty = $buffer
            }
            else {
                for ($i = 0; $i -lt ($parts.Count - 1); $i++) {
                    Update-SUWingetProgressLine -State $State -Line ([string]$parts[$i])
                }
                $State.$bufferProperty = [string]$parts[$parts.Count - 1]
            }
        }
        if ($Flush) {
            $pending = [string]$State.$bufferProperty
            if (-not [string]::IsNullOrWhiteSpace($pending)) {
                Update-SUWingetProgressLine -State $State -Line $pending
            }
            $State.$bufferProperty = ''
        }
    }
}

function Stop-SUWingetProcessTree {
    param([object]$Process)
    if ($null -eq $Process) { return $false }
    $processId = 0
    try { $processId = [int]$Process.Id } catch { $processId = 0 }
    try {
        if (Get-Command -Name 'Stop-SUProcessTree' -ErrorAction SilentlyContinue) {
            Stop-SUProcessTree -Process $Process
        }
    }
    catch { }
    if ($processId -gt 0) {
        try {
            if (-not $Process.HasExited) {
                $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                if (Test-Path -LiteralPath $taskkill -PathType Leaf) {
                    & $taskkill /PID $processId /T /F 2>&1 | Out-Null
                }
            }
        }
        catch { }
    }
    try { [void]$Process.WaitForExit(5000) } catch { }
    try { [void]$Process.Refresh(); return (-not [bool]$Process.HasExited) } catch { return $false }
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
        $leaking = $false
        if ($timedOut) {
            $stillRunning = Stop-SUWingetProcessTree -Process $process
            $leaking = [bool]$stillRunning
        }
        else {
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
            ProcessId      = if ($leaking) { $process.Id } else { $null }
            LeakingProcess = $leaking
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
    # Delegates to the shared resolver so PATH hijacking of winget.exe is rejected.
    return (Resolve-SUWingetExecutablePath)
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

function Get-SUWingetCharWidth {
    param([char]$Char)
    $code = [int]$Char
    if ($code -lt 0x20 -or ($code -ge 0x7F -and $code -lt 0xA0)) { return 0 }
    if (($code -ge 0x1100 -and $code -le 0x115F) -or
        ($code -ge 0x2E80 -and $code -le 0xA4CF -and $code -ne 0x303F) -or
        ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
        ($code -ge 0xF900 -and $code -le 0xFAFF) -or
        ($code -ge 0xFE30 -and $code -le 0xFE4F) -or
        ($code -ge 0xFF00 -and $code -le 0xFF60) -or
        ($code -ge 0xFFE0 -and $code -le 0xFFE6)) { return 2 }
    return 1
}

function Get-SUWingetDisplayColumn {
    param([AllowEmptyString()][string]$Line, [int]$Index)
    if ([string]::IsNullOrEmpty($Line) -or $Index -le 0) { return 0 }
    $limit = [Math]::Min($Index, $Line.Length)
    $column = 0
    for ($i = 0; $i -lt $limit; $i++) { $column += Get-SUWingetCharWidth -Char $Line[$i] }
    return $column
}

function Get-SUWingetDisplaySlice {
    param(
        [AllowEmptyString()][string]$Line,
        [int]$StartColumn,
        [int]$EndColumn
    )
    if ([string]::IsNullOrEmpty($Line)) { return '' }
    $builder = New-Object System.Text.StringBuilder
    $column = 0
    foreach ($ch in $Line.ToCharArray()) {
        $width = Get-SUWingetCharWidth -Char $ch
        if ($width -le 0) {
            if ($column -ge $StartColumn -and $column -lt $EndColumn) { [void]$builder.Append($ch) }
            continue
        }
        if ($column -ge $EndColumn) { break }
        if ($column -ge $StartColumn -and ($column + $width) -le $EndColumn) {
            [void]$builder.Append($ch)
        }
        $column += $width
    }
    return $builder.ToString().Trim()
}

function Test-SUWingetDisplayBoundary {
    param([AllowEmptyString()][string]$Line, [int]$Column)
    if ([string]::IsNullOrEmpty($Line) -or $Column -lt 0) { return $false }
    $column = 0
    $previousWasSpace = $true
    foreach ($ch in $Line.ToCharArray()) {
        $width = Get-SUWingetCharWidth -Char $ch
        if ($width -le 0) { continue }
        if ($column -eq $Column) {
            if (-not $previousWasSpace) { return $false }
            return (-not [char]::IsWhiteSpace($ch))
        }
        if ($column -lt $Column -and ($column + $width) -gt $Column) { return $false }
        if (($column + $width) -le $Column) { $previousWasSpace = [char]::IsWhiteSpace($ch) }
        $column += $width
        if ($column -gt $Column) { return $false }
    }
    return $false
}

function Test-SUWingetPackageId {
    param([AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    $text = $Value.Trim()
    if ($text -notmatch '^[A-Za-z0-9][A-Za-z0-9_.+\-]*$') { return $false }
    if ($text -notmatch '[A-Za-z]') { return $false }
    if ($text.Contains('.')) {
        if ($text.StartsWith('.') -or $text.EndsWith('.') -or $text.Contains('..')) { return $false }
        return $true
    }
    if ($text -match '^[A-Za-z0-9]{12}$') {
        return [bool]($text -cmatch '[0-9A-Z]')
    }
    return $false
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
    $hasSourceColumn = $false
    $headerColumns = $null
    $headerPattern = '^(?i)(?:Name|\u540D\u79F0|\u540D\u7A31)\s+(?:Id|ID)\s+(?:Version|\u7248\u672C)\s+(?:Available|\u53EF\u7528(?:\u7248\u672C|\u66F4\u65B0)?)(?:\s+(?:Source|\u6E90|\u4F86\u6E90|\u6765\u6E90))?\s*$'
    $sourceHeaderPattern = '(?i)\s+(?:Source|\u6E90|\u4F86\u6E90|\u6765\u6E90)\s*$'
    $summaryPattern = '^\d+\s+(?:upgrades?\s+available|\u4E2A\u5347\u7EA7\u53EF\u7528)[\.\u3002]?$'
    $footerPattern = '(?i)(?:^\d+\s+packages?\b|^\d+\s+upgrades?\s+available\b|version number (?:that )?cannot be determined|cannot be determined|^the following (?:packages?|applications?)\b|^no installed package\b)'
    $fieldPattern = '^(?:(?:<=|>=|<|>|=|~)\s+)?\S+$'
    $comparatorPattern = '^(?:<=|>=|<|>|=|~)$'
    $sourcePattern = '^\S+$'

    foreach ($rawLine in $lines) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $headerCandidate = $line -replace '^[\-\|/\\\s]+', ''
        if ($headerCandidate -match $headerPattern) {
            $inTable = $true
            $hasSourceColumn = [bool]($headerCandidate -match $sourceHeaderPattern)
            $headerMatches = [regex]::Matches($headerCandidate, '\S+')
            if (($hasSourceColumn -and $headerMatches.Count -ge 5) -or (-not $hasSourceColumn -and $headerMatches.Count -ge 4)) {
                $starts = New-Object 'System.Collections.Generic.List[int]'
                foreach ($match in $headerMatches) {
                    $starts.Add((Get-SUWingetDisplayColumn -Line $headerCandidate -Index $match.Index))
                }
                $headerColumns = @($starts.ToArray())
            }
            else {
                $headerColumns = $null
            }
            continue
        }
        if (-not $inTable) { continue }
        if ($line -match '^[\-\u2500\u2501=_]{3,}$') { continue }
        if ($line -match $summaryPattern -or $line -match $footerPattern) {
            $inTable = $false
            continue
        }

        $parsedPackage = $null
        if ($null -ne $headerColumns -and $headerColumns.Count -ge 4) {
            $idStart = [int]$headerColumns[1]
            $versionStart = [int]$headerColumns[2]
            $availableStart = [int]$headerColumns[3]
            $sourceStart = if ($hasSourceColumn -and $headerColumns.Count -ge 5) { [int]$headerColumns[4] } else { -1 }
            $aligned = (Test-SUWingetDisplayBoundary -Line $line -Column $idStart) -and
                (Test-SUWingetDisplayBoundary -Line $line -Column $versionStart) -and
                (Test-SUWingetDisplayBoundary -Line $line -Column $availableStart)
            if ($aligned -and $hasSourceColumn) {
                $aligned = ($sourceStart -ge 0) -and (Test-SUWingetDisplayBoundary -Line $line -Column $sourceStart)
            }
            if ($aligned) {
                $nameText = Get-SUWingetDisplaySlice -Line $line -StartColumn 0 -EndColumn $idStart
                $idText = Get-SUWingetDisplaySlice -Line $line -StartColumn $idStart -EndColumn $versionStart
                $versionText = Get-SUWingetDisplaySlice -Line $line -StartColumn $versionStart -EndColumn $availableStart
                $sourceTextValue = $null
                if ($hasSourceColumn) {
                    $availableText = Get-SUWingetDisplaySlice -Line $line -StartColumn $availableStart -EndColumn $sourceStart
                    $sourceTextValue = Get-SUWingetDisplaySlice -Line $line -StartColumn $sourceStart -EndColumn ([int]::MaxValue)
                    if ([string]::IsNullOrWhiteSpace($sourceTextValue)) { $sourceTextValue = $null }
                }
                else {
                    $availableText = Get-SUWingetDisplaySlice -Line $line -StartColumn $availableStart -EndColumn ([int]::MaxValue)
                }
                $fieldsValid = (-not [string]::IsNullOrWhiteSpace($nameText)) -and
                    (Test-SUWingetPackageId -Value $idText) -and
                    ($versionText -match $fieldPattern) -and
                    ($availableText -match $fieldPattern) -and
                    ($null -eq $sourceTextValue -or $sourceTextValue -match $sourcePattern)
                if ($fieldsValid) {
                    $parsedPackage = [pscustomobject]@{
                        Name      = $nameText
                        Id        = $idText
                        Version   = $versionText
                        Available = $availableText
                        Source    = $sourceTextValue
                    }
                }
            }
        }

        if ($null -eq $parsedPackage) {
            $tokens = @($line -split '\s+')
            $modes = if ($hasSourceColumn) { @('source', 'nosource') } else { @('nosource') }
            foreach ($mode in $modes) {
                if ($null -ne $parsedPackage) { break }
                $working = $tokens
                $sourceTextValue = $null
                if ($mode -eq 'source') {
                    if ($working.Count -lt 5) { continue }
                    $sourceTextValue = [string]$working[$working.Count - 1]
                    if ($sourceTextValue -notmatch $sourcePattern) { continue }
                    $working = @($working[0..($working.Count - 2)])
                }
                if ($working.Count -lt 4) { continue }
                for ($availableCount = 1; $availableCount -le 2; $availableCount++) {
                    if ($null -ne $parsedPackage) { break }
                    if ($working.Count -lt ($availableCount + 3)) { continue }
                    $availableStartToken = $working.Count - $availableCount
                    if ($availableCount -eq 2 -and $working[$availableStartToken] -notmatch $comparatorPattern) { continue }
                    $availableText = (@($working[$availableStartToken..($working.Count - 1)]) -join ' ')
                    if ($availableText -notmatch $fieldPattern) { continue }
                    for ($versionCount = 1; $versionCount -le 2; $versionCount++) {
                        if ($working.Count -lt ($availableCount + $versionCount + 2)) { continue }
                        $versionStartToken = $availableStartToken - $versionCount
                        if ($versionCount -eq 2 -and $working[$versionStartToken] -notmatch $comparatorPattern) { continue }
                        $idTokenIndex = $versionStartToken - 1
                        if ($idTokenIndex -lt 1) { continue }
                        $idText = [string]$working[$idTokenIndex]
                        if (-not (Test-SUWingetPackageId -Value $idText)) { continue }
                        $versionText = (@($working[$versionStartToken..($availableStartToken - 1)]) -join ' ')
                        if ($versionText -notmatch $fieldPattern) { continue }
                        $nameText = (@($working[0..($idTokenIndex - 1)]) -join ' ')
                        if ([string]::IsNullOrWhiteSpace($nameText)) { continue }
                        $parsedPackage = [pscustomobject]@{
                            Name      = $nameText
                            Id        = $idText
                            Version   = $versionText
                            Available = $availableText
                            Source    = $sourceTextValue
                        }
                        break
                    }
                }
            }
        }

        if ($null -ne $parsedPackage) { $packages.Add($parsedPackage) }
    }
    return @($packages.ToArray())
}

function Test-SUWingetNoUpdatesOutput {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $english = $Text -match '(?i)(no installed package|no applicable update|no applicable installer|no newer (?:package )?versions?|no available upgrades?|no upgrades? (?:are )?available|no updates? (?:are )?available|no new (?:upgrades?|updates?)|no packages? (?:found|available|matching)|no update found|nothing to update|already up[ -]?to[ -]?date)'
    if ($english) { return $true }
    $chinese = $Text -match '(\u627E\u4E0D\u5230\u4E0E\u8F93\u5165\u6761\u4EF6\u5339\u914D|\u672A\u627E\u5230\u4E0E\u8F93\u5165\u6761\u4EF6\u5339\u914D|\u6CA1\u6709\u53EF\u7528\u7684\u5347\u7EA7|\u6CA1\u6709\u53EF\u7528\u5347\u7EA7|\u6CA1\u6709\u53EF\u7528\u7684\u66F4\u65B0|\u6CA1\u6709\u53EF\u7528\u66F4\u65B0|\u672A\u627E\u5230\u53EF\u7528\u7684?(?:\u5347\u7EA7|\u66F4\u65B0)|\u65E0\u9700\u66F4\u65B0|\u6CA1\u6709\u627E\u5230(?:\u5DF2\u5B89\u88C5|\u4E0E\u8F93\u5165\u6761\u4EF6\u5339\u914D)|\u5DF2\u662F\u6700\u65B0(?:\u7248\u672C)?|\u65E0\u53EF\u7528\u66F4\u65B0)'
    return [bool]$chinese
}

function Test-SUWingetSourceAgreementRequired {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return [bool]($Text -match '(?i)(requires? (?:that )?you .*accept|must accept .*agreement|need to .*accept .*agreement|view and accept .*agreement|source agreements? (?:have|were|are) not (?:been )?(?:accepted|agreed)|agreements? .* not .* (?:accepted|agreed)|agreements? have not been accepted|0x8A150046|-1978335162)')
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
        $rawSources = @('winget')
    }
    else {
        $rawSources = @(Get-SUConfigPropertyValue -Object $wingetConfig -Name 'sources')
    }
    $configuredSources = New-Object 'System.Collections.Generic.List[string]'
    $seenSources = @{}
    foreach ($rawSource in $rawSources) {
        if ($null -eq $rawSource) { continue }
        $sourceName = ([string]$rawSource).Trim()
        if ([string]::IsNullOrWhiteSpace($sourceName)) { continue }
        $sourceKey = $sourceName.ToLowerInvariant()
        if ($seenSources.ContainsKey($sourceKey)) { continue }
        $seenSources[$sourceKey] = $true
        $configuredSources.Add($sourceName)
    }

    $excludedKeys = @{}
    if (Test-SUConfigPropertyExists -Object $wingetConfig -Name 'excludedSources') {
        foreach ($rawExcluded in @(Get-SUConfigPropertyValue -Object $wingetConfig -Name 'excludedSources')) {
            if ($null -eq $rawExcluded) { continue }
            $excludedName = ([string]$rawExcluded).Trim().ToLowerInvariant()
            if ([string]::IsNullOrWhiteSpace($excludedName)) { continue }
            $excludedKeys[$excludedName] = $true
        }
    }

    $sources = New-Object 'System.Collections.Generic.List[string]'
    foreach ($sourceName in $configuredSources) {
        if ($excludedKeys.ContainsKey($sourceName.ToLowerInvariant())) { continue }
        $sources.Add($sourceName)
    }
    if ($sources.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Packages = @(); ErrorCode = 'no_enabled_sources'; ErrorText = 'No winget source is enabled.'; ExitCode = $null }
    }

    $timeoutSeconds = 180
    $timeoutValue = Get-SUConfigPropertyValue -Object $wingetConfig -Name 'discoveryTimeoutSeconds' -Default 180
    if ($null -ne $timeoutValue) {
        try { $timeoutSeconds = [int]$timeoutValue } catch { $timeoutSeconds = 180 }
    }
    if ($timeoutSeconds -lt 1) { $timeoutSeconds = 180 }

    $all = New-Object 'System.Collections.Generic.List[object]'
    $errors = New-Object 'System.Collections.Generic.List[string]'
    $successfulSources = 0
    $anyTimeout = $false
    $timedOutProcessId = $null
    foreach ($source in $sources) {
        $sourceText = [string]$source
        $sourceArgs = @('upgrade', '--include-unknown', '--source', $sourceText)
        if ($sourceText.Equals('winget', [StringComparison]::OrdinalIgnoreCase)) {
            $sourceArgs += '--accept-source-agreements'
        }
        $sourceArgs += @('--disable-interactivity', '--output-locale', 'en-US')
        $capture = $null
        try {
            $capture = Invoke-SUProcessCapture -FilePath $winget -Arguments $sourceArgs -TimeoutSeconds $timeoutSeconds
        }
        catch {
            $errors.Add("${sourceText}:exception:$($_.Exception.Message)")
            continue
        }
        if ($null -eq $capture) {
            $errors.Add("${sourceText}:no_capture")
            continue
        }
        # Keep the raw per-source discovery output so parse failures can be diagnosed later.
        [void](Write-SUTransactionLog -Name "discovery-$sourceText" -Body (
            "source=$sourceText`r`ncommand_line=$(ConvertTo-SUArgumentString -Arguments $sourceArgs)`r`n" +
            "exit_code=$(Get-SUConfigPropertyValue -Object $capture -Name 'ExitCode' -Default '')`r`n" +
            "timed_out=$([bool](Get-SUConfigPropertyValue -Object $capture -Name 'TimedOut' -Default $false))`r`n" +
            "capture_error=$([string](Get-SUConfigPropertyValue -Object $capture -Name 'Error' -Default ''))`r`n`r`n" +
            "=== stdout (raw) ===`r`n$([string](Get-SUConfigPropertyValue -Object $capture -Name 'StdOut' -Default ''))`r`n" +
            "=== stderr (raw) ===`r`n$([string](Get-SUConfigPropertyValue -Object $capture -Name 'StdErr' -Default ''))`r`n"))
        if ([bool](Get-SUConfigPropertyValue -Object $capture -Name 'TimedOut' -Default $false)) {
            $anyTimeout = $true
            if ($null -eq $timedOutProcessId) {
                $timedOutProcessId = Get-SUConfigPropertyValue -Object $capture -Name 'ProcessId' -Default $null
            }
            $errors.Add("${sourceText}:timeout")
            continue
        }
        $stdoutText = [string](Get-SUConfigPropertyValue -Object $capture -Name 'StdOut' -Default '')
        $combinedText = [string](Get-SUConfigPropertyValue -Object $capture -Name 'Combined' -Default '')
        if ([string]::IsNullOrWhiteSpace($combinedText)) {
            $stdoutForCheck = $stdoutText
            $stderrForCheck = [string](Get-SUConfigPropertyValue -Object $capture -Name 'StdErr' -Default '')
            $combinedText = ($stdoutForCheck + "`n" + $stderrForCheck).Trim()
        }
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $stdoutText)
        $exitCode = Get-SUConfigPropertyValue -Object $capture -Name 'ExitCode' -Default $null
        if ($exitCode -eq 0) {
            if ($parsed.Count -gt 0) {
                foreach ($package in $parsed) {
                    $package.Source = $sourceText
                    $all.Add($package)
                }
                $successfulSources++
                continue
            }
            if (Test-SUWingetNoUpdatesOutput -Text $combinedText) {
                $successfulSources++
                continue
            }
            $errors.Add("${sourceText}:unrecognized_output")
            continue
        }
        if ($null -ne $exitCode -and $parsed.Count -eq 0 -and (Test-SUWingetNoUpdatesOutput -Text $combinedText)) {
            $successfulSources++
            continue
        }
        if (Test-SUWingetSourceAgreementRequired -Text $combinedText) {
            $errors.Add("${sourceText}:agreement_required")
            continue
        }
        $detail = if ($null -eq $exitCode) { 'failed' } else { [string]$exitCode }
        $captureError = [string](Get-SUConfigPropertyValue -Object $capture -Name 'Error' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($captureError)) {
            $detail = "${detail} ($captureError)"
        }
        $errors.Add("${sourceText}:$detail")
    }

    $errorText = if ($errors.Count -gt 0) { $errors -join '; ' } else { $null }
    if ($successfulSources -eq 0) {
        $errorCode = if ($anyTimeout) { 'winget_discovery_timeout' } else { 'winget_discovery_failed' }
        return [pscustomobject]@{
            Ok        = $false
            Packages  = @()
            ErrorCode = $errorCode
            ErrorText = if ($null -ne $errorText) { $errorText } else { 'winget discovery failed.' }
            ExitCode  = $null
            ProcessId = $timedOutProcessId
        }
    }
    return [pscustomobject]@{
        Ok        = $true
        Packages  = @($all.ToArray())
        ErrorCode = $null
        ErrorText = $errorText
        ExitCode  = 0
        ProcessId = $timedOutProcessId
    }
}

function Get-SUArpEntries {
    param([ValidateSet('User', 'Machine')][string[]]$Scopes = @('User', 'Machine'))

    $paths = @()
    if ($Scopes -contains 'User') {
        $paths += [pscustomobject]@{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'; Scope = 'User'; Hive = 'HKCU'; SubKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall' }
        $paths += [pscustomobject]@{ Path = 'HKCU:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'; Scope = 'User'; Hive = 'HKCU'; SubKey = 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' }
    }
    if ($Scopes -contains 'Machine') {
        $paths += [pscustomobject]@{ Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'; Scope = 'Machine'; Hive = 'HKLM'; SubKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall' }
        $paths += [pscustomobject]@{ Path = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'; Scope = 'Machine'; Hive = 'HKLM'; SubKey = 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' }
    }
    $entries = New-Object 'System.Collections.Generic.List[object]'
    $seen = @{}
    foreach ($spec in $paths) {
        $items = @()
        try {
            $items = @(Get-ItemProperty -Path $spec.Path -ErrorAction SilentlyContinue)
        }
        catch {
            $items = @()
        }
        foreach ($item in $items) {
            if ($null -eq $item) { continue }
            $displayName = ''
            if ($null -ne $item.PSObject.Properties['DisplayName'] -and $null -ne $item.DisplayName) {
                $displayName = ([string]$item.DisplayName).Trim()
            }
            if ([string]::IsNullOrWhiteSpace($displayName)) { continue }
            $registryKey = ''
            if ($null -ne $item.PSObject.Properties['PSChildName'] -and $null -ne $item.PSChildName) {
                $registryKey = ([string]$item.PSChildName).Trim()
            }
            $registryPath = $spec.Hive + ':\' + $spec.SubKey + '\' + $registryKey
            $dedupeKey = $spec.Scope + '|' + $registryPath
            if ($seen.ContainsKey($dedupeKey)) { continue }
            $seen[$dedupeKey] = $true
            $entries.Add([pscustomobject]@{
                DisplayName     = $displayName
                DisplayVersion  = if ($null -ne $item.PSObject.Properties['DisplayVersion'] -and $null -ne $item.DisplayVersion) { ([string]$item.DisplayVersion).Trim() } else { '' }
                Scope           = $spec.Scope
                RegistryKey     = $registryKey
                RegistryPath    = $registryPath
                Publisher       = if ($null -ne $item.PSObject.Properties['Publisher'] -and $null -ne $item.Publisher) { ([string]$item.Publisher).Trim() } else { '' }
                InstallLocation = if ($null -ne $item.PSObject.Properties['InstallLocation'] -and $null -ne $item.InstallLocation) { ([string]$item.InstallLocation).Trim() } else { '' }
                DisplayIcon     = if ($null -ne $item.PSObject.Properties['DisplayIcon'] -and $null -ne $item.DisplayIcon) { ([string]$item.DisplayIcon).Trim() } else { '' }
                UninstallString = if ($null -ne $item.PSObject.Properties['UninstallString'] -and $null -ne $item.UninstallString) { ([string]$item.UninstallString).Trim() } else { '' }
                WindowsInstaller = if ($null -ne $item.PSObject.Properties['WindowsInstaller']) { $item.WindowsInstaller } else { $null }
                SystemComponent = if ($null -ne $item.PSObject.Properties['SystemComponent']) { $item.SystemComponent } else { $null }
                ParentKeyName   = if ($null -ne $item.PSObject.Properties['ParentKeyName'] -and $null -ne $item.ParentKeyName) { ([string]$item.ParentKeyName).Trim() } else { '' }
                ReleaseType     = if ($null -ne $item.PSObject.Properties['ReleaseType'] -and $null -ne $item.ReleaseType) { ([string]$item.ReleaseType).Trim() } else { '' }
            })
        }
    }
    return @($entries.ToArray())
}

function Test-SUIsMsstoreSource {
    param([AllowEmptyString()][string]$Source)
    return (([string]$Source).Trim().Equals('msstore', [StringComparison]::OrdinalIgnoreCase))
}

function Test-SUIsWingetSource {
    param([AllowEmptyString()][string]$Source)
    return (([string]$Source).Trim().Equals('winget', [StringComparison]::OrdinalIgnoreCase))
}

function Test-SUSourceNameSafe {
    param([AllowEmptyString()][string]$Source)
    $text = ([string]$Source).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }
    if ($text.StartsWith('-')) { return $false }
    return (-not ($text -match '[\s\x00-\x1F\x7F"]'))
}

function Test-SUPackageIdSafe {
    param([AllowEmptyString()][string]$Id)
    $text = ([string]$Id).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }
    if ($text.StartsWith('-')) { return $false }
    return (-not ($text -match '[\x00-\x1F\x7F]'))
}

function ConvertTo-SUNormalizedArchitecture {
    param([AllowEmptyString()][string]$Architecture)
    $text = ([string]$Architecture).Trim().ToUpperInvariant()
    if ($text -eq 'ARM64' -or $text -eq 'ARM64BIT') { return 'ARM64' }
    if ($text -eq 'X64' -or $text -eq 'AMD64' -or $text -eq 'X86_64') { return 'X64' }
    if ($text -eq 'X86' -or $text -eq 'I386' -or $text -eq 'I686') { return 'X86' }
    if ($text -eq 'ARM' -or $text -eq 'ARM32') { return 'ARM32' }
    return $text
}

function Resolve-SUHostArchitecture {
    param(
        [AllowEmptyString()][string]$RuntimeArchitecture,
        [AllowEmptyString()][string]$MachineArchitecture,
        [AllowEmptyString()][string]$FallbackArchitecture
    )
    if (-not [string]::IsNullOrWhiteSpace($RuntimeArchitecture)) { return (ConvertTo-SUNormalizedArchitecture -Architecture $RuntimeArchitecture) }
    if (-not [string]::IsNullOrWhiteSpace($MachineArchitecture)) { return (ConvertTo-SUNormalizedArchitecture -Architecture $MachineArchitecture) }
    return (ConvertTo-SUNormalizedArchitecture -Architecture $FallbackArchitecture)
}

function Get-SUHostArchitecture {
    # Prefer the OS architecture reported by the runtime. On ARM64 Windows
    # this stays Arm64 even when the current process is an x64 emulated process.
    $runtimeArchitecture = ''
    try {
        $runtimeArchitecture = [string][System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
    }
    catch {
        $runtimeArchitecture = ''
    }
    if (-not [string]::IsNullOrWhiteSpace($runtimeArchitecture)) {
        $resolved = ConvertTo-SUNormalizedArchitecture -Architecture $runtimeArchitecture
        if (-not [string]::IsNullOrWhiteSpace($resolved)) { return $resolved }
    }

    # Fall back to the machine-level environment value, then the native
    # 64-bit registry view. Never trust only the process architecture variables.
    $machineArchitecture = ''
    try {
        $machineArchitecture = [string][Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'Machine')
    }
    catch {
        $machineArchitecture = ''
    }
    if ([string]::IsNullOrWhiteSpace($machineArchitecture)) {
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            $environmentKey = $baseKey.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment')
            if ($null -ne $environmentKey) {
                $machineArchitecture = [string]$environmentKey.GetValue('PROCESSOR_ARCHITECTURE')
                $environmentKey.Close()
            }
            $baseKey.Close()
        }
        catch {
            $machineArchitecture = ''
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($machineArchitecture)) {
        $resolved = ConvertTo-SUNormalizedArchitecture -Architecture $machineArchitecture
        if (-not [string]::IsNullOrWhiteSpace($resolved)) { return $resolved }
    }

    $fallback = ''
    if ($null -ne $env:PROCESSOR_ARCHITECTURE) { $fallback += [string]$env:PROCESSOR_ARCHITECTURE }
    if ($null -ne $env:PROCESSOR_ARCHITEW6432) { $fallback += '|' + [string]$env:PROCESSOR_ARCHITEW6432 }
    if ($fallback -match '(?i)ARM64') { return 'ARM64' }
    if ($fallback -match '(?i)AMD64') { return 'X64' }
    if ($fallback -match '(?i)X86') { return 'X86' }
    return (Resolve-SUHostArchitecture -RuntimeArchitecture '' -MachineArchitecture '' -FallbackArchitecture $fallback)
}

function Test-SUHostIsArm64 {
    return ((Get-SUHostArchitecture) -eq 'ARM64')
}

function ConvertTo-SUNormalizedPublisher {
    param([AllowEmptyString()][string]$Publisher)
    if ([string]::IsNullOrWhiteSpace($Publisher)) { return '' }
    $text = $Publisher.Trim()
    try { $text = $text.Normalize([Text.NormalizationForm]::FormKC) } catch { }
    $text = $text -replace "['\u2018\u2019]", ''
    $text = $text -replace '[-/\u2010-\u2015\u2212]', ' '
    $text = $text -replace '[\.\,\;\:\!\?\(\)\[\]\{\}\"\u201C\u201D\u3001\u3002\uFF0C\uFF1B\uFF1A\uFF08\uFF09]', ''
    $text = $text -replace '\s+', ' '
    $text = $text.Trim()
    return $text.ToLowerInvariant()
}

function Get-SUKnownSilentCapabilityRecord {
    param(
        [AllowEmptyString()][string]$Source,
        [AllowEmptyString()][string]$PackageId,
        [AllowEmptyString()][string]$Version,
        [AllowEmptyString()][string]$Publisher,
        [string[]]$InstallerTypes,
        [string[]]$Hashes
    )

    # Strictly bound public whitelist records. A record only confirms that the
    # upstream WinGet manifest declares a silent installer mode and that the
    # exact version, publisher and installer hash match the reviewed manifest.
    # The installer is still run by WinGet with --silent; no switch override,
    # download or hash bypass is used here.
    $records = @(
        [pscustomobject]@{
            Source        = 'winget'
            Id            = 'RARLab.WinRAR'
            Version       = '7.30.0'
            Publisher     = 'win.rar GmbH'
            InstallerType = 'exe'
            Hashes        = @('fd96b506f92e06f5875734f7804ac8352058b892e547f6809f5c9946b83730b5')
            SilentSwitch  = '-s1'
            Evidence      = 'https://github.com/microsoft/winget-pkgs/blob/master/manifests/r/RARLab/WinRAR/7.30.0/RARLab.WinRAR.installer.yaml'
        }
    )
    $sourceText = ([string]$Source).Trim()
    $idText = ([string]$PackageId).Trim()
    $versionText = ([string]$Version).Trim()
    $publisherText = ([string]$Publisher).Trim()
    $types = @($InstallerTypes | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() })
    $hashes = @($Hashes | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() })
    if ($types.Count -eq 0 -or $hashes.Count -eq 0) { return $null }
    foreach ($record in $records) {
        if (-not (Test-SUIsWingetSource -Source $sourceText)) { continue }
        if (-not $sourceText.Equals($record.Source, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not $idText.Equals($record.Id, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not $versionText.Equals($record.Version, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not $publisherText.Equals($record.Publisher, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $typesMatch = $true
        foreach ($type in $types) {
            if (-not $type.Equals($record.InstallerType, [StringComparison]::OrdinalIgnoreCase)) { $typesMatch = $false; break }
        }
        if (-not $typesMatch) { continue }
        $recordHashes = @($record.Hashes | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() })
        $hashesMatch = $true
        foreach ($hash in $hashes) {
            if ($recordHashes -notcontains $hash) { $hashesMatch = $false; break }
        }
        if (-not $hashesMatch) { continue }
        return $record
    }
    return $null
}

function Get-SUReasonTextSafe {
    param([string]$Code)
    if ([string]::IsNullOrWhiteSpace($Code)) { return '' }
    $text = Get-SUText ("reason." + $Code)
    if ([string]::IsNullOrWhiteSpace($text)) { return $Code }
    return $text
}

function ConvertTo-SUOptionalText {
    param([object]$Value)
    if ($null -eq $Value) { return '' }
    return ([string]$Value).Trim()
}

function ConvertTo-SUPreReleasePart {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return @() }
    return @($Text.Split('.'))
}

function Compare-SUPreReleaseIdentifier {
    param([string]$Left, [string]$Right)
    $leftNumeric = ($Left -match '^[0-9]+$')
    $rightNumeric = ($Right -match '^[0-9]+$')
    if ($leftNumeric -and $rightNumeric) {
        $leftTrim = $Left.TrimStart('0')
        $rightTrim = $Right.TrimStart('0')
        if ($leftTrim.Length -eq 0) { $leftTrim = '0' }
        if ($rightTrim.Length -eq 0) { $rightTrim = '0' }
        if ($leftTrim.Length -lt $rightTrim.Length) { return -1 }
        if ($leftTrim.Length -gt $rightTrim.Length) { return 1 }
        $numericCompare = [string]::CompareOrdinal($leftTrim, $rightTrim)
        if ($numericCompare -lt 0) { return -1 }
        if ($numericCompare -gt 0) { return 1 }
        return 0
    }
    if ($leftNumeric -and -not $rightNumeric) { return -1 }
    if (-not $leftNumeric -and $rightNumeric) { return 1 }
    $textCompare = [string]::CompareOrdinal($Left, $Right)
    if ($textCompare -lt 0) { return -1 }
    if ($textCompare -gt 0) { return 1 }
    return 0
}

function ConvertTo-SUVersionParts {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $trimmed = $Text.Trim()
    if ($trimmed -match '(?i)^(unknown|n/?a|none|unknown version|\u672A\u77E5)$') { return $null }
    # Strict: the whole string must be a dotted numeric core with an optional SemVer-style pre-release suffix.
    # Leading/trailing text, build metadata and malformed suffixes are rejected instead of guessed.
    if ($trimmed -notmatch '^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$') { return $null }
    $core = $trimmed
    $preRelease = ''
    $dashIndex = $trimmed.IndexOf('-')
    if ($dashIndex -ge 0) {
        $core = $trimmed.Substring(0, $dashIndex)
        $preRelease = $trimmed.Substring($dashIndex + 1)
    }
    try {
        $parts = New-Object 'System.Collections.Generic.List[long]'
        foreach ($piece in $core.Split('.')) {
            $number = [long]0
            if (-not [long]::TryParse($piece, [ref]$number)) { return $null }
            $parts.Add($number)
        }
        return [pscustomobject]@{
            Parts      = $parts.ToArray()
            PreRelease = $preRelease
        }
    }
    catch {
        return $null
    }
}

function Compare-SUVersionText {
    param([AllowEmptyString()][string]$Left, [AllowEmptyString()][string]$Right)
    $leftRaw = ConvertTo-SUVersionParts -Text $Left
    $rightRaw = ConvertTo-SUVersionParts -Text $Right
    if ($null -eq $leftRaw -or $null -eq $rightRaw) { return $null }
    $leftParts = @($leftRaw.Parts)
    $rightParts = @($rightRaw.Parts)
    $count = [Math]::Max($leftParts.Count, $rightParts.Count)
    for ($i = 0; $i -lt $count; $i++) {
        $a = [long]0
        $b = [long]0
        if ($i -lt $leftParts.Count) { $a = [long]$leftParts[$i] }
        if ($i -lt $rightParts.Count) { $b = [long]$rightParts[$i] }
        if ($a -lt $b) { return -1 }
        if ($a -gt $b) { return 1 }
    }
    $leftPre = [string]$leftRaw.PreRelease
    $rightPre = [string]$rightRaw.PreRelease
    $leftHasPre = -not [string]::IsNullOrEmpty($leftPre)
    $rightHasPre = -not [string]::IsNullOrEmpty($rightPre)
    if (-not $leftHasPre -and -not $rightHasPre) { return 0 }
    if (-not $leftHasPre) { return 1 }
    if (-not $rightHasPre) { return -1 }
    $leftIds = @(ConvertTo-SUPreReleasePart -Text $leftPre)
    $rightIds = @(ConvertTo-SUPreReleasePart -Text $rightPre)
    $preCount = [Math]::Max($leftIds.Count, $rightIds.Count)
    for ($i = 0; $i -lt $preCount; $i++) {
        if ($i -ge $leftIds.Count) { return -1 }
        if ($i -ge $rightIds.Count) { return 1 }
        $preCompare = Compare-SUPreReleaseIdentifier -Left ([string]$leftIds[$i]) -Right ([string]$rightIds[$i])
        if ($preCompare -lt 0) { return -1 }
        if ($preCompare -gt 0) { return 1 }
    }
    return 0
}

function ConvertTo-SUNormalizedFileVersionText {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $match = [regex]::Match($Text.Trim(), '^[^\d]*(\d+(?:\.\d+){1,3})')
    if ($match.Success) { return $match.Groups[1].Value }
    return ''
}

function Test-SUFileVersionCoversTarget {
    param([AllowEmptyString()][string]$FileVersion, [AllowEmptyString()][string]$TargetVersion)
    $fileText = ConvertTo-SUNormalizedFileVersionText -Text $FileVersion
    $targetText = ConvertTo-SUOptionalText $TargetVersion
    if ([string]::IsNullOrWhiteSpace($fileText) -or [string]::IsNullOrWhiteSpace($targetText)) { return $false }
    if ($targetText.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    $comparison = Compare-SUVersionText -Left $fileText -Right $targetText
    if ($null -ne $comparison -and $comparison -ge 0) { return $true }
    $fileParts = ConvertTo-SUVersionParts -Text $fileText
    $targetParts = ConvertTo-SUVersionParts -Text $targetText
    if ($null -eq $fileParts -or $null -eq $targetParts) { return $false }
    $f = @($fileParts.Parts)
    $t = @($targetParts.Parts)
    if ($f.Count -lt 3 -or $t.Count -lt 3) { return $false }
    return ([long]$f[0] -eq [long]$t[0] -and [long]$f[1] -eq [long]$t[1] -and [long]$f[2] -eq [long]$t[2])
}

function Get-SUPackageInstalledFileVersionStrings {
    param(
        [AllowEmptyString()][string]$Name,
        [object[]]$ArpEntries = @()
    )
    $versions = New-Object 'System.Collections.Generic.List[string]'
    if ([string]::IsNullOrWhiteSpace($Name)) { return @() }
    $filePaths = New-Object 'System.Collections.Generic.List[string]'
    $seenPaths = @{}
    try {
        $matched = @(Find-SUMatchingArpEntries -DisplayName $Name -Version '' -ArpEntries @($ArpEntries) -Publisher '')
        foreach ($entry in $matched) {
            if ($null -ne $entry.PSObject.Properties['DisplayIcon'] -and -not [string]::IsNullOrWhiteSpace([string]$entry.DisplayIcon)) {
                $iconPath = ConvertTo-SUFilePathFromIcon -Text ([string]$entry.DisplayIcon)
                if (-not [string]::IsNullOrWhiteSpace($iconPath) -and (Test-Path -LiteralPath $iconPath -PathType Leaf)) {
                    $key = $iconPath.ToLowerInvariant()
                    if (-not $seenPaths.ContainsKey($key)) { $seenPaths[$key] = $true; $filePaths.Add($iconPath) }
                }
            }
            if ($null -ne $entry.PSObject.Properties['InstallLocation'] -and -not [string]::IsNullOrWhiteSpace([string]$entry.InstallLocation)) {
                $loc = ([string]$entry.InstallLocation).Trim()
                if (Test-Path -LiteralPath $loc -PathType Container) {
                    try {
                        $topFiles = @(Get-ChildItem -LiteralPath $loc -File -ErrorAction SilentlyContinue | Select-Object -First 200)
                        foreach ($file in $topFiles) {
                            $ext = ([string]$file.Extension).ToLowerInvariant()
                            if ($ext -ne '.exe' -and $ext -ne '.dll') { continue }
                            $key = ([string]$file.FullName).ToLowerInvariant()
                            if (-not $seenPaths.ContainsKey($key)) { $seenPaths[$key] = $true; $filePaths.Add([string]$file.FullName) }
                        }
                    }
                    catch { }
                }
            }
        }
    }
    catch { }
    foreach ($filePath in $filePaths) {
        if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) { continue }
        try {
            $versionInfo = [Diagnostics.FileVersionInfo]::GetVersionInfo($filePath)
            foreach ($candidateVersion in @($versionInfo.ProductVersion, $versionInfo.FileVersion)) {
                $versionText = ConvertTo-SUNormalizedFileVersionText -Text ([string]$candidateVersion)
                if ([string]::IsNullOrWhiteSpace($versionText)) { continue }
                if (-not $versions.Contains($versionText)) { $versions.Add($versionText) }
            }
        }
        catch { }
    }
    return @($versions.ToArray())
}

function Test-SUPackageStaleArpAlreadyUpdated {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [object[]]$ArpEntries = @(),
        [object]$Config
    )
    $name = Get-SUSelectionValue -Object $Package -Name 'Name' -Default ''
    $id = Get-SUSelectionValue -Object $Package -Name 'Id' -Default ''
    $fromVersion = [string](Get-SUSelectionValue -Object $Package -Name 'Version' -Default '')
    if ([string]::IsNullOrWhiteSpace($fromVersion)) { $fromVersion = [string](Get-SUSelectionValue -Object $Package -Name 'FromVersion' -Default '') }
    $targetVersion = [string](Get-SUSelectionValue -Object $Package -Name 'Available' -Default '')
    if ([string]::IsNullOrWhiteSpace($targetVersion)) { $targetVersion = [string](Get-SUSelectionValue -Object $Package -Name 'ToVersion' -Default '') }
    if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($targetVersion)) { return $false }
    $fromUnknown = ([string]::IsNullOrWhiteSpace($fromVersion) -or $fromVersion.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase))
    foreach ($fileVersion in @(Get-SUPackageInstalledFileVersionStrings -Name $name -ArpEntries $ArpEntries)) {
        if (-not $fromUnknown) {
            $ahead = Compare-SUVersionText -Left ([string]$fileVersion) -Right $fromVersion
            if ($null -eq $ahead -or $ahead -le 0) { continue }
        }
        if (Test-SUFileVersionCoversTarget -FileVersion ([string]$fileVersion) -TargetVersion $targetVersion) { return $true }
    }
    return $false
}

function Test-SUVersionDowngradeBlocked {
    param([AllowEmptyString()][string]$FromVersion, [AllowEmptyString()][string]$ToVersion)
    if ([string]::IsNullOrWhiteSpace($FromVersion) -or [string]::IsNullOrWhiteSpace($ToVersion)) { return $false }
    $fromText = $FromVersion.Trim()
    $toText = $ToVersion.Trim()
    if ($fromText.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase) -or $toText.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    if ($null -eq (ConvertTo-SUVersionParts -Text $fromText) -or $null -eq (ConvertTo-SUVersionParts -Text $toText)) { return $false }
    $comparison = Compare-SUVersionText -Left $toText -Right $fromText
    return ($null -ne $comparison -and $comparison -lt 0)
}

function ConvertTo-SUNormalizedDisplayName {
    param([AllowEmptyString()][string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    $text = $Name.Trim()
    $text = $text -replace '(?i)\bv\d+(?:\.\d+){1,4}\b', ' '
    $text = $text -replace '(?i)(?<=[\s\(\[])\d+(?:\.\d+){1,4}(?=[\s\)\]]|$)', ' '
    $text = $text -replace '(?i)^\d+(?:\.\d+){1,4}(?=\s|$)', ' '
    $text = $text -replace '\s+', ' '
    $text = $text.Trim()
    return $text.ToLowerInvariant()
}

function Find-SUMatchingArpEntries {
    param(
        [AllowEmptyString()][string]$DisplayName,
        [AllowEmptyString()][string]$Version,
        [object[]]$ArpEntries,
        [AllowEmptyString()][string]$Publisher,
        [AllowEmptyString()][string]$Scope,
        [switch]$ExactVersionOnly
    )

    $targetName = ([string]$DisplayName).Trim()
    if ([string]::IsNullOrWhiteSpace($targetName)) { return @() }
    $valid = @()
    foreach ($entry in @($ArpEntries)) {
        if ($null -eq $entry) { continue }
        if ($null -eq $entry.PSObject.Properties['DisplayName']) { continue }
        $entryName = ConvertTo-SUOptionalText $entry.DisplayName
        if ([string]::IsNullOrWhiteSpace($entryName)) { continue }
        $valid += $entry
    }
    if ($valid.Count -eq 0) { return @() }

    $exact = @($valid | Where-Object { (ConvertTo-SUOptionalText $_.DisplayName).Equals($targetName, [StringComparison]::OrdinalIgnoreCase) })
    $matches = @()
    if ($exact.Count -gt 0) {
        $matches = $exact
    }
    else {
        $normalizedTarget = ConvertTo-SUNormalizedDisplayName -Name $targetName
        if (-not [string]::IsNullOrWhiteSpace($normalizedTarget)) {
            $matches = @($valid | Where-Object {
                (ConvertTo-SUNormalizedDisplayName -Name (ConvertTo-SUOptionalText $_.DisplayName)).Equals($normalizedTarget, [StringComparison]::OrdinalIgnoreCase)
            })
        }
    }
    if ($matches.Count -eq 0) { return @() }

    $scopeText = ([string]$Scope).Trim()
    if (-not [string]::IsNullOrWhiteSpace($scopeText)) {
        $matches = @($matches | Where-Object {
            if ($null -eq $_.PSObject.Properties['Scope']) { return $false }
            (ConvertTo-SUOptionalText $_.Scope).Equals($scopeText, [StringComparison]::OrdinalIgnoreCase)
        })
        if ($matches.Count -eq 0) { return @() }
    }

    $publisherText = ([string]$Publisher).Trim()
    if (-not [string]::IsNullOrWhiteSpace($publisherText)) {
        $publisherMatches = @($matches | Where-Object {
            $entryPublisher = ''
            if ($null -ne $_.PSObject.Properties['Publisher']) { $entryPublisher = ConvertTo-SUOptionalText $_.Publisher }
            (-not [string]::IsNullOrWhiteSpace($entryPublisher)) -and $entryPublisher.Equals($publisherText, [StringComparison]::OrdinalIgnoreCase)
        })
        if ($publisherMatches.Count -gt 0) { $matches = $publisherMatches }
    }

    $versionText = ([string]$Version).Trim()
    if (-not [string]::IsNullOrWhiteSpace($versionText) -and -not $versionText.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase)) {
        $versionMatches = @($matches | Where-Object {
            $entryVersion = ''
            if ($null -ne $_.PSObject.Properties['DisplayVersion']) { $entryVersion = ConvertTo-SUOptionalText $_.DisplayVersion }
            if ([string]::IsNullOrWhiteSpace($entryVersion)) { return $false }
            if ($entryVersion.Equals($versionText, [StringComparison]::OrdinalIgnoreCase)) { return $true }
            $comparison = Compare-SUVersionText -Left $entryVersion -Right $versionText
            return ($null -ne $comparison -and $comparison -eq 0)
        })
        if ($versionMatches.Count -gt 0) {
            $matches = $versionMatches
        }
        elseif ($ExactVersionOnly) {
            return @()
        }
    }
    return @($matches)
}

function Resolve-SUPackageScope {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [object[]]$ArpEntries
    )

    $name = ''
    if ($null -ne $Package.PSObject.Properties['Name'] -and $null -ne $Package.Name) { $name = ([string]$Package.Name).Trim() }
    if ([string]::IsNullOrWhiteSpace($name)) { return 'Unknown' }
    $version = ''
    if ($null -ne $Package.PSObject.Properties['Version'] -and $null -ne $Package.Version) { $version = ([string]$Package.Version).Trim() }
    $publisher = ''
    if ($null -ne $Package.PSObject.Properties['Publisher'] -and $null -ne $Package.Publisher) { $publisher = ([string]$Package.Publisher).Trim() }

    $matches = @(Find-SUMatchingArpEntries -DisplayName $name -Version $version -ArpEntries $ArpEntries -Publisher $publisher)
    if ($matches.Count -eq 0) { return 'Unknown' }

    $nonSystem = @($matches | Where-Object {
        $isSystem = $false
        if ($null -ne $_.PSObject.Properties['SystemComponent'] -and $null -ne $_.SystemComponent) {
            $isSystem = ([string]$_.SystemComponent -eq '1')
        }
        if (-not $isSystem) {
            if ($null -ne $_.PSObject.Properties['ParentKeyName'] -and -not [string]::IsNullOrWhiteSpace((ConvertTo-SUOptionalText $_.ParentKeyName))) {
                $isSystem = $true
            }
        }
        return (-not $isSystem)
    })
    if ($nonSystem.Count -gt 0) { $matches = $nonSystem }

    $scopes = @($matches | ForEach-Object {
        if ($null -ne $_.PSObject.Properties['Scope'] -and $null -ne $_.Scope) { ConvertTo-SUOptionalText $_.Scope } else { '' }
    } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    if ($scopes.Count -eq 1) { return [string]$scopes[0] }
    return 'Unknown'
}

function Remove-SUAnsiText {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $value = $Text
    $value = $value -replace '\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)', ''
    $value = $value -replace '\x1B\[[0-9;?]*[ -/]*[@-~]', ''
    $value = $value -replace '\x1B[@-_]', ''
    return $value
}

function Test-SUSourceConfigured {
    param(
        [object]$Config,
        [AllowEmptyString()][string]$Source
    )
    $sourceText = ([string]$Source).Trim()
    if ([string]::IsNullOrWhiteSpace($sourceText)) { return $false }
    $winget = Get-SUConfigPropertyValue -Object $Config -Name 'winget'
    if ($null -eq $winget) { return $true }
    if (Test-SUConfigPropertyExists -Object $winget -Name 'excludedSources') {
        $excluded = @(Get-SUConfigPropertyValue -Object $winget -Name 'excludedSources' | Where-Object {
            $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
        } | ForEach-Object { ([string]$_).Trim() })
        foreach ($item in $excluded) {
            if ($item.Equals($sourceText, [StringComparison]::OrdinalIgnoreCase)) { return $false }
        }
    }
    if (Test-SUConfigPropertyExists -Object $winget -Name 'sources') {
        $sources = @(Get-SUConfigPropertyValue -Object $winget -Name 'sources' | Where-Object {
            $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
        } | ForEach-Object { ([string]$_).Trim() })
        if ($sources.Count -eq 0) { return $false }
        $found = $false
        foreach ($item in $sources) {
            if ($item.Equals($sourceText, [StringComparison]::OrdinalIgnoreCase)) { $found = $true; break }
        }
        if (-not $found) { return $false }
    }
    return $true
}

function Get-SUWingetPackageInfo {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )

    $newResult = {
        param([bool]$Ok, [bool]$Applicable, [string[]]$Types, [bool]$SilentSafe, [string]$Error, [object]$ProcessId,
              [bool]$SourceVerified, [bool]$IdVerified, [bool]$VersionVerified, [string]$Publisher,
              [bool]$PublisherVerified, [bool]$SignatureVerified, [string[]]$Hashes, [string]$StoreProductId,
              [string]$SilentCapability)
        return [pscustomobject]@{
            Ok                = $Ok
            Applicable        = $Applicable
            InstallerTypes    = @($Types)
            SilentSafe        = $SilentSafe
            Error             = $Error
            ProcessId         = $ProcessId
            SourceVerified    = $SourceVerified
            IdVerified        = $IdVerified
            VersionVerified   = $VersionVerified
            Publisher         = $Publisher
            PublisherVerified = $PublisherVerified
            SignatureVerified = $SignatureVerified
            InstallerHashes   = @($Hashes)
            StoreProductId    = $StoreProductId
            SilentCapability  = $SilentCapability
            SilentEvidence    = ''
        }
    }

    try {
        $winget = Get-SUWingetExecutable
    }
    catch {
        return (& $newResult $false $false @() $false $_.Exception.Message $null $false $false $false '' $false $false @() '' 'unknown')
    }

    $packageId = ConvertTo-SUOptionalText $Package.Id
    $packageVersion = ''
    if ($null -ne $Package.PSObject.Properties['Version'] -and $null -ne $Package.Version) { $packageVersion = ConvertTo-SUOptionalText $Package.Version }
    if ($null -ne $Package.PSObject.Properties['Available'] -and $null -ne $Package.Available) { $packageVersion = ConvertTo-SUOptionalText $Package.Available }
    $sourceText = ''
    if ($null -ne $Package.PSObject.Properties['Source'] -and $null -ne $Package.Source) { $sourceText = ConvertTo-SUOptionalText $Package.Source }
    if ([string]::IsNullOrWhiteSpace($packageId) -or [string]::IsNullOrWhiteSpace($sourceText)) {
        return (& $newResult $false $false @() $false 'identity_missing' $null $false $false $false '' $false $false @() '' 'unknown')
    }
    if (-not (Test-SUPackageIdSafe -Id $packageId) -or -not (Test-SUSourceNameSafe -Source $sourceText)) {
        return (& $newResult $false $false @() $false 'identity_missing' $null $false $false $false '' $false $false @() '' 'unknown')
    }
    if (-not (Test-SUSourceConfigured -Config $Config -Source $sourceText)) {
        return (& $newResult $false $false @() $false 'source_not_allowed' $null $false $false $false '' $false $false @() '' 'unknown')
    }

    $args = @('show', '--id', $packageId, '--exact')
    if (-not [string]::IsNullOrWhiteSpace($packageVersion) -and -not $packageVersion.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase)) {
        $args += @('--version', $packageVersion)
    }
    $args += @('--source', $sourceText)
    if (Test-SUIsWingetSource -Source $sourceText) {
        $args += '--accept-source-agreements'
    }
    $args += @('--disable-interactivity', '--output-locale', 'en-US')
    $capture = $null
    $showTimeout = [int](Get-SUConfigPropertyValue -Object (Get-SUConfigPropertyValue -Object $Config -Name 'winget') -Name 'discoveryTimeoutSeconds' -Default 180)
    if ($showTimeout -lt 1) { $showTimeout = 180 }
    try {
        $capture = Invoke-SUProcessCapture -FilePath $winget -Arguments $args -TimeoutSeconds $showTimeout
    }
    catch {
        return (& $newResult $false $false @() $false $_.Exception.Message $null $false $false $false '' $false $false @() '' 'unknown')
    }
    if ($null -eq $capture) {
        return (& $newResult $false $false @() $false 'winget_show_no_result' $null $false $false $false '' $false $false @() '' 'unknown')
    }
    if ($null -ne $capture.PSObject.Properties['TimedOut'] -and [bool]$capture.TimedOut) {
        $processId = $null
        if ($null -ne $capture.PSObject.Properties['ProcessId']) { $processId = $capture.ProcessId }
        return (& $newResult $false $false @() $false 'winget_show_timeout' $processId $false $false $false '' $false $false @() '' 'unknown')
    }

    $stdoutText = ''
    if ($null -ne $capture.PSObject.Properties['StdOut'] -and $null -ne $capture.StdOut) { $stdoutText = [string]$capture.StdOut }
    $stderrText = ''
    if ($null -ne $capture.PSObject.Properties['StdErr'] -and $null -ne $capture.StdErr) { $stderrText = [string]$capture.StdErr }
    $combinedText = ''
    if ($null -ne $capture.PSObject.Properties['Combined'] -and $null -ne $capture.Combined) { $combinedText = [string]$capture.Combined }
    if ([string]::IsNullOrWhiteSpace($combinedText)) { $combinedText = ($stdoutText + "`n" + $stderrText).Trim() }
    $normalizedStdout = Remove-SUAnsiText -Text $stdoutText
    $normalizedCombined = Remove-SUAnsiText -Text $combinedText

    $types = New-Object 'System.Collections.Generic.List[string]'
    $hashes = New-Object 'System.Collections.Generic.List[string]'
    $storeIds = New-Object 'System.Collections.Generic.List[string]'
    $foundIds = New-Object 'System.Collections.Generic.List[string]'
    $versions = New-Object 'System.Collections.Generic.List[string]'
    $publishers = New-Object 'System.Collections.Generic.List[string]'
    $architectures = New-Object 'System.Collections.Generic.List[string]'
    $silentSwitchesDetected = $false

    foreach ($line in ($normalizedStdout -split "[\r\n]+")) {
        if ($line -match '^\s*(?:Found|\u5DF2\u627E\u5230|\u627E\u5230)\s+(?<name>.+?)\s+\[(?<id>[^\[\]]+)\]\s*$') {
            $found = $Matches['id'].Trim()
            if (-not [string]::IsNullOrWhiteSpace($found) -and -not $foundIds.Contains($found)) { $foundIds.Add($found) }
            continue
        }
        if ($line -match '^\s*(?:Version|\u7248\u672C)\s*[:\uFF1A]\s*(?<value>.*?)\s*$') {
            $value = $Matches['value'].Trim()
            if (-not [string]::IsNullOrWhiteSpace($value) -and -not $versions.Contains($value)) { $versions.Add($value) }
            continue
        }
        if ($line -match '^\s*(?:Publisher|\u53D1\u5E03\u8005)\s*[:\uFF1A]\s*(?<value>.*?)\s*$') {
            $value = $Matches['value'].Trim()
            if (-not [string]::IsNullOrWhiteSpace($value) -and -not $publishers.Contains($value)) { $publishers.Add($value) }
            continue
        }
        if ($line -match '^\s*(?:Installer Type|\u5B89\u88C5\u7A0B\u5E8F\u7C7B\u578B)\s*[:\uFF1A]\s*(?<value>.+?)\s*$') {
            $type = $Matches['value'].Trim().ToLowerInvariant()
            if (-not [string]::IsNullOrWhiteSpace($type) -and -not $types.Contains($type)) { $types.Add($type) }
            continue
        }
        if ($line -match '^\s*Installer\s+SHA256\s*[:\uFF1A]\s*(?<value>.+?)\s*$') {
            $hashText = ($Matches['value'] -replace '\s+', '').ToLowerInvariant()
            if (-not [string]::IsNullOrWhiteSpace($hashText) -and -not $hashes.Contains($hashText)) { $hashes.Add($hashText) }
            continue
        }
        if ($line -match '^\s*Store\s+Product\s+Id\s*[:\uFF1A]\s*(?<value>.+?)\s*$') {
            $storeId = $Matches['value'].Trim()
            if (-not [string]::IsNullOrWhiteSpace($storeId) -and -not $storeIds.Contains($storeId)) { $storeIds.Add($storeId) }
            continue
        }
        if ($line -match '^\s*(?:Architecture|\u67B6\u6784)\s*[:\uFF1A]\s*(?<value>.+?)\s*$') {
            $archValue = $Matches['value'].Trim().ToLowerInvariant()
            if (-not [string]::IsNullOrWhiteSpace($archValue) -and -not $architectures.Contains($archValue)) { $architectures.Add($archValue) }
            continue
        }
        if ($line -match '^\s*(?:Installer\s+Switches|Silent\s+Switches?|Silent)\s*[:\uFF1A=]\s*(?<value>.+?)\s*$') {
            $switchValue = $Matches['value'].Trim()
            if (-not [string]::IsNullOrWhiteSpace($switchValue) -and $switchValue -notmatch '^(?i)(none|n/a|null|-)$') {
                $silentSwitchesDetected = $true
            }
            continue
        }
    }

    if (Test-SUWingetSourceAgreementRequired -Text $normalizedCombined) {
        $agreementPublisher = ''
        if ($publishers.Count -gt 0) { $agreementPublisher = $publishers[0] }
        return (& $newResult $false $false @($types.ToArray()) $false 'agreement_required' $capture.ProcessId $true $false $false $agreementPublisher $false $false @($hashes.ToArray()) '' 'unknown')
    }

    $notApplicablePattern = '(?i)(No applicable (installer|update) found|No applicable installer|\u627E\u4E0D\u5230\u9002\u7528\u7684\u5B89\u88C5\u7A0B\u5E8F|\u627E\u4E0D\u5230\u53EF\u7528\u7684\u5B89\u88C5\u7A0B\u5E8F|\u6CA1\u6709\u9002\u7528\u4E8E\u6B64\u7535\u8111\u7684\u5B89\u88C5\u7A0B\u5E8F)'
    $applicable = -not ($normalizedCombined -match $notApplicablePattern)
    if (-not $applicable) {
        $exit = $null
        if ($null -ne $capture.PSObject.Properties['ExitCode']) { $exit = $capture.ExitCode }
        $ok = ($exit -eq 0 -or $null -eq $exit -or [string]::IsNullOrWhiteSpace($combinedText) -or ($normalizedCombined -match $notApplicablePattern))
        $notApplicablePublisher = ''
        if ($publishers.Count -gt 0) { $notApplicablePublisher = $publishers[0] }
        $notApplicableStoreId = ''
        if ($storeIds.Count -gt 0) { $notApplicableStoreId = $storeIds[0] }
        return (& $newResult $ok $false @($types.ToArray()) $false $null $capture.ProcessId $true $true $false $notApplicablePublisher $false $false @($hashes.ToArray()) $notApplicableStoreId 'not_applicable')
    }

    if (-not (Test-SUHostIsArm64)) {
        $armCandidate = ($packageId -match '(?i)\.(arm64|aarch64|arm)$')
        if (-not $armCandidate) {
            foreach ($archValue in $architectures) {
                if ($archValue -match '(?i)^(arm64|aarch64|arm)$') { $armCandidate = $true; break }
            }
        }
        if ($armCandidate) {
            $armPublisher = ''
            if ($publishers.Count -gt 0) { $armPublisher = $publishers[0] }
            $armStoreId = ''
            if ($storeIds.Count -gt 0) { $armStoreId = $storeIds[0] }
            return (& $newResult $false $true @($types.ToArray()) $false 'architecture_mismatch' $capture.ProcessId $true $true $false $armPublisher $false $false @($hashes.ToArray()) $armStoreId 'unknown')
        }
    }

    $sourceIsMsstore = Test-SUIsMsstoreSource -Source $sourceText
    $idVerified = $false
    if ($foundIds.Count -gt 0) {
        $allFoundMatch = $true
        foreach ($foundId in $foundIds) {
            if (-not $foundId.Equals($packageId, [StringComparison]::OrdinalIgnoreCase)) { $allFoundMatch = $false; break }
        }
        $idVerified = $allFoundMatch
    }
    if (-not $idVerified) {
        return (& $newResult $false $true @($types.ToArray()) $false 'id_mismatch' $capture.ProcessId $true $false $false '' $false $false @($hashes.ToArray()) '' 'unknown')
    }

    $shownPublisher = if ($publishers.Count -gt 0) { $publishers[0] } else { '' }
    $publisherVerified = -not [string]::IsNullOrWhiteSpace($shownPublisher)
    if (-not $publisherVerified) {
        return (& $newResult $false $true @($types.ToArray()) $false 'publisher_missing' $capture.ProcessId $true $true $false '' $false $false @($hashes.ToArray()) '' 'unknown')
    }

    $versionVerified = $false
    if ($versions.Count -gt 0) {
        $shownVersion = $versions[0]
        if ([string]::IsNullOrWhiteSpace($packageVersion) -or $packageVersion.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase)) {
            $versionVerified = $true
        }
        elseif ($shownVersion.Equals($packageVersion, [StringComparison]::OrdinalIgnoreCase)) {
            $versionVerified = $true
        }
        else {
            $comparison = Compare-SUVersionText -Left $shownVersion -Right $packageVersion
            if ($null -ne $comparison -and $comparison -eq 0) { $versionVerified = $true }
        }
        if (-not $versionVerified) {
            return (& $newResult $false $true @($types.ToArray()) $false 'version_mismatch' $capture.ProcessId $true $true $false $shownPublisher $true $false @($hashes.ToArray()) '' 'unknown')
        }
    }
    else {
        $versionVerified = $false
    }

    $storeProductId = if ($storeIds.Count -gt 0) { $storeIds[0] } else { '' }
    $storeIdVerified = $true
    if ($storeIds.Count -gt 0) {
        foreach ($storeId in $storeIds) {
            if (-not $storeId.Equals($packageId, [StringComparison]::OrdinalIgnoreCase)) { $storeIdVerified = $false; break }
        }
    }
    if (-not $storeIdVerified) {
        return (& $newResult $false $true @($types.ToArray()) $false 'store_product_id_mismatch' $capture.ProcessId $true $true $versionVerified $shownPublisher $true $false @($hashes.ToArray()) $storeProductId 'unknown')
    }

    if ($sourceIsMsstore) {
        $isStoreType = ($types -contains 'msstore') -or ($storeIds.Count -gt 0)
        $signatureVerified = ($isStoreType -and $idVerified -and $storeIdVerified)
        $silentSafe = $signatureVerified
        $capability = if ($silentSafe) { 'store' } else { 'unknown' }
        $errorText = if ($silentSafe) { $null } else { 'store_signature_unverified' }
        return (& $newResult ([bool]($signatureVerified -and $silentSafe)) $true @($types.ToArray()) $silentSafe $errorText $capture.ProcessId $true $idVerified $versionVerified $shownPublisher $publisherVerified $signatureVerified @($hashes.ToArray()) $storeProductId $capability)
    }

    if ($types.Count -eq 0) {
        return (& $newResult $false $true @() $false 'installer_type_missing' $capture.ProcessId $true $true $versionVerified $shownPublisher $publisherVerified $false @($hashes.ToArray()) $storeProductId 'unknown')
    }

    $hashValid = ($hashes.Count -gt 0)
    $parsedHashes = New-Object 'System.Collections.Generic.List[string]'
    foreach ($hashText in $hashes) {
        if ($hashText -match '^[0-9a-f]{64}$') { $parsedHashes.Add($hashText) } else { $hashValid = $false }
    }
    if (-not $hashValid -or $parsedHashes.Count -eq 0) {
        return (& $newResult $false $true @($types.ToArray()) $false 'signature_unverified' $capture.ProcessId $true $true $versionVerified $shownPublisher $publisherVerified $false @($hashes.ToArray()) $storeProductId 'unknown')
    }

    $wingetConfig = Get-SUConfigPropertyValue -Object $Config -Name 'winget'
    $allowedRaw = $null
    if ($null -ne $wingetConfig -and $null -ne $wingetConfig.PSObject.Properties['allowedSilentInstallerTypes']) {
        $allowedRaw = @($wingetConfig.allowedSilentInstallerTypes)
    }
    else {
        $allowedRaw = @('msi', 'wix', 'burn', 'inno', 'nullsoft', 'nsis', 'msix', 'msixbundle', 'appx', 'portable')
    }
    $allowed = @($allowedRaw | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() })
    $silentSafe = $true
    $capability = 'manifest'
    $capabilityEvidence = ''
    $knownRecord = Get-SUKnownSilentCapabilityRecord -Source $sourceText -PackageId $packageId -Version $packageVersion -Publisher $shownPublisher -InstallerTypes @($types.ToArray()) -Hashes @($parsedHashes.ToArray())
    if ($null -ne $knownRecord) {
        $silentSafe = $true
        $capability = 'verified_record'
        if ($null -ne $knownRecord.PSObject.Properties['Evidence']) { $capabilityEvidence = [string]$knownRecord.Evidence }
    }
    else {
        foreach ($type in $types) {
            if ([string]::IsNullOrWhiteSpace($type) -or $type -eq 'null' -or $type -eq 'unknown') {
                $silentSafe = $false
                $capability = 'unsupported'
                break
            }
            if ($allowed -contains $type) { continue }
            if ($type -eq 'exe' -and $silentSwitchesDetected) { continue }
            $silentSafe = $false
            $capability = if ($type -eq 'exe') { 'unverified_exe' } else { 'unsupported' }
            break
        }
    }
    $signatureVerified = ($hashValid -and $parsedHashes.Count -gt 0)
    $result = & $newResult $true $true @($types.ToArray()) $silentSafe $null $capture.ProcessId $true $idVerified $versionVerified $shownPublisher $publisherVerified $signatureVerified @($parsedHashes.ToArray()) $storeProductId $capability
    if (-not [string]::IsNullOrWhiteSpace($capabilityEvidence)) {
        $result | Add-Member -NotePropertyName 'SilentEvidence' -NotePropertyValue $capabilityEvidence -Force
    }
    return $result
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
            PartialDiscovery   = $false
            FailedSources      = @()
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
            Name               = $package.Name
            Id                 = $package.Id
            Source             = $package.Source
            Version            = $package.Version
            Available          = $package.Available
            Scope              = 'Unknown'
            InstallerTypes     = @()
            SilentSafe         = $false
            Publisher          = $null
            SignatureVerified  = $false
            Verified           = $false
            RequiresElevation  = $false
            ReasonDetail       = $null
            SilentEvidence     = $null
            Eligible           = $false
            Status             = 'skipped'
            ReasonCode         = $null
            Reason             = $null
        }

        $filterReason = Test-SUPackageFilter -Config $Config -Id $item.Id -Name $item.Name -Source $item.Source
        if ($filterReason) {
            $item.ReasonCode = $filterReason
            $item.Reason = Get-SUReasonTextSafe -Code $filterReason
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        if (Test-SUVersionDowngradeBlocked -FromVersion ([string]$item.Version) -ToVersion ([string]$item.Available)) {
            $item.ReasonCode = 'downgrade_blocked'
            $item.Reason = Get-SUReasonTextSafe -Code $item.ReasonCode
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        if (Test-SUPackageStaleArpAlreadyUpdated -Package $item -ArpEntries $arp -Config $Config) {
            $item.ReasonCode = 'already_updated_stale_arp'
            $item.Reason = Get-SUReasonTextSafe -Code $item.ReasonCode
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        $isMsstore = Test-SUIsMsstoreSource -Source ([string]$item.Source)
        $resolvedScope = if ($isMsstore) { 'Unknown' } else { Resolve-SUPackageScope -Package $item -ArpEntries $arp }
        $item.Scope = Resolve-SUProviderScope -Source ([string]$item.Source) -Scope $resolvedScope

        $skipUnsafeInstallerValue = Get-SUConfigPropertyValue -Object $Config.winget -Name 'skipUnsafeInstaller' -Default $true
        $skipUnsafeInstaller = if ($null -eq $skipUnsafeInstallerValue) { $true } else { [bool]$skipUnsafeInstallerValue }

        $scopeRejection = Get-SUScopePolicyRejection -Source ([string]$item.Source) -Scope $item.Scope -Config $Config
        if ($null -ne $scopeRejection) {
            $item.ReasonCode = $scopeRejection
            $item.Reason = Get-SUReasonTextSafe -Code $item.ReasonCode
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        $info = Get-SUWingetPackageInfo -Package $item -Config $Config
        $item.InstallerTypes = @($info.InstallerTypes)
        $item.SilentSafe = [bool]$info.SilentSafe
        if ($null -ne $info.PSObject.Properties['Publisher']) { $item.Publisher = $info.Publisher }
        if ($null -ne $info.PSObject.Properties['SignatureVerified']) { $item.SignatureVerified = [bool]$info.SignatureVerified }
        if ($null -ne $info.PSObject.Properties['SilentEvidence'] -and -not [string]::IsNullOrWhiteSpace([string]$info.SilentEvidence)) { $item.SilentEvidence = [string]$info.SilentEvidence }
        if (-not $info.Ok -or -not $info.Applicable) {
            $item.ReasonCode = if (-not $info.Ok) { 'inspection_failed' } else { 'no_applicable_installer' }
            $item.Reason = Get-SUReasonTextSafe -Code $item.ReasonCode
            if ($null -ne $info.Error -and -not [string]::IsNullOrWhiteSpace([string]$info.Error)) { $item.ReasonDetail = [string]$info.Error }
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        if (-not $isMsstore -and $item.Publisher -and -not [string]::IsNullOrWhiteSpace([string]$item.Publisher)) {
            $publisherScope = ''
            if ($item.Scope -eq 'User' -or $item.Scope -eq 'Machine') { $publisherScope = [string]$item.Scope }
            $publisherVersion = ''
            if ($null -ne $item.Version -and -not [string]::IsNullOrWhiteSpace([string]$item.Version) -and -not ([string]$item.Version).Trim().Equals('Unknown', [StringComparison]::OrdinalIgnoreCase)) {
                $publisherVersion = ([string]$item.Version).Trim()
            }
            $matchedArp = @(Find-SUMatchingArpEntries -DisplayName ([string]$item.Name) -Version $publisherVersion -ArpEntries $arp -Publisher '' -Scope $publisherScope -ExactVersionOnly)
            $arpPublishers = @($matchedArp | Where-Object {
                $null -ne $_.PSObject.Properties['Publisher'] -and -not [string]::IsNullOrWhiteSpace((ConvertTo-SUOptionalText $_.Publisher))
            } | ForEach-Object { ConvertTo-SUOptionalText $_.Publisher } | Select-Object -Unique)
            if ($arpPublishers.Count -gt 0) {
                $normalizedPublisher = ConvertTo-SUNormalizedPublisher -Publisher ([string]$item.Publisher)
                $publisherMatched = $false
                if (-not [string]::IsNullOrWhiteSpace($normalizedPublisher)) {
                    foreach ($arpPublisher in $arpPublishers) {
                        if ((ConvertTo-SUNormalizedPublisher -Publisher $arpPublisher).Equals($normalizedPublisher, [StringComparison]::OrdinalIgnoreCase)) {
                            $publisherMatched = $true
                            break
                        }
                    }
                }
                if (-not $publisherMatched) {
                    $item.ReasonCode = 'inspection_failed'
                    $item.Reason = Get-SUReasonTextSafe -Code $item.ReasonCode
                    $item.ReasonDetail = 'publisher_mismatch'
                    $all.Add($item)
                    $skipped.Add($item)
                    continue
                }
            }
        }

        if ($skipUnsafeInstaller -and -not $info.SilentSafe) {
            $item.ReasonCode = 'unsafe_interactive_installer'
            $item.Reason = Get-SUReasonTextSafe -Code $item.ReasonCode
            if ($null -ne $info.PSObject.Properties['SilentCapability']) { $item.ReasonDetail = [string]$info.SilentCapability }
            $all.Add($item)
            $skipped.Add($item)
            continue
        }

        $item.RequiresElevation = (-not $isMsstore -and $item.Scope -eq 'Machine')
        $item.Verified = $true
        $item.Eligible = $true
        $item.Status = 'eligible'
        $all.Add($item)
        $eligible.Add($item)
    }

    $planSourceFailure = Get-SUPlanSourceFailure -Plan ([pscustomobject]@{ DiscoveryErrorText = $discovery.ErrorText; FailedSources = @() }) -Config $Config
    return [pscustomobject]@{
        DiscoverySucceeded = $true
        DiscoveryErrorCode = $null
        DiscoveryErrorText = $discovery.ErrorText
        PartialDiscovery   = [bool]$planSourceFailure.HasPartialFailure
        FailedSources      = @($planSourceFailure.FailedSources)
        All                 = @($all.ToArray())
        Eligible            = @($eligible.ToArray())
        Skipped             = @($skipped.ToArray())
    }
}

function Get-SUHighestVersionText {
    param([string[]]$Versions)
    $best = $null
    foreach ($text in @($Versions | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)) {
        if ($null -eq (ConvertTo-SUVersionParts -Text $text)) { continue }
        if ($null -eq $best) {
            $best = $text
            continue
        }
        $comparison = Compare-SUVersionText -Left $text -Right $best
        if ($null -eq $comparison) { continue }
        if ($comparison -gt 0 -or ($comparison -eq 0 -and [string]::CompareOrdinal($text, $best) -gt 0)) {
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
    $entries = @(Get-SUArpEntries -Scopes @($Scope))
    $matched = @(Find-SUMatchingArpEntries -DisplayName $DisplayName -Version '' -ArpEntries $entries -Publisher '')
    $versions = @($matched | Where-Object {
        $null -ne $_.PSObject.Properties['DisplayVersion'] -and -not [string]::IsNullOrWhiteSpace((ConvertTo-SUOptionalText $_.DisplayVersion))
    } | ForEach-Object { ConvertTo-SUOptionalText $_.DisplayVersion } | Where-Object {
        $_.ToLowerInvariant() -ne 'unknown'
    })
    if ($versions.Count -eq 0) { return $null }
    return (Get-SUHighestVersionText -Versions $versions)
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
    $lineSource = Remove-SUAnsiText -Text $Text
    $lines = @($lineSource -split '[\r\n]+' | ForEach-Object { ($_ -replace '[\x00-\x1F]', '').Trim() } | Where-Object {
        $_ -and $_ -notmatch '^[\-\\|/ ]+$' -and $_ -notmatch '^\s*[\d\.]+ [KMGT]?B\s+' -and
        $_ -notmatch '^\s*\d+(?:\.\d+)?\s*[KMGT]?B\s*(?:/\s*\d+(?:\.\d+)?\s*[KMGT]?B)?\s*(?:\[[#=\-\.\s]*\])?\s*\d{1,3}%\s*$' -and
        -not ($_ -match '(?i)^(Downloading|Installing|Starting|Extracting|Configuring|Registering|Successfully|Found |Searching|Loading|Initializing)\b' -and
              $_ -notmatch '(?i)(error|failed|failure|unable|cannot|refused|0x[0-9a-f]{6,})')
    })
    # WinGet prints these license and agreement notices on every run; they never explain a failure.
    $lines = @($lines | Where-Object {
        $_ -notmatch '(?i)(This application is licensed to you by its owner|Microsoft is not responsible for, nor does it grant any licenses|The following package requires you to accept its license|By accepting you agree to|Do you agree to all the terms)' -and
        $_ -notmatch '(\u6B64\u5E94\u7528\u7A0B\u5E8F\u7531\u5176\u6240\u6709\u8005\u6388\u6743\u7ED9\u4F60|Microsoft \u5BF9\u7B2C\u4E09\u65B9\u7A0B\u5E8F\u5305\u6982\u4E0D\u8D1F\u8D23)'
    })
    $errorLines = @($lines | Where-Object {
        $_ -match '(?i)(error|failed|failure|unable|cannot|refused|denied|abandoned|0x[0-9a-f]{6,}|\u9519\u8BEF|\u5931\u8D25|\u65E0\u6CD5|\u62D2\u7EDD)' -or
        $_ -match '(?i)(no installed package found|requires? interaction|interactive.*required|requires? user (input|action)|agreement (not|was not|is not) accepted|accept.*(source|package)?\s*agreement|agreement.*required|network (reset|timeout|unreachable)|connection reset|reset by peer|timed out|timeout|administrator privileges|requires? elevation|elevation required|run as administrator|not found|no matching package|reboot required|restart required|must be closed|another installation|hash mismatch|signature.*(invalid|failed))'
    })
    if ($errorLines.Count -eq 0) { return '' }
    $summary = ($errorLines | Select-Object -Last 3) -join ' | '
    if ($summary.Length -gt 1200) { $summary = $summary.Substring($summary.Length - 1200) }
    return $summary
}

function Resolve-SUProviderScope {
    param(
        [AllowEmptyString()][string]$Source,
        [object]$Scope = $null
    )
    if (Test-SUIsMsstoreSource -Source $Source) { return 'User' }
    $scopeText = ''
    if ($null -ne $Scope) { $scopeText = ([string]$Scope).Trim() }
    if ($scopeText.Equals('Machine', [StringComparison]::OrdinalIgnoreCase)) { return 'Machine' }
    if ($scopeText.Equals('User', [StringComparison]::OrdinalIgnoreCase)) { return 'User' }
    return 'Unknown'
}

function Get-SUScopePolicyRejection {
    param(
        [AllowEmptyString()][string]$Source,
        [object]$Scope = $null,
        [Parameter(Mandatory = $true)][object]$Config
    )
    $winget = Get-SUConfigPropertyValue -Object $Config -Name 'winget' -Default $null
    $onlyUserScopeValue = Get-SUConfigPropertyValue -Object $winget -Name 'onlyUserScope' -Default $true
    $skipUnknownScopeValue = Get-SUConfigPropertyValue -Object $winget -Name 'skipUnknownScope' -Default $true
    $onlyUserScope = if ($null -eq $onlyUserScopeValue) { $true } else { [bool]$onlyUserScopeValue }
    $skipUnknownScope = if ($null -eq $skipUnknownScopeValue) { $true } else { [bool]$skipUnknownScopeValue }
    $elevationEnabled = $false
    try { $elevationEnabled = [bool](Test-SUAdminModeEnabled -Config $Config) } catch { $elevationEnabled = $false }
    $effectiveScope = Resolve-SUProviderScope -Source $Source -Scope $Scope
    if ($effectiveScope -eq 'Machine' -and -not $elevationEnabled) {
        return 'scope_machine'
    }
    if ($effectiveScope -eq 'Unknown' -and ($skipUnknownScope -or ($onlyUserScope -and -not $elevationEnabled))) {
        return 'scope_unknown'
    }
    return $null
}

function Get-SUPackageUpdateScope {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )
    $sourceText = ''
    if ($null -ne $Package.PSObject.Properties['Source'] -and $null -ne $Package.Source) { $sourceText = ConvertTo-SUOptionalText $Package.Source }
    $scope = ''
    if ($null -ne $Package.PSObject.Properties['Scope'] -and $null -ne $Package.Scope) {
        $scope = ConvertTo-SUOptionalText $Package.Scope
    }
    return (Resolve-SUProviderScope -Source $sourceText -Scope $scope)
}

function Get-SUPackageUpdateArguments {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )
    $id = ''
    if ($null -ne $Package.PSObject.Properties['Id'] -and $null -ne $Package.Id) { $id = ConvertTo-SUOptionalText $Package.Id }
    $source = ''
    if ($null -ne $Package.PSObject.Properties['Source'] -and $null -ne $Package.Source) { $source = ConvertTo-SUOptionalText $Package.Source }
    if (-not (Test-SUPackageIdSafe -Id $id) -or -not (Test-SUSourceNameSafe -Source $source)) {
        throw 'Package ID and source are required and must be safe.'
    }
    if (-not (Test-SUSourceConfigured -Config $Config -Source $source)) {
        throw 'Package source is not enabled.'
    }
    $toVersion = ''
    if ($null -ne $Package.PSObject.Properties['ToVersion'] -and $null -ne $Package.ToVersion) { $toVersion = ConvertTo-SUOptionalText $Package.ToVersion }
    $arguments = @('upgrade', '--id', $id, '--exact')
    if (-not [string]::IsNullOrWhiteSpace($toVersion) -and -not $toVersion.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase)) {
        $arguments += @('--version', $toVersion)
    }
    $arguments += @('--source', $source)
    $isMsstore = Test-SUIsMsstoreSource -Source $source
    if (-not $isMsstore) {
        $scope = Get-SUPackageUpdateScope -Package $Package -Config $Config
        if ($scope -eq 'User') {
            $arguments += @('--scope', 'user')
        }
        elseif ($scope -eq 'Machine' -and (Test-SUAdminModeEnabled -Config $Config)) {
            $arguments += @('--scope', 'machine')
        }
    }
    $arguments += @('--silent', '--accept-package-agreements')
    if (Test-SUIsWingetSource -Source $source) {
        $arguments += '--accept-source-agreements'
    }
    $arguments += @('--disable-interactivity', '--output-locale', 'en-US')
    return $arguments
}

function Get-SUWingetListInstalledVersion {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )
    $script:SULastWingetListDetail = $null
    try {
        $winget = Get-SUWingetExecutable
    }
    catch {
        return $null
    }
    $id = ''
    if ($null -ne $Package.PSObject.Properties['Id'] -and $null -ne $Package.Id) { $id = ConvertTo-SUOptionalText $Package.Id }
    if (-not (Test-SUPackageIdSafe -Id $id)) { return $null }
    $source = ''
    if ($null -ne $Package.PSObject.Properties['Source'] -and $null -ne $Package.Source) { $source = ConvertTo-SUOptionalText $Package.Source }
    if (-not [string]::IsNullOrWhiteSpace($source) -and -not (Test-SUSourceNameSafe -Source $source)) { return $null }
    if (-not [string]::IsNullOrWhiteSpace($source) -and -not (Test-SUSourceConfigured -Config $Config -Source $source)) { return $null }
    $args = @('list', '--id', $id, '--exact')
    if (-not [string]::IsNullOrWhiteSpace($source)) { $args += @('--source', $source) }
    if (Test-SUIsWingetSource -Source $source) { $args += '--accept-source-agreements' }
    $args += @('--disable-interactivity', '--output-locale', 'en-US')
    $timeoutSeconds = [int](Get-SUConfigPropertyValue -Object (Get-SUConfigPropertyValue -Object $Config -Name 'winget') -Name 'discoveryTimeoutSeconds' -Default 180)
    if ($timeoutSeconds -lt 1) { $timeoutSeconds = 180 }
    $capture = $null
    try {
        $capture = Invoke-SUProcessCapture -FilePath $winget -Arguments $args -TimeoutSeconds $timeoutSeconds
    }
    catch {
        return $null
    }
    if ($null -eq $capture) { return $null }
    if ($null -ne $capture.PSObject.Properties['TimedOut'] -and [bool]$capture.TimedOut) { return $null }
    $stdoutText = ''
    if ($null -ne $capture.PSObject.Properties['StdOut'] -and $null -ne $capture.StdOut) { $stdoutText = [string]$capture.StdOut }
    $normalized = Remove-SUAnsiText -Text $stdoutText
    $versions = @()
    foreach ($line in ($normalized -split "[\r\n]+")) {
        $trimmedLine = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmedLine)) { continue }
        if ($trimmedLine -match '^[\-\u2500\u2501=_|+\s]{3,}$') { continue }
        if ($trimmedLine -match '^(?i)(?:Name|\u540D\u79F0|\u540D\u7A31)\s+(?:Id|ID)\s+(?:Version|\u7248\u672C)') { continue }
        $cleanLine = $trimmedLine -replace '[\x00-\x1F\x7F]', ''
        $tokens = @($cleanLine -split '\s+' | Where-Object { $_ -ne '' })
        if ($tokens.Count -lt 3) { continue }
        $idIndex = -1
        for ($i = $tokens.Count - 1; $i -ge 1; $i--) {
            if ($tokens[$i].Equals($id, [StringComparison]::OrdinalIgnoreCase)) {
                $idIndex = $i
                break
            }
        }
        if ($idIndex -lt 1) { continue }
        if (($idIndex + 1) -ge $tokens.Count) { continue }
        $versionText = $tokens[$idIndex + 1].Trim()
        if ([string]::IsNullOrWhiteSpace($versionText)) { continue }
        if ($versionText -match '(?i)^(unknown|n/?a|none|-|\u2014|\u672A\u77E5|\u672A\u77E5\u7248\u672C)$') { continue }
        if ($versionText -notmatch '\d') { continue }
        $versions += $versionText
    }
    if ($versions.Count -eq 0) {
        $script:SULastWingetListDetail = [pscustomobject]@{
            Version   = $null
            RawOutput = $normalized
        }
        return $null
    }
    $resolvedListVersion = Get-SUHighestVersionText -Versions $versions
    $script:SULastWingetListDetail = [pscustomobject]@{
        Version   = $resolvedListVersion
        RawOutput = $normalized
    }
    return $resolvedListVersion
}

function Get-SUInstalledVersionForPackage {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config
    )
    $script:SUPostUpdateVerificationDetail = $null
    $sourceText = ''
    if ($null -ne $Package.PSObject.Properties['Source'] -and $null -ne $Package.Source) { $sourceText = ConvertTo-SUOptionalText $Package.Source }
    $isMsstore = Test-SUIsMsstoreSource -Source $sourceText
    $adminMode = Test-SUAdminModeEnabled -Config $Config
    $scope = Get-SUPackageUpdateScope -Package $Package -Config $Config
    $scopesToCheck = @()
    if ($isMsstore) {
        $scopesToCheck = @('User', 'Machine')
    }
    elseif (-not $adminMode) {
        $scopesToCheck = @('User')
    }
    elseif ($scope -eq 'Machine') {
        $scopesToCheck = @('Machine')
    }
    elseif ($scope -eq 'User') {
        $scopesToCheck = @('User')
    }
    else {
        $scopesToCheck = @('User', 'Machine')
    }
    $displayName = ''
    if ($null -ne $Package.PSObject.Properties['Name'] -and $null -ne $Package.Name) { $displayName = ConvertTo-SUOptionalText $Package.Name }
    $versions = New-Object 'System.Collections.Generic.List[string]'
    foreach ($checkScope in $scopesToCheck) {
        $scopeVersion = Get-SUInstalledVersionForScope -DisplayName $displayName -Scope $checkScope
        if (-not [string]::IsNullOrWhiteSpace($scopeVersion)) { $versions.Add([string]$scopeVersion) }
    }
    $arpVersion = $null
    if ($versions.Count -gt 0) {
        $arpVersion = Get-SUHighestVersionText -Versions $versions.ToArray()
    }
    $arpVersionBeforeList = $arpVersion
    $arpRawText = (@($versions.ToArray()) -join ', ')
    $listVersion = ''
    $listRawOutput = ''
    $fromVersion = ''
    if ($null -ne $Package.PSObject.Properties['FromVersion'] -and $null -ne $Package.FromVersion) { $fromVersion = ConvertTo-SUOptionalText $Package.FromVersion }
    $needsListQuery = $false
    if ($isMsstore) {
        $needsListQuery = $true
    }
    elseif ([string]::IsNullOrWhiteSpace($arpVersion)) {
        $needsListQuery = $true
    }
    elseif (-not [string]::IsNullOrWhiteSpace($fromVersion)) {
        $comparison = Compare-SUVersionText -Left $arpVersion -Right $fromVersion
        if (($null -ne $comparison -and $comparison -eq 0) -or $arpVersion.Equals($fromVersion, [StringComparison]::OrdinalIgnoreCase)) {
            $needsListQuery = $true
        }
    }
    if ($needsListQuery) {
        $script:SULastWingetListDetail = $null
        $listVersionValue = Get-SUWingetListInstalledVersion -Package $Package -Config $Config
        if ($null -ne $listVersionValue) { $listVersion = [string]$listVersionValue }
        if ($null -ne $script:SULastWingetListDetail -and $null -ne $script:SULastWingetListDetail.PSObject.Properties['RawOutput']) {
            $listRawOutput = [string]$script:SULastWingetListDetail.RawOutput
        }
        if (-not [string]::IsNullOrWhiteSpace($listVersion)) {
            if ([string]::IsNullOrWhiteSpace($arpVersion)) {
                $arpVersion = $listVersion
            }
            elseif ($isMsstore) {
                $arpVersion = $listVersion
            }
            else {
                $comparison = Compare-SUVersionText -Left $listVersion -Right $arpVersion
                if ($null -ne $comparison -and $comparison -ge 0) {
                    if ($comparison -gt 0 -or -not $listVersion.Equals($fromVersion, [StringComparison]::OrdinalIgnoreCase)) {
                        $arpVersion = $listVersion
                    }
                }
            }
        }
    }
    $finalVersion = if ([string]::IsNullOrWhiteSpace($arpVersion)) { $null } else { [string]$arpVersion }
    $basis = 'none'
    if (-not [string]::IsNullOrWhiteSpace($arpVersionBeforeList) -and -not [string]::IsNullOrWhiteSpace($listVersion)) { $basis = 'arp+list' }
    elseif (-not [string]::IsNullOrWhiteSpace($arpVersionBeforeList) -and [string]::IsNullOrWhiteSpace($listVersion)) { $basis = 'arp' }
    elseif ([string]::IsNullOrWhiteSpace($arpVersionBeforeList) -and -not [string]::IsNullOrWhiteSpace($listVersion)) { $basis = 'winget_list' }
    $script:SUPostUpdateVerificationDetail = [pscustomobject]@{
        Version      = $finalVersion
        Basis        = $basis
        ArpVersion   = if ([string]::IsNullOrWhiteSpace($arpVersionBeforeList)) { '' } else { [string]$arpVersionBeforeList }
        ListVersion  = $listVersion
        RawArp       = $arpRawText
        RawListOutput = $listRawOutput
    }
    return $finalVersion
}

function ConvertTo-SUFilePathFromIcon {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $value = $Text.Trim()
    if ($value.StartsWith('"')) {
        $end = $value.IndexOf('"', 1)
        if ($end -gt 1) { return $value.Substring(1, $end - 1).Trim() }
    }
    $comma = $value.IndexOf(',')
    if ($comma -gt 0) { $value = $value.Substring(0, $comma) }
    return $value.Trim().Trim('"')
}

function Test-SUAcceptStaleArpId {
    param([AllowEmptyString()][string]$Id, [object]$Config)
    if ([string]::IsNullOrWhiteSpace($Id) -or $null -eq $Config) { return $false }
    $winget = Get-SUConfigPropertyValue -Object $Config -Name 'winget' -Default $null
    $raw = Get-SUConfigPropertyValue -Object $winget -Name 'acceptStaleArpIds' -Default @()
    $idText = $Id.Trim()
    foreach ($entry in @($raw)) {
        if ($null -eq $entry) { continue }
        $pattern = ([string]$entry).Trim()
        if ([string]::IsNullOrWhiteSpace($pattern)) { continue }
        if ($pattern.Equals($idText, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-SUTargetRunningProcesses {
    param([Parameter(Mandatory = $true)][object]$Package)
    $candidates = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $generic = @('app', 'apps', 'update', 'updater', 'setup', 'installer', 'install', 'client', 'service', 'manager', 'helper', 'desktop', 'studio', 'microsoft', 'windows', 'program', 'programs', 'software', 'tools', 'tool', 'launcher', 'runtime', 'server', 'agent', 'portal', 'test', 'demo', 'example', 'mock', 'scope', 'output', 'ghost')
    $name = ''
    if ($null -ne $Package.PSObject.Properties['Name'] -and $null -ne $Package.Name) { $name = ConvertTo-SUOptionalText $Package.Name }
    if (-not [string]::IsNullOrWhiteSpace($name)) {
        $cleaned = $name -replace '\([^)]*\)', ' ' -replace '\[[^\]]*\]', ' ' -replace '(?i)\bv?\d+(?:\.\d+)+', ' ' -replace '[^\x20-\x7E]', ' '
        $fullKey = ($cleaned -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
        if ($fullKey.Length -ge 3 -and -not ($generic -contains $fullKey)) { [void]$candidates.Add($fullKey) }
        foreach ($token in @($cleaned -split '[^A-Za-z0-9]+')) {
            $tokenKey = ([string]$token).Trim().ToLowerInvariant()
            if ($tokenKey.Length -ge 3 -and -not ($generic -contains $tokenKey)) { [void]$candidates.Add($tokenKey) }
        }
    }
    $id = ''
    if ($null -ne $Package.PSObject.Properties['Id'] -and $null -ne $Package.Id) { $id = ConvertTo-SUOptionalText $Package.Id }
    if (-not [string]::IsNullOrWhiteSpace($id)) {
        $parts = @($id -split '\.')
        $lastPart = [string]$parts[$parts.Count - 1]
        $idKey = ($lastPart -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
        if ($idKey.Length -ge 3 -and -not ($generic -contains $idKey)) { [void]$candidates.Add($idKey) }
    }
    try {
        $entries = @(Get-SUArpEntries)
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            $matched = @(Find-SUMatchingArpEntries -DisplayName $name -Version '' -ArpEntries $entries -Publisher '')
            foreach ($entry in $matched) {
                if ($null -ne $entry.PSObject.Properties['DisplayIcon'] -and -not [string]::IsNullOrWhiteSpace([string]$entry.DisplayIcon)) {
                    $iconPath = ConvertTo-SUFilePathFromIcon -Text ([string]$entry.DisplayIcon)
                    $iconLeaf = [IO.Path]::GetFileNameWithoutExtension($iconPath)
                    $iconKey = ($iconLeaf -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
                    if ($iconKey.Length -ge 3 -and -not ($generic -contains $iconKey)) { [void]$candidates.Add($iconKey) }
                }
                if ($null -ne $entry.PSObject.Properties['InstallLocation'] -and -not [string]::IsNullOrWhiteSpace([string]$entry.InstallLocation)) {
                    $loc = ([string]$entry.InstallLocation).Trim().TrimEnd('\', '/')
                    $leaf = ''
                    try { $leaf = [IO.Path]::GetFileName($loc) } catch { $leaf = '' }
                    $leafKey = ($leaf -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
                    if ($leafKey.Length -ge 3 -and -not ($generic -contains $leafKey)) { [void]$candidates.Add($leafKey) }
                }
            }
        }
    }
    catch { }
    if ($candidates.Count -eq 0) { return @() }
    $running = New-Object 'System.Collections.Generic.List[string]'
    try {
        foreach ($proc in @(Get-Process -ErrorAction SilentlyContinue)) {
            if ($null -eq $proc) { continue }
            $procKey = ($proc.ProcessName -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
            if ($candidates.Contains($procKey)) {
                $lowerName = $proc.ProcessName.ToLowerInvariant()
                if (-not $running.Contains($lowerName)) { $running.Add($lowerName) }
            }
        }
    }
    catch { }
    return @($running.ToArray() | Sort-Object)
}

function Get-SUStaleArpEvidence {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [object]$Config,
        [AllowEmptyString()][string]$FromVersion,
        [AllowEmptyString()][string]$ToVersion,
        [AllowEmptyString()][string]$StartedAtUtc,
        [object]$VerificationDetail,
        [AllowEmptyString()][string]$OutputText
    )
    $evidence = New-Object 'System.Collections.Generic.List[string]'
    $fileVersions = New-Object 'System.Collections.Generic.List[string]'
    $filesChecked = 0
    $targetVersionReached = $false
    if ($OutputText -match '(?i)0 changes to ARP were observed') { $evidence.Add('winget_arp_unchanged') }
    if ($null -ne $VerificationDetail) {
        $arp = ''
        if ($null -ne $VerificationDetail.PSObject.Properties['ArpVersion']) { $arp = [string]$VerificationDetail.ArpVersion }
        $list = ''
        if ($null -ne $VerificationDetail.PSObject.Properties['ListVersion']) { $list = [string]$VerificationDetail.ListVersion }
        if (-not [string]::IsNullOrWhiteSpace($arp) -and -not [string]::IsNullOrWhiteSpace($list)) {
            $listComparison = Compare-SUVersionText -Left $list -Right $arp
            if (($null -ne $listComparison -and $listComparison -ne 0) -or (-not $list.Equals($arp, [StringComparison]::OrdinalIgnoreCase))) {
                $evidence.Add('winget_list_differs')
            }
        }
    }
    try {
        $entries = @(Get-SUArpEntries)
        $name = ''
        if ($null -ne $Package.PSObject.Properties['Name'] -and $null -ne $Package.Name) { $name = ConvertTo-SUOptionalText $Package.Name }
        $filePaths = New-Object 'System.Collections.Generic.List[string]'
        $seenPaths = @{}
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            $matched = @(Find-SUMatchingArpEntries -DisplayName $name -Version '' -ArpEntries $entries -Publisher '')
            foreach ($entry in $matched) {
                if ($null -ne $entry.PSObject.Properties['DisplayIcon'] -and -not [string]::IsNullOrWhiteSpace([string]$entry.DisplayIcon)) {
                    $iconPath = ConvertTo-SUFilePathFromIcon -Text ([string]$entry.DisplayIcon)
                    if (-not [string]::IsNullOrWhiteSpace($iconPath) -and (Test-Path -LiteralPath $iconPath -PathType Leaf)) {
                        $key = $iconPath.ToLowerInvariant()
                        if (-not $seenPaths.ContainsKey($key)) { $seenPaths[$key] = $true; $filePaths.Add($iconPath) }
                    }
                }
                if ($null -ne $entry.PSObject.Properties['InstallLocation'] -and -not [string]::IsNullOrWhiteSpace([string]$entry.InstallLocation)) {
                    $loc = ([string]$entry.InstallLocation).Trim()
                    if (Test-Path -LiteralPath $loc -PathType Container) {
                        try {
                            $topFiles = @(Get-ChildItem -LiteralPath $loc -File -ErrorAction SilentlyContinue | Select-Object -First 200)
                            foreach ($file in $topFiles) {
                                $ext = ([string]$file.Extension).ToLowerInvariant()
                                if ($ext -ne '.exe' -and $ext -ne '.dll') { continue }
                                $key = ([string]$file.FullName).ToLowerInvariant()
                                if (-not $seenPaths.ContainsKey($key)) { $seenPaths[$key] = $true; $filePaths.Add([string]$file.FullName) }
                            }
                        }
                        catch { }
                    }
                }
            }
        }
        $startedDate = $null
        if (-not [string]::IsNullOrWhiteSpace($StartedAtUtc)) {
            try { $startedDate = [DateTime]::Parse($StartedAtUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() } catch { $startedDate = $null }
        }
        foreach ($filePath in $filePaths) {
            if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) { continue }
            $filesChecked++
            try {
                $versionInfo = [Diagnostics.FileVersionInfo]::GetVersionInfo($filePath)
                foreach ($candidateVersion in @($versionInfo.ProductVersion, $versionInfo.FileVersion)) {
                    $versionText = ([string]$candidateVersion).Trim()
                    if ([string]::IsNullOrWhiteSpace($versionText)) { continue }
                    if ($null -eq (ConvertTo-SUVersionParts -Text $versionText)) { continue }
                    $normalizedFileVersion = ConvertTo-SUNormalizedFileVersionText -Text $versionText
                    if ([string]::IsNullOrWhiteSpace($normalizedFileVersion)) { continue }
                    if (-not $fileVersions.Contains($normalizedFileVersion)) { $fileVersions.Add($normalizedFileVersion) }
                    $aheadOfFrom = $true
                    $fromIsUnknown = ([string]::IsNullOrWhiteSpace($FromVersion) -or $FromVersion.Trim().Equals('Unknown', [StringComparison]::OrdinalIgnoreCase))
                    if (-not $fromIsUnknown) {
                        $fileCompare = Compare-SUVersionText -Left $normalizedFileVersion -Right $FromVersion
                        if ($null -ne $fileCompare -and $fileCompare -gt 0) { $evidence.Add('file_version_ahead') }
                        if ($null -eq $fileCompare -or $fileCompare -le 0) { $aheadOfFrom = $false }
                    }
                    if ($aheadOfFrom -and (Test-SUFileVersionCoversTarget -FileVersion $normalizedFileVersion -TargetVersion $ToVersion)) {
                        $targetVersionReached = $true
                    }
                }
            }
            catch { }
            if ($null -ne $startedDate) {
                try {
                    $fileItem = Get-Item -LiteralPath $filePath -ErrorAction SilentlyContinue
                    if ($null -ne $fileItem -and $fileItem.LastWriteTimeUtc -ge $startedDate.AddSeconds(-5)) {
                        $evidence.Add('files_modified_during_update')
                    }
                }
                catch { }
            }
        }
    }
    catch { }
    $uniqueEvidence = @($evidence.ToArray() | Select-Object -Unique)
    return [pscustomobject]@{
        Suspected           = ($uniqueEvidence.Count -gt 0)
        Evidence            = $uniqueEvidence
        FileVersions        = @($fileVersions.ToArray())
        FilesChecked        = $filesChecked
        TargetVersionReached = [bool]$targetVersionReached
    }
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

function New-SUFailedPackageUpdateResult {
    param(
        [object]$Package,
        [string]$ErrorCode,
        [AllowEmptyString()][string]$ErrorText,
        [string]$StartedAtUtc,
        [object]$Watch
    )
    $fromVersion = ''
    if ($null -ne $Package -and $null -ne $Package.PSObject.Properties['FromVersion'] -and $null -ne $Package.FromVersion) {
        $fromVersion = ConvertTo-SUOptionalText $Package.FromVersion
    }
    $duration = 0.0
    if ($null -ne $Watch) { $duration = [math]::Round($Watch.Elapsed.TotalSeconds, 1) }
    return [pscustomobject]@{
        Status              = 'failed'
        ExitCode            = $null
        ExitCodeHex         = $null
        ErrorCode           = $ErrorCode
        ErrorText           = $ErrorText
        FromVersion         = $fromVersion
        AfterVersion        = $null
        StartedAtUtc        = $StartedAtUtc
        EndedAtUtc          = Get-SUNowUtcString
        DurationSeconds     = $duration
        TimedOut            = $false
        LeavingProcess      = $false
        ProcessId           = $null
        UserInterrupted     = $false
        InterruptReason     = $null
        SafeCancelRequested = $false
        Verification        = 'none'
        ReasonText          = if (-not [string]::IsNullOrWhiteSpace($ErrorCode)) { Get-SUReasonTextSafe -Code $ErrorCode } else { '' }
        VerificationEvidence = @()
        VerificationRawArp   = ''
        VerificationRawList  = ''
        RunningProcessesBefore = @()
        StaleArpAccepted     = $false
        AcceptedStaleArpErrorCode = $null
        StaleArpSuspected    = $false
    }
}

function Invoke-SUPackageUpdate {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][object]$Config,
        [switch]$Manual
    )

    Initialize-SUDirectories
    $startedAt = Get-SUNowUtcString
    $watch = [Diagnostics.Stopwatch]::StartNew()

    $packageId = ''
    if ($null -ne $Package.PSObject.Properties['Id'] -and $null -ne $Package.Id) { $packageId = ConvertTo-SUOptionalText $Package.Id }
    $packageName = ''
    if ($null -ne $Package.PSObject.Properties['Name'] -and $null -ne $Package.Name) { $packageName = ConvertTo-SUOptionalText $Package.Name }
    $packageSource = ''
    if ($null -ne $Package.PSObject.Properties['Source'] -and $null -ne $Package.Source) { $packageSource = ConvertTo-SUOptionalText $Package.Source }
    if ([string]::IsNullOrWhiteSpace($packageId) -or [string]::IsNullOrWhiteSpace($packageSource)) {
        return (New-SUFailedPackageUpdateResult -Package $Package -ErrorCode 'inspection_failed' -ErrorText 'Package ID and source are required.' -StartedAtUtc $startedAt -Watch $watch)
    }

    $filterReason = Test-SUPackageFilter -Config $Config -Id $packageId -Name $packageName -Source $packageSource
    if ($filterReason) {
        return (New-SUFailedPackageUpdateResult -Package $Package -ErrorCode $filterReason -ErrorText (Get-SUReasonTextSafe -Code $filterReason) -StartedAtUtc $startedAt -Watch $watch)
    }

    $preFromVersion = ''
    if ($null -ne $Package.PSObject.Properties['FromVersion'] -and $null -ne $Package.FromVersion) { $preFromVersion = ConvertTo-SUOptionalText $Package.FromVersion }
    elseif ($null -ne $Package.PSObject.Properties['Version'] -and $null -ne $Package.Version) { $preFromVersion = ConvertTo-SUOptionalText $Package.Version }
    $preToVersion = ''
    if ($null -ne $Package.PSObject.Properties['ToVersion'] -and $null -ne $Package.ToVersion) { $preToVersion = ConvertTo-SUOptionalText $Package.ToVersion }
    elseif ($null -ne $Package.PSObject.Properties['Available'] -and $null -ne $Package.Available) { $preToVersion = ConvertTo-SUOptionalText $Package.Available }
    if (Test-SUVersionDowngradeBlocked -FromVersion $preFromVersion -ToVersion $preToVersion) {
        return (New-SUFailedPackageUpdateResult -Package $Package -ErrorCode 'downgrade_blocked' -ErrorText (Get-SUReasonTextSafe -Code 'downgrade_blocked') -StartedAtUtc $startedAt -Watch $watch)
    }

    $isMsstore = Test-SUIsMsstoreSource -Source $packageSource
    if (-not $isMsstore) {
        $scope = Get-SUPackageUpdateScope -Package $Package -Config $Config
        if ($scope -eq 'Machine' -and -not (Test-SUAdminModeEnabled -Config $Config)) {
            return (New-SUFailedPackageUpdateResult -Package $Package -ErrorCode 'scope_machine' -ErrorText (Get-SUReasonTextSafe -Code 'scope_machine') -StartedAtUtc $startedAt -Watch $watch)
        }
    }

    $winget = $null
    $args = $null
    try {
        $winget = Get-SUWingetExecutable
        $args = @(Get-SUPackageUpdateArguments -Package $Package -Config $Config)
    }
    catch {
        $rawError = ([string]$_.Exception.Message) -replace '[\r\n]+', ' '
        $rawError = $rawError.Trim()
        $failureCode = 'winget_failed'
        if ($rawError -match '(?i)untrusted|outside the trusted WindowsApps|allowUntrustedPath') { $failureCode = 'winget_untrusted_path' }
        elseif ($rawError -match '(?i)winget\.exe.*(not found|missing)|not be found|missing.*winget') { $failureCode = 'winget_missing' }
        if ([string]::IsNullOrWhiteSpace($rawError)) { $rawError = Get-SUReasonTextSafe -Code $failureCode }
        return (New-SUFailedPackageUpdateResult -Package $Package -ErrorCode $failureCode -ErrorText $rawError -StartedAtUtc $startedAt -Watch $watch)
    }
    $id = [Guid]::NewGuid().ToString('N')
    $stdoutPath = Join-Path (Get-SUPath 'temp') "winget-$id.out"
    $stderrPath = Join-Path (Get-SUPath 'temp') "winget-$id.err"
    $argumentString = ConvertTo-SUArgumentString -Arguments $args
    $runningProcessesBefore = @()
    try { $runningProcessesBefore = @(Get-SUTargetRunningProcesses -Package $Package) } catch { $runningProcessesBefore = @() }
    $progressFromVersion = ''
    if ($null -ne $Package.PSObject.Properties['FromVersion'] -and $null -ne $Package.FromVersion) { $progressFromVersion = ConvertTo-SUOptionalText $Package.FromVersion }
    $progressToVersion = ''
    if ($null -ne $Package.PSObject.Properties['ToVersion'] -and $null -ne $Package.ToVersion) { $progressToVersion = ConvertTo-SUOptionalText $Package.ToVersion }
    $script:SUProgressPackageStarted = [int]$script:SUProgressPackageStarted + 1
    $progressIndex = [int]$script:SUProgressPackageStarted
    $progressTotal = [int]$script:SUProgressPackageTotal
    Write-SULog -Event 'package_update_started' -Level 'DEBUG' -Config $Config -Data @{
        package_id = $packageId; source = $packageSource; manual = [bool]$Manual
        from_version = $progressFromVersion; to_version = $progressToVersion
        command_line = $argumentString; winget = $winget
    }
    Write-SUProgressEvent -Event 'package_start' -Data @{
        packageId = $packageId; name = $packageName; fromVersion = $progressFromVersion; toVersion = $progressToVersion
        index = $progressIndex; total = $progressTotal
    }
    $progressState = $null
    $process = $null
    try {
        $process = Start-SUWingetProcess -FilePath $winget -ArgumentList $argumentString `
            -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
        try { [void]$process.Handle } catch { }
        if (Test-SUProgressEnabled) {
            $progressState = New-SUWingetProgressState -PackageId $packageId -Name $packageName -StdOutPath $stdoutPath -StdErrPath $stderrPath -Index $progressIndex -Total $progressTotal
        }
    }
    catch {
        $startError = Get-SUErrorSummary -Text ([string]$_.Exception.Message)
        Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
        [void](Write-SUTransactionLog -Name "update-$packageId-start-failed" -Body (
            "package_id=$packageId`r`ncommand_line=$argumentString`r`nwinget=$winget`r`n" +
            "started_at_utc=$startedAt`r`nstatus=failed`r`nerror_code=winget_failed`r`n" +
            "start_error=$([string]$_.Exception.Message)`r`n"))
        Write-SULog -Event 'package_update_start_failed' -Level 'ERROR' -Config $Config -Data @{
            package_id = $packageId; error = [string]$_.Exception.Message; command_line = $argumentString
        }
        Write-SUProgressEvent -Event 'package_end' -Data @{
            packageId = $packageId; name = $packageName; status = 'failed'; errorCode = 'winget_failed'
            errorText = $startError; afterVersion = $null; index = $progressIndex; total = $progressTotal
        }
        return (New-SUFailedPackageUpdateResult -Package $Package -ErrorCode 'winget_failed' -ErrorText $startError -StartedAtUtc $startedAt -Watch $watch)
    }
    $pollMs = [math]::Max(100, [int]$Config.interruption.pollIntervalMilliseconds)
    $timeoutSeconds = [double]$Config.winget.packageTimeoutMinutes * 60.0
    $idleThresholdSeconds = [double]$Config.monitor.idleThresholdMinutes * 60.0
    $interrupted = $false
    $interruptReason = $null
    $loggedInterruptReason = $null
    $safeCancelAttempted = $false
    $timedOut = $false
    $safeCancelRequested = $false
    $safeCancelIds = @($Config.interruption.safeCancelPackageIds)

    while ($true) {
        if ($null -ne $progressState) { try { Read-SUWingetProgressOutput -State $progressState } catch { } }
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
                if ($loggedInterruptReason -ne $interruptReason) {
                    $loggedInterruptReason = $interruptReason
                    Write-SULog -Event 'user_interrupt_waiting' -Config $Config -Data @{
                        package_id = $Package.Id; process_id = $process.Id; reason = $interruptReason
                    }
                }
                if (-not $safeCancelAttempted -and ($safeCancelIds -contains [string]$Package.Id)) {
                    $safeCancelAttempted = $true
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
    $rawStdOut = ''
    $rawStdErr = ''
    $timedOutProcessLeaking = $false
    if (-not $timedOut) {
        try { $process.WaitForExit() } catch { }
        try {
            $rawExitCode = $process.ExitCode
            if ($null -ne $rawExitCode) { $exitCode = [int]$rawExitCode }
        }
        catch { $exitCode = $null }
        Start-Sleep -Milliseconds 150
        if ($null -ne $progressState) { try { Read-SUWingetProgressOutput -State $progressState -Flush } catch { } }
        $rawStdOut = Read-SUTextFileAuto -Path $stdoutPath
        $rawStdErr = Read-SUTextFileAuto -Path $stderrPath
        $combined = ($rawStdOut + "`n" + $rawStdErr).Trim()
        Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
    }
    else {
        $timedOutProcessLeaking = [bool](Stop-SUWingetProcessTree -Process $process)
        if ($null -ne $progressState) { try { Read-SUWingetProgressOutput -State $progressState -Flush } catch { } }
        $rawStdOut = Read-SUTextFileAuto -Path $stdoutPath
        $rawStdErr = Read-SUTextFileAuto -Path $stderrPath
        $combined = $rawStdOut + "`n" + $rawStdErr
        if (-not $timedOutProcessLeaking) { Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue }
    }
    $endedAt = Get-SUNowUtcString

    $afterVersion = $null
    $installDetail = $null
    if (-not $timedOut) {
        $script:SUPostUpdateVerificationDetail = $null
        $afterVersion = Get-SUInstalledVersionForPackage -Package $Package -Config $Config
        $installDetail = $script:SUPostUpdateVerificationDetail
        if ($null -eq $installDetail) {
            $afterDetailText = if ($null -ne $afterVersion) { ConvertTo-SUOptionalText $afterVersion } else { '' }
            $installDetail = [pscustomobject]@{
                Version       = if ([string]::IsNullOrWhiteSpace($afterDetailText)) { $null } else { $afterDetailText }
                Basis         = if ([string]::IsNullOrWhiteSpace($afterDetailText)) { 'none' } else { 'arp' }
                ArpVersion    = $afterDetailText
                ListVersion   = ''
                RawArp        = $afterDetailText
                RawListOutput = ''
            }
        }
    }

    $status = 'failed'
    $errorCode = $null
    $verification = 'none'
    $verificationBasis = 'none'
    $verificationRawArp = ''
    $verificationRawList = ''
    $verificationEvidence = @()
    $staleArpSuspected = $false
    $staleArpAccepted = $false
    $staleArpTargetReached = $false
    $acceptedStaleErrorCode = $null
    if ($null -ne $installDetail) {
        if ($null -ne $installDetail.PSObject.Properties['Basis'] -and -not [string]::IsNullOrWhiteSpace([string]$installDetail.Basis)) {
            $verificationBasis = [string]$installDetail.Basis
            $verification = $verificationBasis
        }
        if ($null -ne $installDetail.PSObject.Properties['RawArp']) { $verificationRawArp = [string]$installDetail.RawArp }
        if ($null -ne $installDetail.PSObject.Properties['RawListOutput']) { $verificationRawList = [string]$installDetail.RawListOutput }
    }
    $fromVersion = ''
    if ($null -ne $Package.PSObject.Properties['FromVersion'] -and $null -ne $Package.FromVersion) { $fromVersion = ConvertTo-SUOptionalText $Package.FromVersion }
    $toVersion = ''
    if ($null -ne $Package.PSObject.Properties['ToVersion'] -and $null -ne $Package.ToVersion) { $toVersion = ConvertTo-SUOptionalText $Package.ToVersion }
    $afterText = if ($null -ne $afterVersion) { ConvertTo-SUOptionalText $afterVersion } else { '' }
    $normalizedCombined = Remove-SUAnsiText -Text ([string]$combined)

    $noApplicableText = ($normalizedCombined -match '(?i)No applicable (update|installer) found|No installed package found matching input criteria|No package found matching input criteria')
    $noApplicableExit = ($null -ne $exitCode -and [int]$exitCode -eq -1978335189)
    if ($timedOut) {
        $errorCode = 'package_timeout'
    }
    elseif ($noApplicableText -or $noApplicableExit) {
        $errorCode = 'no_applicable_update'
        $status = 'skipped'
    }
    elseif ($exitCode -eq 0) {
            $fromIsUnknown = ([string]::IsNullOrWhiteSpace($fromVersion) -or $fromVersion.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase))
            $toIsUnknown = ([string]::IsNullOrWhiteSpace($toVersion) -or $toVersion.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase))

            if (-not [string]::IsNullOrWhiteSpace($afterText)) {
                $afterParts = ConvertTo-SUVersionParts -Text $afterText
                $fromParts = if ($fromIsUnknown) { $null } else { ConvertTo-SUVersionParts -Text $fromVersion }
                $toParts = if ($toIsUnknown) { $null } else { ConvertTo-SUVersionParts -Text $toVersion }
                if ($null -eq $afterParts) {
                    $errorCode = 'version_unparseable'
                }
                elseif ((-not $fromIsUnknown) -and $null -eq $fromParts) {
                    $errorCode = 'version_unparseable'
                }
                elseif ((-not $toIsUnknown) -and $null -eq $toParts) {
                    $errorCode = 'version_unparseable'
                }
                else {
                    $afComparison = $null
                    if (-not $fromIsUnknown) { $afComparison = Compare-SUVersionText -Left $afterText -Right $fromVersion }
                    if ($null -ne $afComparison -and $afComparison -lt 0) {
                        $errorCode = 'version_downgrade'
                    }
                    elseif ($null -ne $afComparison -and $afComparison -eq 0) {
                        $staleEvidenceResult = Get-SUStaleArpEvidence -Package $Package -Config $Config -FromVersion $fromVersion -ToVersion $toVersion -StartedAtUtc $startedAt -VerificationDetail $installDetail -OutputText $normalizedCombined
                        if ($null -ne $staleEvidenceResult) {
                            $verificationEvidence = @($staleEvidenceResult.Evidence)
                            if ([bool]$staleEvidenceResult.Suspected) { $staleArpSuspected = $true }
                            if ($null -ne $staleEvidenceResult.PSObject.Properties['TargetVersionReached'] -and [bool]$staleEvidenceResult.TargetVersionReached) {
                                $staleArpTargetReached = $true
                            }
                        }
                        if ($staleArpTargetReached) {
                            $status = 'success'
                            $verification = 'stale_arp_file_version'
                            $verificationBasis = 'stale_arp_file_version'
                            $errorCode = $null
                        }
                        elseif ($staleArpSuspected) { $errorCode = 'version_unverified_stale_arp' }
                        else { $errorCode = 'version_not_changed' }
                    }
                    else {
                        $atComparison = $null
                        if (-not $toIsUnknown) { $atComparison = Compare-SUVersionText -Left $afterText -Right $toVersion }
                        if ($null -ne $atComparison -and $atComparison -lt 0) {
                            $errorCode = 'version_mismatch'
                        }
                        elseif ($fromIsUnknown -and $toIsUnknown) {
                            $errorCode = 'version_unverified'
                        }
                        else {
                            $status = 'success'
                            if ($verificationBasis -ne 'none') { $verification = $verificationBasis }
                            else { $verification = 'arp' }
                        }
                    }
                }
            }
            else {
                $allowOutputOnlyValue = Get-SUConfigPropertyValue -Object (Get-SUConfigPropertyValue -Object $Config -Name 'winget' -Default $null) -Name 'allowOutputOnlyVerification' -Default $false
                $allowOutputOnly = if ($null -eq $allowOutputOnlyValue) { $false } else { [bool]$allowOutputOnlyValue }
                $explicitSuccess = ($normalizedCombined -match '(?i)(Successfully installed|successfully upgraded|installed successfully|\u6210\u529F\u5B89\u88C5|\u5DF2\u6210\u529F)')
                if ($allowOutputOnly -and $explicitSuccess) {
                    $status = 'success'
                    $verification = 'winget_output'
                }
                else {
                    $errorCode = 'version_unverified'
                }
            }
    }
    else {
        $errorCode = 'winget_failed'
    }

    if ($status -ne 'success' -and ($errorCode -eq 'version_not_changed' -or $errorCode -eq 'version_unverified_stale_arp')) {
        if (Test-SUAcceptStaleArpId -Id $packageId -Config $Config) {
            $acceptedStaleErrorCode = $errorCode
            $staleArpAccepted = $true
            $status = 'success'
            $errorCode = $null
        }
    }

    $processId = $null
    try { $processId = $process.Id } catch { }
    $leavingProcess = [bool]($timedOut -and $timedOutProcessLeaking)
    if ($timedOut -and -not $timedOutProcessLeaking) { $processId = $null }
    try { $process.Dispose() } catch { }
    $reasonText = ''
    if (-not [string]::IsNullOrWhiteSpace($errorCode)) { $reasonText = Get-SUReasonTextSafe -Code $errorCode }
    $resultErrorText = if ($status -eq 'success') { '' } else { Get-SUErrorSummary -Text $combined }
    if ($status -ne 'success' -and $runningProcessesBefore.Count -gt 0 -and ($errorCode -eq 'version_not_changed' -or $errorCode -eq 'version_unverified_stale_arp')) {
        $runningHint = 'target process was running before update: ' + (@($runningProcessesBefore) -join ', ')
        if ([string]::IsNullOrWhiteSpace($resultErrorText)) { $resultErrorText = $runningHint }
        else { $resultErrorText = $resultErrorText + ' | ' + $runningHint }
    }
    if ($status -ne 'success' -and [string]::IsNullOrWhiteSpace($resultErrorText) -and -not [string]::IsNullOrWhiteSpace($reasonText)) {
        $resultErrorText = $reasonText
    }
    $durationSeconds = [math]::Round($watch.Elapsed.TotalSeconds, 1)

    # Keep the complete raw transcript so an unexplained failure can be diagnosed after the fact.
    $transcript = New-Object 'System.Text.StringBuilder'
    [void]$transcript.AppendLine("package_id=$packageId")
    [void]$transcript.AppendLine("package_name=$packageName")
    [void]$transcript.AppendLine("source=$packageSource")
    [void]$transcript.AppendLine("manual=$([bool]$Manual)")
    [void]$transcript.AppendLine("started_at_utc=$startedAt")
    [void]$transcript.AppendLine("ended_at_utc=$endedAt")
    [void]$transcript.AppendLine("duration_seconds=$durationSeconds")
    [void]$transcript.AppendLine("winget_executable=$winget")
    [void]$transcript.AppendLine("command_line=$argumentString")
    [void]$transcript.AppendLine("process_id=$processId")
    [void]$transcript.AppendLine("exit_code=$(if ($null -ne $exitCode) { $exitCode } else { '' })")
    [void]$transcript.AppendLine("exit_code_hex=$(if ($null -ne $exitCode) { Get-SUExitCodeHex -ExitCode $exitCode } else { '' })")
    [void]$transcript.AppendLine("timed_out=$([bool]$timedOut)")
    [void]$transcript.AppendLine("interrupted=$([bool]$interrupted)")
    [void]$transcript.AppendLine("interrupt_reason=$(if ($null -ne $interruptReason) { $interruptReason } else { '' })")
    [void]$transcript.AppendLine("from_version=$fromVersion")
    [void]$transcript.AppendLine("to_version=$toVersion")
    [void]$transcript.AppendLine("after_version=$afterText")
    [void]$transcript.AppendLine("status=$status")
    [void]$transcript.AppendLine("error_code=$(if ($null -ne $errorCode) { $errorCode } else { '' })")
    [void]$transcript.AppendLine("reason_text=$reasonText")
    [void]$transcript.AppendLine("verification=$verification")
    [void]$transcript.AppendLine("verification_basis=$verificationBasis")
    [void]$transcript.AppendLine("verification_raw_arp=$verificationRawArp")
    [void]$transcript.AppendLine("verification_raw_list=$verificationRawList")
    [void]$transcript.AppendLine("verification_evidence=$(@($verificationEvidence) -join ',')")
    [void]$transcript.AppendLine("stale_arp_suspected=$([bool]$staleArpSuspected)")
    [void]$transcript.AppendLine("stale_arp_target_reached=$([bool]$staleArpTargetReached)")
    [void]$transcript.AppendLine("stale_arp_accepted=$([bool]$staleArpAccepted)")
    [void]$transcript.AppendLine("accepted_stale_arp_error_code=$(if ($null -ne $acceptedStaleErrorCode) { $acceptedStaleErrorCode } else { '' })")
    [void]$transcript.AppendLine("running_processes_before=$(@($runningProcessesBefore) -join ',')")
    [void]$transcript.AppendLine("error_summary=$resultErrorText")
    [void]$transcript.AppendLine('')
    [void]$transcript.AppendLine('=== stdout (raw) ===')
    [void]$transcript.AppendLine($rawStdOut)
    [void]$transcript.AppendLine('=== stderr (raw) ===')
    [void]$transcript.AppendLine($rawStdErr)
    $transcriptPath = Write-SUTransactionLog -Name "update-$packageId" -Body $transcript.ToString()
    Write-SULog -Event 'package_update_finished' -Config $Config -Data @{
        package_id = $packageId; status = $status; error_code = $errorCode
        exit_code = $exitCode; duration_seconds = $durationSeconds
        from_version = $fromVersion; to_version = $toVersion; after_version = $afterText
        timed_out = [bool]$timedOut; transcript = $transcriptPath
        verification = $verification; verification_basis = $verificationBasis
        verification_evidence = (@($verificationEvidence) -join ',')
        stale_arp_suspected = [bool]$staleArpSuspected; stale_arp_accepted = [bool]$staleArpAccepted
        stale_arp_target_reached = [bool]$staleArpTargetReached
        running_processes_before = (@($runningProcessesBefore) -join ',')
        reason_text = $reasonText
    }
    Write-SUProgressEvent -Event 'package_end' -Data @{
        packageId = $packageId; name = $packageName; status = $status; errorCode = $errorCode
        errorText = $resultErrorText; reasonText = $reasonText; verification = $verification
        fromVersion = $fromVersion; afterVersion = $afterVersion
        exitCode = $exitCode; timedOut = [bool]$timedOut; durationSeconds = $durationSeconds
        index = $progressIndex; total = $progressTotal
    }
    return [pscustomobject]@{
        Status              = $status
        ExitCode            = $exitCode
        ExitCodeHex         = if ($null -ne $exitCode) { Get-SUExitCodeHex -ExitCode $exitCode } else { $null }
        ErrorCode           = $errorCode
        ErrorText           = $resultErrorText
        ReasonText          = $reasonText
        FromVersion         = $fromVersion
        AfterVersion        = $afterVersion
        StartedAtUtc        = $startedAt
        EndedAtUtc          = $endedAt
        DurationSeconds     = $durationSeconds
        TimedOut            = $timedOut
        LeavingProcess      = $leavingProcess
        ProcessId           = $processId
        UserInterrupted     = $interrupted
        InterruptReason     = $interruptReason
        SafeCancelRequested = $safeCancelRequested
        Verification        = $verification
        VerificationBasis   = $verificationBasis
        VerificationEvidence = @($verificationEvidence)
        VerificationRawArp  = $verificationRawArp
        VerificationRawList = $verificationRawList
        RunningProcessesBefore = @($runningProcessesBefore)
        StaleArpSuspected   = [bool]$staleArpSuspected
        StaleArpAccepted    = [bool]$staleArpAccepted
        StaleArpTargetReached = [bool]$staleArpTargetReached
        AcceptedStaleArpErrorCode = $acceptedStaleErrorCode
    }
}
