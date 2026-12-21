function Get-SUDefaultHistory {
    return [pscustomobject]@{
        schemaVersion = 1
        entries       = @()
    }
}

function Get-SUHistoryValue {
    param([object]$Object, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Object) { return '' }
    $property = $null
    foreach ($candidate in $Object.PSObject.Properties) {
        if ($candidate.Name -ieq $Name) { $property = $candidate; break }
    }
    if ($null -eq $property -or $null -eq $property.Value) { return '' }
    return $property.Value
}

function Get-SUHistorySkipKey {
    param([object]$Entry)
    if ($null -eq $Entry) { return $null }
    $status = [string](Get-SUHistoryValue -Object $Entry -Name 'Status')
    if (-not $status.Equals('skipped', [StringComparison]::OrdinalIgnoreCase)) { return $null }
    $packageId = ([string](Get-SUHistoryValue -Object $Entry -Name 'PackageId')).Trim().ToLowerInvariant()
    $reasonCode = ([string](Get-SUHistoryValue -Object $Entry -Name 'ReasonCode')).Trim().ToLowerInvariant()
    $fromVersion = ([string](Get-SUHistoryValue -Object $Entry -Name 'FromVersion')).Trim()
    $toVersion = ([string](Get-SUHistoryValue -Object $Entry -Name 'ToVersion')).Trim()
    $source = ([string](Get-SUHistoryValue -Object $Entry -Name 'Source')).Trim().ToLowerInvariant()
    return ($packageId + '|' + $reasonCode + '|' + $fromVersion + '|' + $toVersion + '|' + $source)
}

function Compress-SUHistoryEntries {
    param([object[]]$Entries = @())

    $items = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in @($Entries)) {
        if ($null -ne $entry) { $items.Add($entry) }
    }
    if ($items.Count -lt 2) {
        return @($items.ToArray())
    }

    $lastIndex = @{}
    for ($i = 0; $i -lt $items.Count; $i++) {
        $key = Get-SUHistorySkipKey -Entry $items[$i]
        if ($null -ne $key) { $lastIndex[$key] = $i }
    }
    $result = New-Object 'System.Collections.Generic.List[object]'
    for ($i = 0; $i -lt $items.Count; $i++) {
        $key = Get-SUHistorySkipKey -Entry $items[$i]
        if ($null -eq $key -or [int]$lastIndex[$key] -eq $i) {
            $result.Add($items[$i])
        }
    }
    return @($result.ToArray())
}

function Read-SUHistory {
    $path = Get-SUPath 'history'
    if (-not (Test-Path -LiteralPath $path)) {
        return (Get-SUDefaultHistory)
    }
    try {
        $history = Read-SUJsonFile -Path $path
        if ($null -eq $history.PSObject.Properties['entries'] -or $null -eq $history.entries) {
            $history | Add-Member -NotePropertyName entries -NotePropertyValue @() -Force
        }
        $history.entries = @(Compress-SUHistoryEntries -Entries @($history.entries))
        return $history
    }
    catch {
        return (Get-SUDefaultHistory)
    }
}

function Initialize-SUHistoryFileIfMissing {
    if (-not (Test-Path -LiteralPath (Get-SUPath 'history'))) {
        Write-SUJsonAtomic -Path (Get-SUPath 'history') -Object (Get-SUDefaultHistory) -Depth 10
    }
}

function Add-SUHistoryEntry {
    param(
        [Parameter(Mandatory = $true)][object]$Entry,
        [object]$Config
    )

    $lock = Enter-SUResourceLock -Kind 'History' -TimeoutMilliseconds 5000
    if ($null -eq $lock) {
        Write-SULog -Event 'history_lock_failed' -Level 'WARN' -Config $Config
        return
    }
    try {
        $history = Read-SUHistory
        if ($null -eq $Config) {
            try { $Config = Read-SUConfig } catch { $Config = $null }
        }
        $maxEntries = 1000
        if ($null -ne $Config -and $null -ne $Config.history) {
            $maxEntries = [int]$Config.history.maxEntries
        }
        $list = New-Object 'System.Collections.Generic.List[object]'
        foreach ($existing in @($history.entries)) {
            if ($null -ne $existing) { $list.Add($existing) }
        }
        $list.Add($Entry)
        $compressed = @(Compress-SUHistoryEntries -Entries @($list.ToArray()))
        $kept = New-Object 'System.Collections.Generic.List[object]'
        foreach ($entry in $compressed) {
            if ($null -ne $entry) { $kept.Add($entry) }
        }
        while ($maxEntries -gt 0 -and $kept.Count -gt $maxEntries) {
            $kept.RemoveAt(0)
        }
        $history.entries = @($kept.ToArray())
        Write-SUJsonAtomic -Path (Get-SUPath 'history') -Object $history -Depth 12
    }
    finally {
        Exit-SUResourceLock -Lock $lock
    }
}

function Get-SUHistoryTail {
    param([int]$Count = 20)
    $history = Read-SUHistory
    $entries = @($history.entries)
    if ($entries.Count -le $Count) {
        return $entries
    }
    return @($entries[($entries.Count - $Count)..($entries.Count - 1)])
}
