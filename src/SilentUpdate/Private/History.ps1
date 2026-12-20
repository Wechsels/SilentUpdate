function Get-SUDefaultHistory {
    return [pscustomobject]@{
        schemaVersion = 1
        entries       = @()
    }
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
        while ($list.Count -gt $maxEntries) {
            $list.RemoveAt(0)
        }
        $history.entries = @($list.ToArray())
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
