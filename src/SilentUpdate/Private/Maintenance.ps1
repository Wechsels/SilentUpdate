function Copy-SUQueueItem {
    param([Parameter(Mandatory = $true)][object]$Item)
    $copy = (($Item | ConvertTo-Json -Depth 8 -Compress) | ConvertFrom-Json)
    return (Repair-SUQueueItemShape -Item $copy)
}

function Repair-SUQueueItemShape {
    param([Parameter(Mandatory = $true)][object]$Item)
    $defaults = [ordered]@{
        Id = ''; Name = ''; Source = 'winget'; FromVersion = ''; ToVersion = ''; Scope = 'Unknown'
        InstallerTypes = @(); Status = 'pending'; AttemptsToday = 0; AttemptDate = $null; TotalAttempts = 0
        NextEligibleAtUtc = $null; LastAttemptAtUtc = $null; LastExitCode = $null; LastExitCodeHex = $null
        LastErrorCode = $null; LastErrorText = $null; LastDurationSeconds = $null
    }
    foreach ($key in $defaults.Keys) {
        $property = $Item.PSObject.Properties[$key]
        if ($null -eq $property) {
            $Item | Add-Member -NotePropertyName $key -NotePropertyValue $defaults[$key]
            continue
        }
        if ($key -eq 'Scope') {
            if ($null -eq $property.Value -or [string]::IsNullOrWhiteSpace([string]$property.Value)) {
                $Item.Scope = 'Unknown'
            }
        }
    }
    return $Item
}

function New-SUQueueItemFromPackage {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][string]$NowUtc
    )
    $sourceValue = if ($null -ne $Package.PSObject.Properties['Source'] -and $null -ne $Package.Source) { [string]$Package.Source } else { '' }
    $scopeValue = if ($null -ne $Package.PSObject.Properties['Scope'] -and $null -ne $Package.Scope) { $Package.Scope } else { '' }
    return [pscustomobject]@{
        Id                  = [string]$Package.Id
        Name                = [string]$Package.Name
        Source              = $sourceValue
        FromVersion         = [string]$Package.Version
        ToVersion           = [string]$Package.Available
        Scope               = Resolve-SUProviderScope -Source $sourceValue -Scope $scopeValue
        InstallerTypes      = @($Package.InstallerTypes)
        Status              = 'pending'
        AttemptsToday       = 0
        AttemptDate         = $null
        TotalAttempts       = 0
        NextEligibleAtUtc   = $NowUtc
        LastAttemptAtUtc    = $null
        LastExitCode        = $null
        LastExitCodeHex     = $null
        LastErrorCode       = $null
        LastErrorText       = $null
        LastDurationSeconds = $null
    }
}

function Get-SUSelectionValue {
    param(
        [object]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [object]$Default = $null
    )
    if ($null -eq $Object) { return $Default }
    $property = $null
    foreach ($candidate in $Object.PSObject.Properties) {
        if ($candidate.Name -ieq $Name) { $property = $candidate; break }
    }
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Get-SUSelectionReasonText {
    param([string]$ReasonCode, [string]$Fallback = $null)
    if (-not [string]::IsNullOrWhiteSpace($ReasonCode)) {
        $key = "reason.$ReasonCode"
        $text = Get-SUText $key
        if (-not [string]::IsNullOrWhiteSpace($text) -and $text -ne $key) { return $text }
    }
    if (-not [string]::IsNullOrWhiteSpace($Fallback)) { return $Fallback }
    if (-not [string]::IsNullOrWhiteSpace($ReasonCode)) { return $ReasonCode }
    return ''
}

function Get-SUPlanSourceFailure {
    param(
        [object]$Plan,
        [object]$Config
    )
    $failed = New-Object 'System.Collections.Generic.List[string]'
    $keys = @{}
    $addName = {
        param($Name)
        $text = ([string]$Name).Trim()
        if ([string]::IsNullOrWhiteSpace($text)) { return }
        $key = $text.ToLowerInvariant()
        if (-not $keys.ContainsKey($key)) {
            $keys[$key] = $true
            $failed.Add($text)
        }
    }.GetNewClosure()

    if ($null -ne $Plan) {
        foreach ($propName in @('FailedSources', 'FailedSourceErrors', 'SourceErrors', 'DiscoverySourceErrors')) {
            $prop = $Plan.PSObject.Properties[$propName]
            if ($null -eq $prop -or $null -eq $prop.Value) { continue }
            $value = $prop.Value
            if ($value -is [System.Collections.IDictionary]) {
                foreach ($entryKey in @($value.Keys)) { & $addName ([string]$entryKey) }
            }
            elseif ($value -is [string]) {
                & $addName $value
            }
            else {
                foreach ($entry in @($value)) {
                    if ($null -eq $entry) { continue }
                    if ($entry -is [string]) { & $addName $entry; continue }
                    $entrySource = [string](Get-SUSelectionValue -Object $entry -Name 'Source' -Default '')
                    if ([string]::IsNullOrWhiteSpace($entrySource)) {
                        $entrySource = [string](Get-SUSelectionValue -Object $entry -Name 'Name' -Default '')
                    }
                    if (-not [string]::IsNullOrWhiteSpace($entrySource)) { & $addName $entrySource }
                }
            }
        }
    }

    $errorText = [string](Get-SUSelectionValue -Object $Plan -Name 'DiscoveryErrorText' -Default '')
    if (-not [string]::IsNullOrWhiteSpace($errorText)) {
        $winget = Get-SUSelectionValue -Object $Config -Name 'winget' -Default $null
        $configured = @((Get-SUSelectionValue -Object $winget -Name 'sources' -Default @('winget')) | Where-Object {
            $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_)
        } | ForEach-Object { ([string]$_).Trim() })
        if ($configured.Count -eq 0) { $configured = @('winget') }
        foreach ($segment in @($errorText -split ';')) {
            $text = ([string]$segment).Trim()
            if ([string]::IsNullOrWhiteSpace($text)) { continue }
            $colon = $text.IndexOf(':')
            if ($colon -le 0) { continue }
            $candidate = $text.Substring(0, $colon).Trim()
            if ($candidate.Length -gt 64) { continue }
            $matched = $false
            foreach ($name in $configured) {
                if ($name.Equals($candidate, [StringComparison]::OrdinalIgnoreCase)) { $matched = $true; break }
            }
            if ($matched -or $candidate -match '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
                & $addName $candidate
            }
        }
        if ($failed.Count -eq 0) {
            foreach ($name in $configured) {
                $escaped = [regex]::Escape($name)
                if ($errorText -match ('(?i)(^|[^A-Za-z0-9._-])' + $escaped + '([^A-Za-z0-9._-]|$)')) {
                    & $addName $name
                }
            }
        }
        if ($failed.Count -eq 0) { & $addName '*' }
    }

    return [pscustomobject]@{
        HasPartialFailure = ($failed.Count -gt 0)
        FailedSources     = @($failed.ToArray())
        FailedSourceKeys  = $keys
        ErrorText         = $errorText
    }
}

function Test-SUSourceFailed {
    param(
        [object]$SourceFailure,
        [string]$Source
    )
    if ($null -eq $SourceFailure) { return $false }
    $keys = $SourceFailure.FailedSourceKeys
    if ($null -eq $keys) { return $false }
    $count = 0
    foreach ($entryKey in @($keys.Keys)) { $count++ }
    if ($count -eq 0) { return $false }
    if ($keys.ContainsKey('*')) { return $true }
    $text = ([string]$Source).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }
    return [bool]$keys.ContainsKey($text)
}

function Get-SUSelectionFailedSourceKeys {
    param(
        [object]$SourceFailure,
        [string[]]$FailedSources = @()
    )
    $keys = @{}
    if ($null -ne $SourceFailure) {
        $prop = $SourceFailure.PSObject.Properties['FailedSourceKeys']
        if ($null -ne $prop -and $null -ne $prop.Value) {
            foreach ($entryKey in @($prop.Value.Keys)) {
                $keys[([string]$entryKey).Trim().ToLowerInvariant()] = $true
            }
        }
    }
    foreach ($name in @($FailedSources)) {
        if ($null -eq $name) { continue }
        $text = ([string]$name).Trim().ToLowerInvariant()
        if (-not [string]::IsNullOrWhiteSpace($text)) { $keys[$text] = $true }
    }
    return $keys
}

function Get-SUActiveConfiguredSources {
    param([object]$Config)
    $winget = Get-SUSelectionValue -Object $Config -Name 'winget' -Default $null
    $rawSources = Get-SUSelectionValue -Object $winget -Name 'sources' -Default $null
    if ($null -eq $rawSources) { $rawSources = @('winget') }
    $excluded = @{}
    foreach ($rawExcluded in @(Get-SUSelectionValue -Object $winget -Name 'excludedSources' -Default @())) {
        if ($null -eq $rawExcluded) { continue }
        $excludedText = ([string]$rawExcluded).Trim().ToLowerInvariant()
        if (-not [string]::IsNullOrWhiteSpace($excludedText)) { $excluded[$excludedText] = $true }
    }
    $active = New-Object 'System.Collections.Generic.List[string]'
    $seen = @{}
    foreach ($rawSource in @($rawSources)) {
        if ($null -eq $rawSource) { continue }
        $sourceText = ([string]$rawSource).Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($sourceText)) { continue }
        if ($excluded.ContainsKey($sourceText) -or $seen.ContainsKey($sourceText)) { continue }
        $seen[$sourceText] = $true
        $active.Add($sourceText)
    }
    return @($active.ToArray())
}

function Test-SUSelectionUniquePartialSourceBasis {
    param(
        [string]$Id,
        [string]$Source,
        [object]$Config,
        [object]$SourceFailure,
        [string[]]$FailedSources = @()
    )
    $failedKeys = Get-SUSelectionFailedSourceKeys -SourceFailure $SourceFailure -FailedSources $FailedSources
    if ($failedKeys.Count -eq 0 -or $failedKeys.ContainsKey('*')) { return $false }
    $candidateSource = ([string]$Source).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($candidateSource)) { return $false }
    if ($failedKeys.ContainsKey($candidateSource)) { return $false }

    $official = @('winget', 'msstore')
    foreach ($failedKey in @($failedKeys.Keys)) {
        if ($official -notcontains ([string]$failedKey)) { return $false }
    }
    $activeSources = @(Get-SUActiveConfiguredSources -Config $Config)
    if ($activeSources.Count -eq 0) { return $false }
    foreach ($activeSource in $activeSources) {
        if ($official -notcontains ([string]$activeSource)) { return $false }
    }

    $idText = ([string]$Id).Trim()
    if ([string]::IsNullOrWhiteSpace($idText)) { return $false }
    if ($candidateSource -eq 'winget') {
        if ($idText -match '\.') { return $true }
        return $false
    }
    if ($candidateSource -eq 'msstore') {
        if ($idText -match '\.') { return $false }
        if ($idText -match '^[A-Za-z0-9]{12}$') { return $true }
        return $false
    }
    return $false
}

function Set-SUQueueItemSourceUnverified {
    param(
        [object]$Item,
        [bool]$Unverified = $true
    )
    if ($null -eq $Item) { return }
    $Item | Add-Member -NotePropertyName 'SourceUnverified' -NotePropertyValue ([bool]$Unverified) -Force
}

function Test-SUQueueItemSourceUnverified {
    param([object]$Item)
    if ($null -eq $Item) { return $false }
    $property = $Item.PSObject.Properties['SourceUnverified']
    if ($null -eq $property -or $null -eq $property.Value) { return $false }
    return [bool]$property.Value
}

function New-SUSkippedSelectionEntry {
    param(
        [object]$Package,
        [string]$Id = '',
        [Parameter(Mandatory = $true)][string]$ReasonCode,
        [string]$Reason = ''
    )
    $resolvedId = $Id
    if ([string]::IsNullOrWhiteSpace($resolvedId)) {
        $resolvedId = [string](Get-SUSelectionValue -Object $Package -Name 'Id' -Default '')
    }
    $version = [string](Get-SUSelectionValue -Object $Package -Name 'Version' -Default '')
    if ([string]::IsNullOrWhiteSpace($version)) {
        $version = [string](Get-SUSelectionValue -Object $Package -Name 'FromVersion' -Default '')
    }
    $available = [string](Get-SUSelectionValue -Object $Package -Name 'Available' -Default '')
    if ([string]::IsNullOrWhiteSpace($available)) {
        $available = [string](Get-SUSelectionValue -Object $Package -Name 'ToVersion' -Default '')
    }
    $reasonText = Get-SUSelectionReasonText -ReasonCode $ReasonCode -Fallback $Reason
    return [pscustomobject]@{
        Id             = $resolvedId
        PackageId      = $resolvedId
        Name           = [string](Get-SUSelectionValue -Object $Package -Name 'Name' -Default '')
        Source         = [string](Get-SUSelectionValue -Object $Package -Name 'Source' -Default '')
        Scope          = [string](Get-SUSelectionValue -Object $Package -Name 'Scope' -Default '')
        FromVersion    = $version
        ToVersion      = $available
        Version        = $version
        Available      = $available
        InstallerTypes = @(Get-SUSelectionValue -Object $Package -Name 'InstallerTypes' -Default @())
        Status         = 'skipped'
        ReasonCode     = $ReasonCode
        Reason         = $reasonText
        Eligible       = $false
    }
}

function Get-SUAmbiguousIdReport {
    param([object[]]$Items = @())

    $groups = @{}
    $order = New-Object 'System.Collections.Generic.List[string]'
    $cleanItems = @($Items | Where-Object { $null -ne $_ })
    foreach ($item in $cleanItems) {
        $id = ([string](Get-SUSelectionValue -Object $item -Name 'Id' -Default '')).Trim()
        if ([string]::IsNullOrWhiteSpace($id)) { continue }
        $key = $id.ToLowerInvariant()
        if (-not $groups.ContainsKey($key)) {
            $groups[$key] = New-Object 'System.Collections.Generic.List[object]'
            $order.Add($key)
        }
        $groups[$key].Add($item)
    }

    $keys = @{}
    $notes = New-Object 'System.Collections.Generic.List[object]'
    foreach ($key in $order) {
        $group = $groups[$key]
        if ($group.Count -le 1) { continue }
        $keys[$key] = $true
        $sources = @($group | ForEach-Object {
            ([string](Get-SUSelectionValue -Object $_ -Name 'Source' -Default '')).Trim().ToLowerInvariant()
        } | Sort-Object -Unique)
        $reasonCode = if ($sources.Count -gt 1) { 'ambiguous_source' } else { 'ambiguous_candidate' }
        $first = $group[0]
        $reasonText = if ($sources.Count -gt 1) {
            'ambiguous_source: ' + ($sources -join ', ')
        }
        else {
            'ambiguous_candidate: ' + [string](Get-SUSelectionValue -Object $first -Name 'Id' -Default '')
        }
        $notes.Add((New-SUSkippedSelectionEntry -Package $first -ReasonCode $reasonCode -Reason $reasonText))
    }
    return [pscustomobject]@{
        Keys  = $keys
        Notes = @($notes.ToArray())
    }
}

function New-SUSelectionQueueItem {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][string]$NowUtc
    )
    $installerTypes = @(Get-SUSelectionValue -Object $Package -Name 'InstallerTypes' -Default @())
    $fromVersion = [string](Get-SUSelectionValue -Object $Package -Name 'Version' -Default '')
    if ([string]::IsNullOrWhiteSpace($fromVersion)) {
        $fromVersion = [string](Get-SUSelectionValue -Object $Package -Name 'FromVersion' -Default '')
    }
    $toVersion = [string](Get-SUSelectionValue -Object $Package -Name 'Available' -Default '')
    if ([string]::IsNullOrWhiteSpace($toVersion)) {
        $toVersion = [string](Get-SUSelectionValue -Object $Package -Name 'ToVersion' -Default '')
    }
    $sourceValue = [string](Get-SUSelectionValue -Object $Package -Name 'Source' -Default '')
    $scopeValue = Get-SUSelectionValue -Object $Package -Name 'Scope' -Default ''
    return [pscustomobject]@{
        Id                  = [string](Get-SUSelectionValue -Object $Package -Name 'Id' -Default '')
        Name                = [string](Get-SUSelectionValue -Object $Package -Name 'Name' -Default '')
        Source              = $sourceValue
        FromVersion         = $fromVersion
        ToVersion           = $toVersion
        Scope               = Resolve-SUProviderScope -Source $sourceValue -Scope $scopeValue
        InstallerTypes      = @($installerTypes)
        Status              = 'pending'
        AttemptsToday       = 0
        AttemptDate         = $null
        TotalAttempts       = 0
        NextEligibleAtUtc   = $NowUtc
        LastAttemptAtUtc    = $null
        LastExitCode        = $null
        LastExitCodeHex     = $null
        LastErrorCode       = $null
        LastErrorText       = $null
        LastDurationSeconds = $null
    }
}

function Get-SUSelectionCandidateRejection {
    param(
        [Parameter(Mandatory = $true)][object]$Candidate,
        [Parameter(Mandatory = $true)][object]$Config
    )

    $id = ([string](Get-SUSelectionValue -Object $Candidate -Name 'Id' -Default '')).Trim()
    $name = [string](Get-SUSelectionValue -Object $Candidate -Name 'Name' -Default '')
    $source = ([string](Get-SUSelectionValue -Object $Candidate -Name 'Source' -Default '')).Trim()
    if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($source)) {
        return 'invalid_candidate'
    }
    $filterReason = Test-SUPackageFilter -Config $Config -Id $id -Name $name -Source $source
    if ($null -ne $filterReason -and -not [string]::IsNullOrWhiteSpace([string]$filterReason)) {
        return [string]$filterReason
    }

    $fromVersion = [string](Get-SUSelectionValue -Object $Candidate -Name 'FromVersion' -Default '')
    if ([string]::IsNullOrWhiteSpace($fromVersion)) {
        $fromVersion = [string](Get-SUSelectionValue -Object $Candidate -Name 'Version' -Default '')
    }
    $toVersion = [string](Get-SUSelectionValue -Object $Candidate -Name 'ToVersion' -Default '')
    if ([string]::IsNullOrWhiteSpace($toVersion)) {
        $toVersion = [string](Get-SUSelectionValue -Object $Candidate -Name 'Available' -Default '')
    }
    if (Test-SUVersionDowngradeBlocked -FromVersion $fromVersion -ToVersion $toVersion) {
        return 'downgrade_blocked'
    }

    $winget = Get-SUSelectionValue -Object $Config -Name 'winget' -Default $null
    $skipUnsafeInstaller = [bool](Get-SUSelectionValue -Object $winget -Name 'skipUnsafeInstaller' -Default $true)
    $scopeValue = Get-SUSelectionValue -Object $Candidate -Name 'Scope' -Default $null
    $scopeRejection = Get-SUScopePolicyRejection -Source $source -Scope $scopeValue -Config $Config
    if ($null -ne $scopeRejection) {
        return $scopeRejection
    }

    if ($skipUnsafeInstaller) {
        $silentProperty = $Candidate.PSObject.Properties['SilentSafe']
        if ($null -ne $silentProperty -and $null -ne $silentProperty.Value -and -not [bool]$silentProperty.Value) {
            return 'unsafe_interactive_installer'
        }
    }
    return $null
}

function Resolve-SUSelectionCandidates {
    param(
        [Parameter(Mandatory = $true)][object]$Plan,
        [string[]]$RequestedIds = @(),
        [object[]]$ExistingQueue = @(),
        [Parameter(Mandatory = $true)][object]$Config,
        [Parameter(Mandatory = $true)][string]$NowUtc,
        [bool]$PartialDiscoveryFailure = $false,
        [string[]]$FailedSources = @(),
        [object]$SourceFailure = $null
    )

    $byId = @{}
    $planEntries = @()
    $allValue = Get-SUSelectionValue -Object $Plan -Name 'All' -Default $null
    if ($null -ne $allValue -and @($allValue).Count -gt 0) { $planEntries = @($allValue) }
    foreach ($entry in $planEntries) {
        if ($null -eq $entry) { continue }
        $entryId = ([string](Get-SUSelectionValue -Object $entry -Name 'Id' -Default '')).Trim()
        if ([string]::IsNullOrWhiteSpace($entryId)) { continue }
        $key = $entryId.ToLowerInvariant()
        if (-not $byId.ContainsKey($key)) { $byId[$key] = New-Object 'System.Collections.Generic.List[object]' }
        $byId[$key].Add($entry)
    }
    $eligibleValue = Get-SUSelectionValue -Object $Plan -Name 'Eligible' -Default $null
    if ($null -ne $eligibleValue) {
        foreach ($entry in @($eligibleValue)) {
            if ($null -eq $entry) { continue }
            $entryId = ([string](Get-SUSelectionValue -Object $entry -Name 'Id' -Default '')).Trim()
            if ([string]::IsNullOrWhiteSpace($entryId)) { continue }
            $key = $entryId.ToLowerInvariant()
            if (-not $byId.ContainsKey($key)) {
                $byId[$key] = New-Object 'System.Collections.Generic.List[object]'
                $byId[$key].Add($entry)
            }
        }
    }
    $skippedValue = Get-SUSelectionValue -Object $Plan -Name 'Skipped' -Default $null
    if ($null -ne $skippedValue) {
        foreach ($entry in @($skippedValue)) {
            if ($null -eq $entry) { continue }
            $entryId = ([string](Get-SUSelectionValue -Object $entry -Name 'Id' -Default '')).Trim()
            if ([string]::IsNullOrWhiteSpace($entryId)) { continue }
            $key = $entryId.ToLowerInvariant()
            if (-not $byId.ContainsKey($key)) {
                $byId[$key] = New-Object 'System.Collections.Generic.List[object]'
                $byId[$key].Add($entry)
            }
        }
    }

    $existingById = @{}
    foreach ($item in @($ExistingQueue)) {
        if ($null -eq $item) { continue }
        $itemId = ([string](Get-SUSelectionValue -Object $item -Name 'Id' -Default '')).Trim()
        if ([string]::IsNullOrWhiteSpace($itemId)) { continue }
        $key = $itemId.ToLowerInvariant()
        if (-not $existingById.ContainsKey($key)) { $existingById[$key] = New-Object 'System.Collections.Generic.List[object]' }
        $existingById[$key].Add($item)
    }

    $maxAttemptsPerDay = 0
    $retry = Get-SUSelectionValue -Object (Get-SUSelectionValue -Object $Config -Name 'schedule' -Default $null) -Name 'retry' -Default $null
    if ($null -ne $retry) {
        try { $maxAttemptsPerDay = [int](Get-SUSelectionValue -Object $retry -Name 'maxAttemptsPerDay' -Default 0) } catch { $maxAttemptsPerDay = 0 }
    }
    $today = Get-SULocalDateText

    $queueItems = New-Object 'System.Collections.Generic.List[object]'
    $skipped = New-Object 'System.Collections.Generic.List[object]'
    $selectedIds = New-Object 'System.Collections.Generic.List[string]'
    $seenRequested = @{}
    $failedSourceKeys = Get-SUSelectionFailedSourceKeys -SourceFailure $SourceFailure -FailedSources $FailedSources
    $failedSourceList = @($FailedSources | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($failedSourceList.Count -eq 0 -and $null -ne $SourceFailure) {
        $failedSourceList = @(Get-SUSelectionValue -Object $SourceFailure -Name 'FailedSources' -Default @() | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    }
    $partialFailureReason = 'ambiguous_source: discovery incomplete'
    if ($failedSourceList.Count -gt 0) { $partialFailureReason += ' (failed: ' + ($failedSourceList -join ', ') + ')' }

    foreach ($requested in @($RequestedIds)) {
        $requestedId = ([string]$requested).Trim()
        if ([string]::IsNullOrWhiteSpace($requestedId)) { continue }
        $key = $requestedId.ToLowerInvariant()
        if ($seenRequested.ContainsKey($key)) { continue }
        $seenRequested[$key] = $true

        if (-not $byId.ContainsKey($key)) {
            $skipped.Add((New-SUSkippedSelectionEntry -Package $null -Id $requestedId -ReasonCode 'unknown_id'))
            continue
        }
        $entries = $byId[$key]
        $eligibleEntries = @($entries | Where-Object {
            $isEligible = [bool](Get-SUSelectionValue -Object $_ -Name 'Eligible' -Default $false)
            $entryStatus = [string](Get-SUSelectionValue -Object $_ -Name 'Status' -Default '')
            return ($isEligible -or $entryStatus.Equals('eligible', [StringComparison]::OrdinalIgnoreCase))
        })
        if ($eligibleEntries.Count -eq 0) {
            $primary = $entries[0]
            $reasonCode = [string](Get-SUSelectionValue -Object $primary -Name 'ReasonCode' -Default '')
            if ([string]::IsNullOrWhiteSpace($reasonCode)) { $reasonCode = 'not_eligible' }
            $reason = [string](Get-SUSelectionValue -Object $primary -Name 'Reason' -Default '')
            $skipped.Add((New-SUSkippedSelectionEntry -Package $primary -Id ([string](Get-SUSelectionValue -Object $primary -Name 'Id' -Default $requestedId)) -ReasonCode $reasonCode -Reason $reason))
            continue
        }
        if ($eligibleEntries.Count -gt 1) {
            $ambiguity = Get-SUAmbiguousIdReport -Items $eligibleEntries
            if (@($ambiguity.Notes).Count -gt 0) { $skipped.Add($ambiguity.Notes[0]) }
            else { $skipped.Add((New-SUSkippedSelectionEntry -Package $eligibleEntries[0] -ReasonCode 'ambiguous_candidate')) }
            continue
        }

        $candidate = $eligibleEntries[0]
        $candidateSource = ([string](Get-SUSelectionValue -Object $candidate -Name 'Source' -Default '')).Trim()
        $rejection = Get-SUSelectionCandidateRejection -Candidate $candidate -Config $Config
        if ($null -ne $rejection -and -not [string]::IsNullOrWhiteSpace([string]$rejection)) {
            $rejectionText = [string](Get-SUSelectionValue -Object $candidate -Name 'Reason' -Default '')
            $skipped.Add((New-SUSkippedSelectionEntry -Package $candidate -ReasonCode ([string]$rejection) -Reason $rejectionText))
            continue
        }
        if ($PartialDiscoveryFailure -and $failedSourceKeys.ContainsKey($candidateSource.ToLowerInvariant())) {
            $skipped.Add((New-SUSkippedSelectionEntry -Package $candidate -ReasonCode 'ambiguous_source' -Reason $partialFailureReason))
            continue
        }

        $runItem = $null
        if ($existingById.ContainsKey($key)) {
            $existingMatches = $existingById[$key]
            if ($existingMatches.Count -gt 1) {
                $ambiguity = Get-SUAmbiguousIdReport -Items $existingMatches
                if (@($ambiguity.Notes).Count -gt 0) { $skipped.Add($ambiguity.Notes[0]) }
                else { $skipped.Add((New-SUSkippedSelectionEntry -Package $candidate -ReasonCode 'ambiguous_candidate')) }
                continue
            }
            $existing = $existingMatches[0]
            $existingSource = ([string](Get-SUSelectionValue -Object $existing -Name 'Source' -Default '')).Trim()
            if (-not $existingSource.Equals($candidateSource, [StringComparison]::OrdinalIgnoreCase)) {
                $skipped.Add((New-SUSkippedSelectionEntry -Package $candidate -ReasonCode 'source_mismatch' -Reason ('source_mismatch: queue=' + $existingSource + ', plan=' + $candidateSource)))
                continue
            }
            $attemptsToday = 0
            try { $attemptsToday = [int](Get-SUSelectionValue -Object $existing -Name 'AttemptsToday' -Default 0) } catch { $attemptsToday = 0 }
            $attemptDate = [string](Get-SUSelectionValue -Object $existing -Name 'AttemptDate' -Default '')
            if ($maxAttemptsPerDay -gt 0 -and $attemptDate -eq $today -and $attemptsToday -ge $maxAttemptsPerDay) {
                $skipped.Add((New-SUSkippedSelectionEntry -Package $candidate -ReasonCode 'daily_limit'))
                continue
            }
            $runItem = Copy-SUQueueItem -Item $existing
            $runItem.Id = [string](Get-SUSelectionValue -Object $candidate -Name 'Id' -Default $runItem.Id)
            $runItem.Name = [string](Get-SUSelectionValue -Object $candidate -Name 'Name' -Default $runItem.Name)
            $runItem.Source = $candidateSource
            $runItem.FromVersion = [string](Get-SUSelectionValue -Object $candidate -Name 'Version' -Default $runItem.FromVersion)
            $runItem.ToVersion = [string](Get-SUSelectionValue -Object $candidate -Name 'Available' -Default $runItem.ToVersion)
            $existingScopeText = ([string](Get-SUSelectionValue -Object $existing -Name 'Scope' -Default '')).Trim()
            if ([string]::IsNullOrWhiteSpace($existingScopeText) -or $existingScopeText.Equals('Unknown', [StringComparison]::OrdinalIgnoreCase)) {
                $candidateScopeValue = Get-SUSelectionValue -Object $candidate -Name 'Scope' -Default $null
                $runItem.Scope = Resolve-SUProviderScope -Source $candidateSource -Scope $candidateScopeValue
            }
            $runItem.InstallerTypes = @(Get-SUSelectionValue -Object $candidate -Name 'InstallerTypes' -Default @())
            Set-SUQueueItemSourceUnverified -Item $runItem -Unverified $false
        }
        else {
            if ($PartialDiscoveryFailure) {
                $candidateId = [string](Get-SUSelectionValue -Object $candidate -Name 'Id' -Default $requestedId)
                $uniqueBasis = Test-SUSelectionUniquePartialSourceBasis -Id $candidateId -Source $candidateSource -Config $Config -SourceFailure $SourceFailure -FailedSources $FailedSources
                if (-not $uniqueBasis) {
                    $skipped.Add((New-SUSkippedSelectionEntry -Package $candidate -ReasonCode 'ambiguous_source' -Reason $partialFailureReason))
                    continue
                }
            }
            $runItem = New-SUSelectionQueueItem -Package $candidate -NowUtc $NowUtc
        }

        $queueItems.Add($runItem)
        $selectedIds.Add([string](Get-SUSelectionValue -Object $candidate -Name 'Id' -Default $requestedId))
    }

    return [pscustomobject]@{
        Items       = @($queueItems.ToArray())
        Skipped     = @($skipped.ToArray())
        SelectedIds = @($selectedIds.ToArray())
    }
}

function New-SUMaintenanceHooks {
    param([Parameter(Mandatory = $true)][object]$Config)
    return @{
        OnPackageStart = {
            param($queueItem, $activeRunId)
            Set-SUMaintenanceActivePackageState -Item $queueItem -RunId $activeRunId
        }.GetNewClosure()
        OnPackageEnd = {
            param($queueItem, $packageResult)
            $remainingItem = $null
            if ($null -ne $packageResult -and [string]$packageResult.Status -ne 'success') {
                $remainingItem = Update-SUQueueItemAfterFailure -Item (Copy-SUQueueItem -Item $queueItem) -Result $packageResult -Config $Config
            }
            Set-SUMaintenancePackageEndedState -ItemId ([string]$queueItem.Id) -RemainingItem $remainingItem -ItemSource ([string]$queueItem.Source)
        }.GetNewClosure()
    }
}

function Update-SUQueueItemAfterFailure {
    param(
        [Parameter(Mandatory = $true)][object]$Item,
        [Parameter(Mandatory = $true)][object]$Result,
        [Parameter(Mandatory = $true)][object]$Config,
        [DateTime]$NowUtc = [DateTime]::UtcNow
    )
    $retry = $Config.schedule.retry
    $maxAttempts = [int]$retry.maxAttemptsPerDay
    $attemptsToday = [int]$Item.AttemptsToday

    $resultCode = ''
    if ($null -ne $Result -and $null -ne $Result.PSObject.Properties['ErrorCode'] -and $null -ne $Result.ErrorCode) {
        $resultCode = [string]$Result.ErrorCode
    }
    $unchangedCodes = @('version_not_changed', 'version_unverified_stale_arp')
    $consecutive = 0
    $consecutiveProp = $Item.PSObject.Properties['ConsecutiveUnchangedCount']
    if ($null -ne $consecutiveProp -and $null -ne $consecutiveProp.Value) {
        try { $consecutive = [int]$consecutiveProp.Value } catch { $consecutive = 0 }
    }
    if ($unchangedCodes -contains $resultCode) { $consecutive++ } else { $consecutive = 0 }
    $Item | Add-Member -NotePropertyName ConsecutiveUnchangedCount -NotePropertyValue $consecutive -Force
    $reviewThreshold = 2
    try {
        $thresholdValue = Get-SUConfigPropertyValue -Object (Get-SUConfigPropertyValue -Object $Config -Name 'winget' -Default $null) -Name 'staleArpReviewThreshold' -Default 2
        if ($null -ne $thresholdValue) {
            $reviewThreshold = [int]$thresholdValue
            if ($reviewThreshold -lt 1) { $reviewThreshold = 2 }
        }
    }
    catch { $reviewThreshold = 2 }
    $needsManualReview = (($unchangedCodes -contains $resultCode) -and $consecutive -ge $reviewThreshold)

    $nextEligible = $null
    $exhausted = $false
    if ($attemptsToday -ge $maxAttempts) {
        $tomorrow = $NowUtc.ToLocalTime().Date.AddDays(1).AddMinutes(5)
        $nextEligible = $tomorrow.ToUniversalTime().ToString('o')
        $exhausted = $true
    }
    else {
        $base = [double]$retry.baseDelayMinutes
        $max = [double]$retry.maxDelayMinutes
        $exponent = [math]::Max(0, [int]$Item.TotalAttempts - 1)
        $minutes = [math]::Min($max, $base * [math]::Pow(2, $exponent))
        $nextEligible = $NowUtc.AddMinutes($minutes).ToString('o')
    }

    $lastErrorText = ''
    if ($null -ne $Result -and $null -ne $Result.PSObject.Properties['ErrorText']) { $lastErrorText = [string]$Result.ErrorText }
    if ([string]::IsNullOrWhiteSpace($lastErrorText) -and $null -ne $Result -and $null -ne $Result.PSObject.Properties['ReasonText']) {
        $lastErrorText = [string]$Result.ReasonText
    }
    if ([string]::IsNullOrWhiteSpace($lastErrorText) -and -not [string]::IsNullOrWhiteSpace($resultCode)) {
        $lastErrorText = Get-SUReasonTextSafe -Code $resultCode
    }

    $Item.Status = 'failed'
    $Item.NextEligibleAtUtc = $nextEligible
    $Item.LastExitCode = $Result.ExitCode
    $Item.LastExitCodeHex = $Result.ExitCodeHex
    $Item.LastErrorCode = $Result.ErrorCode
    $Item.LastErrorText = $lastErrorText
    $Item.LastDurationSeconds = $Result.DurationSeconds
    $Item | Add-Member -NotePropertyName NeedsManualReview -NotePropertyValue ([bool]$needsManualReview) -Force
    if ($needsManualReview) {
        $Item.Status = 'needs_manual_review'
        $Item.NextEligibleAtUtc = $null
        $Item.AttemptsToday = 0
        $Item.AttemptDate = $null
        $exhausted = $false
        $Item | Add-Member -NotePropertyName ManualReviewReason -NotePropertyValue $resultCode -Force
    }
    $Item | Add-Member -NotePropertyName ExhaustedToday -NotePropertyValue $exhausted -Force
    return $Item
}

function Get-SUQueueDecision {
    param(
        [Parameter(Mandatory = $true)][object]$State,
        [Parameter(Mandatory = $true)][object]$Config,
        [switch]$Manual
    )

    $now = [DateTime]::UtcNow
    $today = Get-SULocalDateText
    $nextDiscovery = ConvertTo-SUUtcDate -Value $State.nextDiscoveryAtUtc
    $fullRunDue = ([string]$State.lastFullRunDate -ne $today -and ($null -eq $nextDiscovery -or $nextDiscovery -le $now))
    if ($fullRunDue) {
        return [pscustomobject]@{ Type = 'full'; Queue = @(); NotDue = @($State.queue | Where-Object { $null -ne $_ }); Reason = 'daily_discovery_due' }
    }

    $queue = @($State.queue | Where-Object { $null -ne $_ })
    $due = New-Object 'System.Collections.Generic.List[object]'
    $notDue = New-Object 'System.Collections.Generic.List[object]'
    $maxAttemptsPerDay = [int]$Config.schedule.retry.maxAttemptsPerDay
    $dailyCapCount = 0
    foreach ($item in $queue) {
        if ([string]$item.Status -eq 'needs_manual_review') {
            $notDue.Add($item)
            continue
        }
        $attemptDateProp = $item.PSObject.Properties['AttemptDate']
        $attemptsTodayProp = $item.PSObject.Properties['AttemptsToday']
        $attemptDate = if ($null -ne $attemptDateProp) { [string]$attemptDateProp.Value } else { '' }
        $attemptsToday = if ($null -ne $attemptsTodayProp -and $null -ne $attemptsTodayProp.Value) { [int]$attemptsTodayProp.Value } else { 0 }
        $dailyCapReached = ($maxAttemptsPerDay -gt 0 -and $attemptDate -eq $today -and $attemptsToday -ge $maxAttemptsPerDay)
        $eligibleAt = ConvertTo-SUUtcDate -Value $item.NextEligibleAtUtc
        $isPending = ([string]$item.Status -eq 'pending')
        if ($dailyCapReached) {
            $dailyCapCount++
            $notDue.Add($item)
            continue
        }
        if ($Manual -or $isPending -or $null -eq $eligibleAt -or $eligibleAt -le $now) {
            $due.Add($item)
        }
        else {
            $notDue.Add($item)
        }
    }
    if ($due.Count -gt 0) {
        return [pscustomobject]@{ Type = 'queue'; Queue = @($due.ToArray()); NotDue = @($notDue.ToArray()); Reason = 'queue_due' }
    }

    $allDailyCapped = ($queue.Count -gt 0 -and $dailyCapCount -eq $queue.Count)
    $reason = if ($allDailyCapped) { 'daily_limit' } elseif ($queue.Count -gt 0) { 'retry_cooldown' } elseif ($null -ne $nextDiscovery -and $nextDiscovery -gt $now) { 'discovery_cooldown' } else { 'daily_limit' }
    return [pscustomobject]@{ Type = 'none'; Queue = @(); NotDue = @($queue); Reason = $reason }
}

function Set-SUMaintenanceActivePackageState {
    param(
        [Parameter(Mandatory = $true)][object]$Item,
        [string]$RunId
    )
    [void](Update-SUState -Mutate {
        param($s)
        $s.phase = 'maintaining'
        $s.activePackage = [pscustomobject]@{
            Id = $Item.Id; Name = $Item.Name; FromVersion = $Item.FromVersion
            ToVersion = $Item.ToVersion; RunId = $RunId; StartedAtUtc = Get-SUNowUtcString
        }
    })
}

function Set-SUMaintenancePackageEndedState {
    param(
        [string]$ItemId,
        [object]$RemainingItem,
        [string]$ItemSource = $null
    )
    $sourceFilter = ([string]$ItemSource).Trim()
    [void](Update-SUState -Mutate {
        param($s)
        $s.activePackage = $null
        $preserved = @($s.queue | Where-Object {
            if ($null -eq $_) { return $false }
            if ([string]$_.Id -ne $ItemId) { return $true }
            if ([string]::IsNullOrWhiteSpace($sourceFilter)) { return $false }
            $existingSource = [string](Get-SUSelectionValue -Object $_ -Name 'Source' -Default '')
            return (-not $existingSource.Trim().Equals($sourceFilter, [StringComparison]::OrdinalIgnoreCase))
        })
        if ($null -ne $RemainingItem) {
            $s.queue = @($preserved + @($RemainingItem))
        }
        else {
            $s.queue = @($preserved)
        }
    })
}

function New-SUQueueOutcomeResult {
    param(
        [Parameter(Mandatory = $true)][string]$Outcome,
        [AllowNull()][object]$Reason = $null,
        [string[]]$Reasons = @(),
        [object[]]$Queue = @(),
        [object[]]$Results = @(),
        [int]$Processed = 0,
        [int]$Succeeded = 0,
        [int]$Failed = 0,
        [object[]]$Skipped = @(),
        [object]$OrphanProcessId = $null,
        [string]$OrphanPackageId = $null
    )
    $reasonList = New-Object 'System.Collections.Generic.List[string]'
    foreach ($inputReason in @($Reasons)) {
        $reasonText = [string]$inputReason
        if (-not [string]::IsNullOrWhiteSpace($reasonText) -and -not $reasonList.Contains($reasonText)) { $reasonList.Add($reasonText) }
    }
    $failureCodes = New-Object 'System.Collections.Generic.List[string]'
    foreach ($resultItem in @($Results)) {
        if ($null -eq $resultItem) { continue }
        if ([string](Get-SUSelectionValue -Object $resultItem -Name 'Status' -Default '') -ne 'failed') { continue }
        $code = [string](Get-SUSelectionValue -Object $resultItem -Name 'ReasonCode' -Default '')
        if ([string]::IsNullOrWhiteSpace($code)) { $code = [string](Get-SUSelectionValue -Object $resultItem -Name 'ErrorCode' -Default '') }
        if ([string]::IsNullOrWhiteSpace($code)) { continue }
        if (-not $failureCodes.Contains($code)) { $failureCodes.Add($code) }
        if (-not $reasonList.Contains($code)) { $reasonList.Add($code) }
    }
    $finalOutcome = $Outcome
    $terminalOutcome = $Outcome
    $finalReason = if ($null -eq $Reason) { $null } else { [string]$Reason }
    $terminalReason = $finalReason
    if ($Outcome -eq 'blocked' -and $Processed -gt 0 -and $Succeeded -gt 0) {
        if ($Failed -eq 0) { $finalOutcome = 'interrupted' }
    }
    if ($Failed -gt 0) {
        $finalOutcome = 'partial_success'
        if ($failureCodes.Count -gt 0) { $finalReason = [string]$failureCodes[0] }
    }
    if ((($null -eq $finalReason) -or [string]::IsNullOrWhiteSpace($finalReason)) -and $reasonList.Count -gt 0) {
        $finalReason = [string]$reasonList[0]
    }
    $resultObject = [pscustomobject]@{
        Outcome         = $finalOutcome
        TerminalOutcome = $terminalOutcome
        TerminalReason  = $terminalReason
        Reason    = $finalReason
        Reasons   = @($reasonList.ToArray())
        Queue     = @($Queue)
        Results   = @($Results)
        Processed = $Processed
        Succeeded = $Succeeded
        Failed    = $Failed
        Skipped   = @($Skipped)
    }
    if ($null -ne $OrphanProcessId) {
        $resultObject | Add-Member -NotePropertyName OrphanProcessId -NotePropertyValue $OrphanProcessId
        $resultObject | Add-Member -NotePropertyName OrphanPackageId -NotePropertyValue $OrphanPackageId
    }
    return $resultObject
}

function Invoke-SUQueue {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [Parameter(Mandatory = $true)][object[]]$Queue,
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][string]$Trigger,
        [switch]$Manual,
        [hashtable]$Hooks = @{}
    )

    $pending = New-Object 'System.Collections.ArrayList'
    foreach ($item in @($Queue)) {
        if ($null -ne $item) { [void]$pending.Add((Copy-SUQueueItem -Item $item)) }
    }
    $deferred = New-Object 'System.Collections.ArrayList'
    $results = New-Object 'System.Collections.ArrayList'
    $skippedResults = New-Object 'System.Collections.Generic.List[object]'
    $succeeded = 0
    $failed = 0
    $processed = 0
    $root = Get-SURootPath
    $ambiguity = Get-SUAmbiguousIdReport -Items @($pending.ToArray())
    if ($ambiguity.Keys.Count -gt 0) {
        for ($index = $pending.Count - 1; $index -ge 0; $index--) {
            $pendingItem = $pending[$index]
            $pendingId = ([string](Get-SUSelectionValue -Object $pendingItem -Name 'Id' -Default '')).Trim().ToLowerInvariant()
            if ($ambiguity.Keys.ContainsKey($pendingId)) {
                $pending.RemoveAt($index)
                $deferred.Insert(0, $pendingItem)
            }
        }
        if (@($ambiguity.Notes).Count -gt 0) {
            Add-SUSkippedHistoryEntries -Skipped @($ambiguity.Notes) -RunId $RunId -Trigger $Trigger -Config $Config
            foreach ($ambiguityNote in @($ambiguity.Notes)) {
                if ($null -ne $ambiguityNote) { $skippedResults.Add($ambiguityNote) }
                if ($null -eq $ambiguityNote) { continue }
                Write-SULog -Event 'candidate_skipped' -Config $Config -Data @{
                    run_id = $RunId; package_id = $ambiguityNote.Id; reason_code = $ambiguityNote.ReasonCode
                }
            }
        }
    }
    for ($index = $pending.Count - 1; $index -ge 0; $index--) {
        $unverifiedItem = $pending[$index]
        if (Test-SUQueueItemSourceUnverified -Item $unverifiedItem) {
            $pending.RemoveAt($index)
            $deferred.Insert(0, $unverifiedItem)
            Write-SULog -Event 'candidate_skipped' -Config $Config -Data @{
                run_id = $RunId; package_id = [string](Get-SUSelectionValue -Object $unverifiedItem -Name 'Id' -Default ''); reason_code = 'source_unverified'
            }
        }
    }
    $idleThresholdSeconds = [double]$Config.monitor.idleThresholdMinutes * 60.0

    $getControlHook = if ($Hooks.ContainsKey('GetControl')) { $Hooks.GetControl } else {
        { param($hookRoot) Read-SUControl }
    }
    $getIdleHook = if ($Hooks.ContainsKey('GetIdleSeconds')) { $Hooks.GetIdleSeconds } else {
        { Get-SUIdleSeconds }
    }
    $testSafetyHook = if ($Hooks.ContainsKey('TestSafety')) { $Hooks.TestSafety } else {
        { param($hookConfig, $hookRequireIdle) Test-SUSafety -Config $hookConfig -RootPath $root -RequireIdle:$hookRequireIdle }
    }
    $invokePackageHook = if ($Hooks.ContainsKey('InvokePackage')) { $Hooks.InvokePackage } else {
        { param($package, $hookConfig, $hookRoot, $hookManual) Invoke-SUPackageUpdate -Package $package -Config $hookConfig -Manual:$hookManual }
    }
    $onStartHook = if ($Hooks.ContainsKey('OnPackageStart')) { $Hooks.OnPackageStart } else { $null }
    $onEndHook = if ($Hooks.ContainsKey('OnPackageEnd')) { $Hooks.OnPackageEnd } else { $null }
    $getNowHook = if ($Hooks.ContainsKey('GetNow')) { $Hooks.GetNow } else {
        { Get-Date }
    }

    $maxPackagesPerRun = 0
    if ($null -ne $Config -and $null -ne $Config.schedule -and $null -ne $Config.schedule.PSObject.Properties['maxPackagesPerRun'] -and $null -ne $Config.schedule.maxPackagesPerRun) {
        $maxPackagesPerRun = [int]$Config.schedule.maxPackagesPerRun
    }
    $maxAttemptsPerDay = [int]$Config.schedule.retry.maxAttemptsPerDay
    $skippedExhausted = $false

    while ($pending.Count -gt 0) {
        $control = & $getControlHook $root
        if (($null -ne $control -and $control.stopRequested) -or (Test-SUMonitorSuspended)) {
            return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'stop_requested' -Reasons @('stop_requested') -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
        }
        if (-not $Manual -and $null -ne $control -and $control.manualPaused) {
            return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'pause_requested' -Reasons @('pause_requested') -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
        }
        if (-not $Manual) {
            $nowLocal = & $getNowHook
            if (-not (Test-SUScheduleWindow -Config $Config -Time $nowLocal)) {
                return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'outside_window' -Reasons @('outside_window') -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
            }
        }

        $candidate = $pending[0]
        $filterReason = $null
        if ($Hooks.ContainsKey('TestPackageFilter')) {
            $filterReason = & $Hooks.TestPackageFilter $Config ([string]$candidate.Id) ([string]$candidate.Name) ([string]$candidate.Source)
        }
        else {
            $filterReason = Test-SUPackageFilter -Config $Config -Id $candidate.Id -Name $candidate.Name -Source $candidate.Source
        }
        if ($null -ne $filterReason -and -not [string]::IsNullOrWhiteSpace([string]$filterReason)) {
            $pending.RemoveAt(0)
            $filterCode = [string]$filterReason
            $filterText = Get-SUText "reason.$filterCode"
            if ([string]::IsNullOrEmpty($filterText)) { $filterText = $filterCode }
            Write-SULog -Event 'candidate_skipped' -Config $Config -Data @{
                run_id = $RunId; package_id = $candidate.Id; reason_code = $filterCode
            }
            $filterSkipEntry = [pscustomobject]@{
                Id = $candidate.Id; PackageId = $candidate.Id; Name = $candidate.Name; Source = $candidate.Source
                Version = $candidate.FromVersion; Available = $candidate.ToVersion
                InstallerTypes = @($candidate.InstallerTypes); Status = 'skipped'
                ReasonCode = $filterCode; Reason = $filterText
            }
            $skippedResults.Add($filterSkipEntry)
            Add-SUSkippedHistoryEntries -Skipped @([pscustomobject]@{
                Id = $candidate.Id; Name = $candidate.Name; Source = $candidate.Source
                Version = $candidate.FromVersion; Available = $candidate.ToVersion
                ReasonCode = $filterCode; Reason = $filterText
            }) -RunId $RunId -Trigger $Trigger -Config $Config
            continue
        }

        $policyRejection = Get-SUScopePolicyRejection -Source ([string]$candidate.Source) -Scope (Get-SUSelectionValue -Object $candidate -Name 'Scope' -Default $null) -Config $Config
        if ($null -eq $policyRejection -and (Test-SUVersionDowngradeBlocked -FromVersion ([string]$candidate.FromVersion) -ToVersion ([string]$candidate.ToVersion))) {
            $policyRejection = 'downgrade_blocked'
        }
        if ($null -ne $policyRejection -and -not [string]::IsNullOrWhiteSpace([string]$policyRejection)) {
            $pending.RemoveAt(0)
            $policyCode = [string]$policyRejection
            $policyText = Get-SUText "reason.$policyCode"
            if ([string]::IsNullOrEmpty($policyText)) { $policyText = $policyCode }
            Write-SULog -Event 'candidate_skipped' -Config $Config -Data @{
                run_id = $RunId; package_id = $candidate.Id; reason_code = $policyCode
            }
            $policySkipEntry = [pscustomobject]@{
                Id = $candidate.Id; PackageId = $candidate.Id; Name = $candidate.Name; Source = $candidate.Source
                Version = $candidate.FromVersion; Available = $candidate.ToVersion
                InstallerTypes = @($candidate.InstallerTypes); Status = 'skipped'
                ReasonCode = $policyCode; Reason = $policyText
            }
            $skippedResults.Add($policySkipEntry)
            Add-SUSkippedHistoryEntries -Skipped @([pscustomobject]@{
                Id = $candidate.Id; Name = $candidate.Name; Source = $candidate.Source
                Version = $candidate.FromVersion; Available = $candidate.ToVersion
                ReasonCode = $policyCode; Reason = $policyText
            }) -RunId $RunId -Trigger $Trigger -Config $Config
            continue
        }

        $candidateDateProp = $candidate.PSObject.Properties['AttemptDate']
        $candidateAttemptsProp = $candidate.PSObject.Properties['AttemptsToday']
        $candidateDate = if ($null -ne $candidateDateProp) { [string]$candidateDateProp.Value } else { '' }
        $candidateAttempts = if ($null -ne $candidateAttemptsProp -and $null -ne $candidateAttemptsProp.Value) { [int]$candidateAttemptsProp.Value } else { 0 }
        if ($maxAttemptsPerDay -gt 0 -and $candidateDate -eq (Get-SULocalDateText) -and $candidateAttempts -ge $maxAttemptsPerDay) {
            $pending.RemoveAt(0)
            [void]$deferred.Add($candidate)
            $skippedExhausted = $true
            continue
        }

        if ($maxPackagesPerRun -gt 0 -and $processed -ge $maxPackagesPerRun) {
            return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'batch_limit' -Reasons @('batch_limit') -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
        }

        $idleBefore = & $getIdleHook
        if (-not $Manual -and ([bool]$Config.safety.requireIdle) -and ($null -eq $idleBefore -or [double]$idleBefore -lt $idleThresholdSeconds)) {
            return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'user_active' -Reasons @('user_active') -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
        }

        $safety = & $testSafetyHook $Config (-not $Manual)
        if ($null -eq $safety -or -not [bool]$safety.Ok) {
            $reasons = if ($null -ne $safety) { @($safety.Reasons) } else { @('safety_probe_failed') }
            return (New-SUQueueOutcomeResult -Outcome 'blocked' -Reason @($reasons)[0] -Reasons @($reasons) -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
        }

        $controlBeforeStart = & $getControlHook $root
        if (($null -ne $controlBeforeStart -and $controlBeforeStart.stopRequested) -or (Test-SUMonitorSuspended)) {
            return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'stop_requested' -Reasons @('stop_requested') -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
        }
        if (-not $Manual -and $null -ne $controlBeforeStart -and $controlBeforeStart.manualPaused) {
            return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'pause_requested' -Reasons @('pause_requested') -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
        }
        if (-not $Manual) {
            $nowBeforeStart = & $getNowHook
            if (-not (Test-SUScheduleWindow -Config $Config -Time $nowBeforeStart)) {
                return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'outside_window' -Reasons @('outside_window') -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
            }
        }

        $item = $pending[0]
        $pending.RemoveAt(0)
        $nowUtc = [DateTime]::UtcNow
        $today = Get-SULocalDateText -Time $nowUtc.ToLocalTime()
        if ([string]$item.AttemptDate -ne $today) {
            $item.AttemptDate = $today
            $item.AttemptsToday = 0
        }
        $item.AttemptsToday = [int]$item.AttemptsToday + 1
        $item.TotalAttempts = [int]$item.TotalAttempts + 1
        $item.LastAttemptAtUtc = $nowUtc.ToString('o')

        Write-SULog -Event 'package_start' -Config $Config -Data @{
            run_id = $RunId; package_id = $item.Id; from = $item.FromVersion; to = $item.ToVersion; attempt = $item.TotalAttempts
        }
        if ($null -ne $onStartHook) { & $onStartHook $item $RunId }

        $startedAt = Get-SUNowUtcString
        $packageResult = $null
        try {
            $packageResult = & $invokePackageHook $item $Config $root ([bool]$Manual)
            if ($null -eq $packageResult) {
                throw 'Package hook returned no result.'
            }
        }
        catch {
            $endedAt = Get-SUNowUtcString
            $packageResult = [pscustomobject]@{
                Status = 'failed'; ExitCode = -1; ExitCodeHex = Get-SUExitCodeHex -ExitCode -1
                ErrorCode = 'internal_exception'; ErrorText = $_.Exception.Message
                FromVersion = $item.FromVersion; AfterVersion = $null
                StartedAtUtc = $startedAt; EndedAtUtc = $endedAt; DurationSeconds = 0
                TimedOut = $false; LeavingProcess = $false; ProcessId = $null
                UserInterrupted = $false; InterruptReason = $null; SafeCancelRequested = $false
            }
        }
        finally {
            if ($null -ne $onEndHook) { & $onEndHook $item $packageResult }
        }

        $processed++
        $status = [string]$packageResult.Status
        $noApplicableSkip = ($status -eq 'skipped' -and [string]$packageResult.ErrorCode -eq 'no_applicable_update')
        if ($status -eq 'success') {
            $succeeded++
            $reasonText = Get-SUText 'history.success'
            Write-SULog -Event 'package_success' -Config $Config -Data @{
                run_id = $RunId; package_id = $item.Id; from = $item.FromVersion; after = $packageResult.AfterVersion
            }
        }
        elseif ($noApplicableSkip) {
            $reasonText = Get-SUText 'reason.no_applicable_update'
            if ([string]::IsNullOrWhiteSpace($reasonText) -or $reasonText -eq 'reason.no_applicable_update') {
                $reasonText = 'No applicable update'
            }
            Write-SULog -Event 'package_skipped' -Config $Config -Data @{
                run_id = $RunId; package_id = $item.Id; reason_code = 'no_applicable_update'
            }
        }
        else {
            $failed++
            $updatedItem = Update-SUQueueItemAfterFailure -Item $item -Result $packageResult -Config $Config
            [void]$deferred.Add($updatedItem)
            $reasonText = Get-SUText "reason.$($packageResult.ErrorCode)"
            if ($reasonText -eq "reason.$($packageResult.ErrorCode)") {
                $reasonText = Get-SUText 'reason.winget_failed'
            }
            if ($packageResult.TimedOut) {
                Write-SULog -Event 'package_timeout' -Level 'WARN' -Config $Config -Data @{
                    run_id = $RunId; package_id = $item.Id; process_id = $packageResult.ProcessId
                }
            }
            else {
                Write-SULog -Event 'package_failed' -Level 'WARN' -Config $Config -Data @{
                    run_id = $RunId; package_id = $item.Id; exit_code = $packageResult.ExitCode
                    error_code = $packageResult.ErrorCode; error = $packageResult.ErrorText
                }
            }
        }

        $entry = [pscustomobject]@{
            TimestampUtc        = $packageResult.EndedAtUtc
            RunId               = $RunId
            Trigger             = $Trigger
            PackageId           = $item.Id
            Name                = $item.Name
            Source              = $item.Source
            FromVersion         = $item.FromVersion
            ToVersion           = $item.ToVersion
            AfterVersion        = $packageResult.AfterVersion
            Status              = $status
            ExitCode            = $packageResult.ExitCode
            ExitCodeHex         = $packageResult.ExitCodeHex
            ReasonCode          = $packageResult.ErrorCode
            Reason              = $reasonText
            ErrorText           = $packageResult.ErrorText
            StartedAtUtc        = $packageResult.StartedAtUtc
            EndedAtUtc          = $packageResult.EndedAtUtc
            DurationSeconds     = $packageResult.DurationSeconds
            Attempt             = $item.TotalAttempts
            AttemptsToday       = $item.AttemptsToday
            UserInterrupted     = [bool]$packageResult.UserInterrupted
            SafeCancelRequested = [bool]$packageResult.SafeCancelRequested
        }
        Add-SUHistoryEntry -Entry $entry -Config $Config
        [void]$results.Add($entry)

        if ([bool]$packageResult.TimedOut -or [bool]$packageResult.LeavingProcess) {
            return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'package_timeout' -Reasons @('package_timeout') -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()) -OrphanProcessId $packageResult.ProcessId -OrphanPackageId $item.Id)
        }

        $interruptReason = $null
        if (-not $Manual) {
            $controlAfter = & $getControlHook $root
            if (($null -ne $controlAfter -and $controlAfter.stopRequested) -or (Test-SUMonitorSuspended)) { $interruptReason = 'stop_requested' }
            elseif ($null -ne $controlAfter -and $controlAfter.manualPaused) { $interruptReason = 'pause_requested' }
            elseif ([bool]$Config.safety.requireIdle) {
                $idleAfter = & $getIdleHook
                if ($null -eq $idleAfter -or [double]$idleAfter -lt $idleThresholdSeconds) { $interruptReason = 'user_active' }
            }
        }
        if ($interruptReason) {
            Write-SULog -Event 'maintenance_interrupted' -Config $Config -Data @{ run_id = $RunId; reason = $interruptReason; remaining = ($deferred.Count + $pending.Count) }
            return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason $interruptReason -Reasons @($interruptReason) -Queue (@($deferred.ToArray()) + @($pending.ToArray())) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
        }
    }

    if ($processed -eq 0 -and $skippedExhausted -and $results.Count -eq 0) {
        return (New-SUQueueOutcomeResult -Outcome 'interrupted' -Reason 'daily_limit' -Reasons @('daily_limit') -Queue @($deferred.ToArray()) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
    }

    $skippedReasonCodes = @($skippedResults.ToArray() | ForEach-Object { [string](Get-SUSelectionValue -Object $_ -Name 'ReasonCode' -Default '') } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    if ($processed -eq 0 -and $failed -eq 0 -and $skippedResults.Count -gt 0) {
        $noWorkReason = if ($skippedReasonCodes.Count -gt 0) { [string]$skippedReasonCodes[0] } else { 'no_updates' }
        return (New-SUQueueOutcomeResult -Outcome 'no_updates' -Reason $noWorkReason -Reasons @($skippedReasonCodes) -Queue @($deferred.ToArray()) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
    }

    $outcome = if ($failed -eq 0) { 'completed' } else { 'partial_success' }
    return (New-SUQueueOutcomeResult -Outcome $outcome -Reason $null -Reasons @($skippedReasonCodes) -Queue @($deferred.ToArray()) -Results @($results.ToArray()) -Processed $processed -Succeeded $succeeded -Failed $failed -Skipped @($skippedResults.ToArray()))
}

function Add-SUSkippedHistoryEntries {
    param(
        [object[]]$Skipped,
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][string]$Trigger,
        [Parameter(Mandatory = $true)][object]$Config
    )
    foreach ($item in @($Skipped)) {
        Add-SUHistoryEntry -Config $Config -Entry ([pscustomobject]@{
            TimestampUtc        = Get-SUNowUtcString
            RunId               = $RunId
            Trigger             = $Trigger
            PackageId           = $item.Id
            Name                = $item.Name
            Source              = $item.Source
            FromVersion         = $item.Version
            ToVersion           = $item.Available
            AfterVersion        = $null
            Status              = 'skipped'
            ExitCode            = $null
            ExitCodeHex         = $null
            ReasonCode          = $item.ReasonCode
            Reason              = $item.Reason
            ErrorText           = ''
            StartedAtUtc        = $null
            EndedAtUtc          = $null
            DurationSeconds     = 0
            Attempt             = 0
            AttemptsToday       = 0
            UserInterrupted     = $false
            SafeCancelRequested = $false
        })
    }
}

function Update-SUMaintenancePauseState {
    param(
        [string[]]$Reasons,
        [object]$Snapshot,
        [object]$Config,
        [string]$Phase = 'blocked'
    )
    $before = Read-SUState
    $previousReasons = @($before.lastPauseReasons | Where-Object { $null -ne $_ })
    $state = Update-SUState -Mutate {
        param($s)
        $s.phase = $Phase
        $s.lastPauseReasons = @($Reasons)
        if ($null -ne $Snapshot) {
            $s.lastEvaluation = [pscustomobject]@{
                CapturedAtUtc      = $Snapshot.CapturedAtUtc
                IdleSeconds        = $Snapshot.IdleSeconds
                AcPowerOk          = $Snapshot.AcPowerOk
                CpuAveragePercent  = $Snapshot.CpuAveragePercent
                MemoryAvailableMB  = $Snapshot.MemoryAvailableMB
                DiskAveragePercent = $Snapshot.DiskAveragePercent
                NetworkOk          = $Snapshot.NetworkOk
                ComputeProcesses   = @($Snapshot.ComputeProcesses)
                TransferProcesses  = @($Snapshot.TransferProcesses)
                ConflictProcesses  = @($Snapshot.ConflictProcesses)
                Errors             = @($Snapshot.Errors)
            }
        }
    }
    $previousKey = ($previousReasons | Sort-Object) -join '|'
    $currentKey = (@($Reasons) | Sort-Object) -join '|'
    if ($previousKey -ne $currentKey) {
        Write-SULog -Event 'maintenance_paused' -Config $Config -Data @{
            reasons = (@($Reasons) -join ','); message = (Get-SUReasonText -Reasons @($Reasons))
        }
    }
    return $state
}

function Invoke-SUSelectionMaintenance {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath,
        [Parameter(Mandatory = $true)][object]$State,
        [Parameter(Mandatory = $true)][string]$Trigger,
        [switch]$Manual,
        [Parameter(Mandatory = $true)][string]$RunId,
        [string[]]$RequestedIds = @()
    )

    $requestedList = @($RequestedIds | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_) })
    $selectionStarted = Get-SUNowUtcString
    $existingQueue = @($State.queue | Where-Object { $null -ne $_ })
    $pendingBefore = $existingQueue.Count

    $safety = Test-SUSafety -Config $Config -RootPath $RootPath -RequireIdle:(-not $Manual)
    if ($null -eq $safety -or -not [bool]$safety.Ok) {
        $reasons = if ($null -ne $safety) { @($safety.Reasons) } else { @('safety_probe_failed') }
        [void](Update-SUMaintenancePauseState -Reasons $reasons -Snapshot $safety.Snapshot -Config $Config)
        return [pscustomobject]@{
            RunId = $RunId; Outcome = 'blocked'; Reason = [string]@($reasons)[0]; Reasons = @($reasons)
            Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingBefore
            RequestedIds = @($requestedList); SelectedIds = @(); Skipped = @(); Results = @()
            DiscoveryErrorCode = $null; DiscoveryErrorText = $null; FailedSources = @(); PartialDiscovery = $false
        }
    }

    Write-SULog -Event 'discovery_started' -Config $Config -Data @{ run_id = $RunId }
    $plan = Get-SUUpgradePlan -Config $Config -RootPath $RootPath
    if ($null -eq $plan -or -not [bool](Get-SUSelectionValue -Object $plan -Name 'DiscoverySucceeded' -Default $false)) {
        $discoveryCode = [string](Get-SUSelectionValue -Object $plan -Name 'DiscoveryErrorCode' -Default 'discovery_failed')
        if ([string]::IsNullOrWhiteSpace($discoveryCode)) { $discoveryCode = 'discovery_failed' }
        $discoveryText = [string](Get-SUSelectionValue -Object $plan -Name 'DiscoveryErrorText' -Default '')
        Write-SULog -Event 'discovery_failed' -Level 'WARN' -Config $Config -Data @{
            run_id = $RunId; error_code = $discoveryCode; error = $discoveryText
        }
        return [pscustomobject]@{
            RunId = $RunId; Outcome = 'discovery_failed'; Reason = $discoveryCode; Reasons = @($discoveryCode)
            Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingBefore
            RequestedIds = @($requestedList); SelectedIds = @(); Skipped = @(); Results = @()
            DiscoveryErrorCode = $discoveryCode; DiscoveryErrorText = $discoveryText
            FailedSources = @(); PartialDiscovery = $false
        }
    }

    $selectionSourceFailure = Get-SUPlanSourceFailure -Plan $plan -Config $Config
    $selectionPartialDiscovery = [bool]$selectionSourceFailure.HasPartialFailure
    $selectionFailedSources = @($selectionSourceFailure.FailedSources)
    $selectionDiscoveryErrorText = [string]$selectionSourceFailure.ErrorText
    $resolution = Resolve-SUSelectionCandidates -Plan $plan -RequestedIds $requestedList -ExistingQueue $existingQueue -Config $Config -NowUtc (Get-SUNowUtcString) -PartialDiscoveryFailure $selectionPartialDiscovery -FailedSources $selectionFailedSources -SourceFailure $selectionSourceFailure
    $selectedIds = @($resolution.SelectedIds)
    $skippedEntries = @($resolution.Skipped)
    $queueToRun = @($resolution.Items)
    $skipReasons = @($skippedEntries | ForEach-Object { [string]$_.ReasonCode } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    if ($selectionPartialDiscovery -and -not ($skipReasons -contains 'discovery_partial_failure')) {
        $skipReasons = @($skipReasons) + @('discovery_partial_failure')
    }

    if (@($skippedEntries).Count -gt 0) {
        Add-SUSkippedHistoryEntries -Skipped $skippedEntries -RunId $RunId -Trigger $Trigger -Config $Config
    }

    if ($queueToRun.Count -eq 0) {
        $outcome = if ($skippedEntries.Count -gt 0) { 'failed' } else { 'no_work' }
        $primaryReason = if ($skipReasons.Count -gt 0) { [string]$skipReasons[0] } else { 'no_work' }
        Write-SULog -Event 'maintenance_complete' -Config $Config -Data @{
            run_id = $RunId; outcome = $outcome; processed = 0; succeeded = 0; failed = 0; pending = $pendingBefore
        }
        return [pscustomobject]@{
            RunId = $RunId; Outcome = $outcome; Reason = $primaryReason; Reasons = @($skipReasons)
            Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingBefore
            RequestedIds = @($requestedList); SelectedIds = @(); Skipped = @($skippedEntries); Results = @()
            DiscoveryErrorCode = $null; DiscoveryErrorText = $selectionDiscoveryErrorText
            FailedSources = @($selectionFailedSources); PartialDiscovery = $selectionPartialDiscovery
        }
    }

    $selectedKeyMap = @{}
    foreach ($selectedId in $selectedIds) {
        $selectedKeyMap[([string]$selectedId).Trim().ToLowerInvariant()] = $true
    }
    $unselected = @($existingQueue | Where-Object {
        $itemId = ([string](Get-SUSelectionValue -Object $_ -Name 'Id' -Default '')).Trim().ToLowerInvariant()
        return (-not $selectedKeyMap.ContainsKey($itemId))
    })
    [void](Update-SUState -Mutate {
        param($s)
        $s.queue = @($unselected + $queueToRun)
        $s.activePackage = $null
        $s.phase = 'maintaining'
        $s.lastPauseReasons = @()
    })

    $hooks = New-SUMaintenanceHooks -Config $Config
    $queueResult = Invoke-SUQueue -Config $Config -Queue $queueToRun -RunId $RunId -Trigger $Trigger -Manual:$Manual -Hooks $hooks
    $ended = Get-SUNowUtcString
    $combinedQueue = @($unselected) + @($queueResult.Queue | Where-Object { $null -ne $_ })
    $outcome = [string]$queueResult.Outcome
    $queueSkipped = @()
    if ($null -ne $queueResult.PSObject.Properties['Skipped']) { $queueSkipped = @($queueResult.Skipped | Where-Object { $null -ne $_ }) }
    $allSkippedEntries = @($skippedEntries) + @($queueSkipped)
    $allSkipReasons = @($skipReasons)
    foreach ($queueSk in $queueSkipped) {
        $queueSkCode = [string](Get-SUSelectionValue -Object $queueSk -Name 'ReasonCode' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($queueSkCode) -and -not ($allSkipReasons -contains $queueSkCode)) {
            $allSkipReasons = @($allSkipReasons) + @($queueSkCode)
        }
    }
    $reasonList = New-Object 'System.Collections.Generic.List[string]'
    foreach ($reason in @($queueResult.Reasons)) {
        $reasonText = [string]$reason
        if (-not [string]::IsNullOrWhiteSpace($reasonText) -and -not $reasonList.Contains($reasonText)) { $reasonList.Add($reasonText) }
    }
    foreach ($skipReason in @($allSkipReasons)) {
        $skipText = [string]$skipReason
        if (-not [string]::IsNullOrWhiteSpace($skipText) -and -not $reasonList.Contains($skipText)) { $reasonList.Add($skipText) }
    }
    if ($allSkippedEntries.Count -gt 0 -and $outcome -in @('completed', 'no_updates', 'no_work', 'failed')) {
        $outcome = 'partial_success'
    }
    $primaryReason = [string]$queueResult.Reason
    if ([string]::IsNullOrWhiteSpace($primaryReason) -and $allSkipReasons.Count -gt 0 -and $outcome -eq 'partial_success') {
        $primaryReason = [string]$allSkipReasons[0]
    }
    $reasonsArray = @($reasonList.ToArray())
    $summary = [pscustomobject]@{
        RunId = $RunId; Trigger = $Trigger; StartedAtUtc = $selectionStarted; EndedAtUtc = $ended
        Outcome = $outcome; Processed = [int]$queueResult.Processed; Succeeded = [int]$queueResult.Succeeded
        Failed = [int]$queueResult.Failed; Pending = $combinedQueue.Count; Reasons = @($reasonsArray)
    }
    $resultOrphanPid = $queueResult.PSObject.Properties['OrphanProcessId']
    $resultOrphanPackage = $queueResult.PSObject.Properties['OrphanPackageId']
    $terminalOutcomeValue = $outcome
    if ($null -ne $queueResult.PSObject.Properties['TerminalOutcome'] -and -not [string]::IsNullOrWhiteSpace([string]$queueResult.TerminalOutcome)) {
        $terminalOutcomeValue = [string]$queueResult.TerminalOutcome
    }
    [void](Update-SUState -Mutate {
        param($s)
        $s.queue = @($combinedQueue)
        $s.activePackage = $null
        $s.lastMaintenance = $summary
        if ($terminalOutcomeValue -eq 'blocked') {
            $s.phase = 'blocked'
            $s.lastPauseReasons = @($queueResult.Reasons)
        }
        elseif ($terminalOutcomeValue -eq 'interrupted') {
            $s.phase = if ([string]$queueResult.Reason -eq 'outside_window') { 'paused' } else { 'interrupted' }
            $s.lastPauseReasons = @($queueResult.Reasons)
        }
        else {
            $s.phase = 'idle'
            $s.lastPauseReasons = @()
        }
        if ($null -ne $resultOrphanPid -and $null -ne $resultOrphanPid.Value) {
            $s.orphanProcess = [pscustomobject]@{
                processId = $resultOrphanPid.Value; packageId = $resultOrphanPackage.Value
                detectedAtUtc = $ended
            }
        }
        if ($outcome -in @('completed', 'partial_success')) {
            $s.lastCompletedAtUtc = $ended
        }
    })
    Write-SULog -Event 'maintenance_complete' -Config $Config -Data @{
        run_id = $RunId; outcome = $outcome; processed = $queueResult.Processed
        succeeded = $queueResult.Succeeded; failed = $queueResult.Failed; pending = $combinedQueue.Count
        requested = @($requestedList).Count; selected = @($selectedIds).Count; rejected = @($skippedEntries).Count
    }
    return [pscustomobject]@{
        RunId = $RunId; Outcome = $outcome; TerminalOutcome = $terminalOutcomeValue; Reason = $primaryReason; Reasons = @($reasonsArray)
        Processed = [int]$queueResult.Processed; Succeeded = [int]$queueResult.Succeeded
        Failed = [int]$queueResult.Failed; Pending = $combinedQueue.Count
        RequestedIds = @($requestedList); SelectedIds = @($selectedIds); Skipped = @($allSkippedEntries)
        Results = @($queueResult.Results)
        DiscoveryErrorCode = $null; DiscoveryErrorText = $selectionDiscoveryErrorText
        FailedSources = @($selectionFailedSources); PartialDiscovery = $selectionPartialDiscovery
    }
}

function Invoke-SUMaintenance {
    param(
        [ValidateSet('automatic', 'manual')][string]$Trigger = 'automatic',
        [object]$Config,
        [string]$RootPath,
        [string[]]$RequestedIds = @()
    )

    if ($null -eq $Config) { $Config = Read-SUConfig }
    $manual = ($Trigger -eq 'manual')
    $lockTimeout = [int]$Config.monitor.maintenanceLockWaitSeconds * 1000
    $lock = Enter-SUResourceLock -Kind 'Maintenance' -RootPath $RootPath -TimeoutMilliseconds $lockTimeout
    if ($null -eq $lock) {
        return [pscustomobject]@{
            RunId = $null; Outcome = 'busy'; Reason = 'maintenance_busy'; Reasons = @('maintenance_busy')
            Processed = 0; Succeeded = 0; Failed = 0; Pending = 0
        }
    }

    $runId = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $runStarted = Get-SUNowUtcString
    try {
        $control = Read-SUControl
        if ($control.stopRequested -or (Test-SUMonitorSuspended)) {
            if ($control.stopRequested) {
                [void](Update-SUState -Mutate { param($s) $s.phase = 'stopping'; $s.lastPauseReasons = @('stop_requested') })
            }
            $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
            return [pscustomobject]@{ RunId = $runId; Outcome = 'paused'; Reason = 'stop_requested'; Reasons = @('stop_requested'); Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount }
        }
        if ((Test-SUAdminModeEnabled -Config $Config) -and -not (Test-SUElevated)) {
            [void](Update-SUMaintenancePauseState -Reasons @('elevation_required') -Snapshot $null -Config $Config -Phase 'blocked')
            $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
            return [pscustomobject]@{
                RunId = $runId; Outcome = 'blocked'; Reason = 'elevation_required'; Reasons = @('elevation_required')
                Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount
            }
        }
        if ($control.manualPaused -and -not $manual) {
            [void](Update-SUMaintenancePauseState -Reasons @('manual_paused') -Snapshot $null -Config $Config -Phase 'paused')
            $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
            return [pscustomobject]@{ RunId = $runId; Outcome = 'paused'; Reason = 'manual_paused'; Reasons = @('manual_paused'); Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount }
        }
        if (-not $manual -and -not (Test-SUScheduleWindow -Config $Config)) {
            [void](Update-SUMaintenancePauseState -Reasons @('outside_window') -Snapshot $null -Config $Config -Phase 'paused')
            $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
            return [pscustomobject]@{ RunId = $runId; Outcome = 'paused'; Reason = 'outside_window'; Reasons = @('outside_window'); Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount }
        }

        $state = Read-SUState
        if ($null -ne $state.orphanProcess -and $null -ne $state.orphanProcess.processId) {
            $stillAlive = Get-Process -Id ([int]$state.orphanProcess.processId) -ErrorAction SilentlyContinue
            if ($null -eq $stillAlive) {
                $state = Update-SUState -Mutate { param($s) $s.orphanProcess = $null }
            }
            else {
                # A timeout never gives another installer permission to start, even in manual mode.
                [void](Update-SUMaintenancePauseState -Reasons @('package_timeout') -Snapshot $null -Config $Config -Phase 'blocked')
                try {
                    Write-SULog -Event 'maintenance_blocked' -Level 'WARN' -Config $Config -Data @{
                        run_id = $runId; reason = 'package_timeout'
                        package_id = [string]$state.orphanProcess.packageId
                        process_id = [int]$state.orphanProcess.processId
                    }
                }
                catch { }
                return [pscustomobject]@{
                    RunId = $runId; Outcome = 'blocked'; Reason = 'package_timeout'; Reasons = @('package_timeout')
                    Processed = 0; Succeeded = 0; Failed = 0; Pending = @($state.queue).Count
                }
            }
        }
        $selectionRequested = @($RequestedIds | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_) })
        if ($selectionRequested.Count -gt 0) {
            return (Invoke-SUSelectionMaintenance -Config $Config -RootPath $RootPath -State $state -Trigger $Trigger -Manual:$manual -RunId $runId -RequestedIds $selectionRequested)
        }
        $decision = Get-SUQueueDecision -State $state -Config $Config -Manual:$manual
        if ($decision.Type -eq 'none') {
            $state = Update-SUState -Mutate {
                param($s)
                $s.phase = if ($decision.Reason -eq 'daily_limit') { 'idle' } else { 'cooldown' }
                $s.lastPauseReasons = @()
            }
            return [pscustomobject]@{
                RunId = $runId; Outcome = 'no_work'; Reason = $decision.Reason; Reasons = @()
                Processed = 0; Succeeded = 0; Failed = 0; Pending = @($state.queue).Count
            }
        }

        Write-SULog -Event 'maintenance_start' -Config $Config -Data @{ run_id = $runId; trigger = $Trigger; work = $decision.Type }
        $safety = Test-SUSafety -Config $Config -RootPath $RootPath -RequireIdle:(-not $manual)
        if (-not $safety.Ok) {
            [void](Update-SUMaintenancePauseState -Reasons @($safety.Reasons) -Snapshot $safety.Snapshot -Config $Config)
            return [pscustomobject]@{
                RunId = $runId; Outcome = 'blocked'; Reason = @($safety.Reasons)[0]; Reasons = @($safety.Reasons)
                Processed = 0; Succeeded = 0; Failed = 0; Pending = @((Read-SUState).queue).Count
            }
        }

        $queueToRun = @()
        $notDue = @()
        $maintenanceSkipped = @()
        $maintenanceHardReasons = @()
        $maintenancePartialDiscovery = $false
        $maintenanceFailedSources = @()
        $maintenanceDiscoveryErrorText = $null
        if ($decision.Type -eq 'full') {
            if (-not $manual -and -not (Test-SUScheduleWindow -Config $Config)) {
                [void](Update-SUMaintenancePauseState -Reasons @('outside_window') -Snapshot $null -Config $Config -Phase 'paused')
                $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
                return [pscustomobject]@{
                    RunId = $runId; Outcome = 'paused'; Reason = 'outside_window'; Reasons = @('outside_window')
                    Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount
                }
            }
            Write-SULog -Event 'discovery_started' -Config $Config -Data @{ run_id = $runId }
            $plan = Get-SUUpgradePlan -Config $Config -RootPath $RootPath
            if ($null -eq $plan -or -not [bool](Get-SUSelectionValue -Object $plan -Name 'DiscoverySucceeded' -Default $false)) {
                $discoveryCode = [string](Get-SUSelectionValue -Object $plan -Name 'DiscoveryErrorCode' -Default 'discovery_failed')
                $discoveryText = [string](Get-SUSelectionValue -Object $plan -Name 'DiscoveryErrorText' -Default '')
                $next = [DateTime]::UtcNow.AddMinutes([double]$Config.schedule.retry.discoveryFailureDelayMinutes).ToString('o')
                [void](Update-SUState -Mutate {
                    param($s)
                    $s.phase = 'cooldown'
                    $s.nextDiscoveryAtUtc = $next
                    $s.lastPauseReasons = @($discoveryCode)
                })
                Write-SULog -Event 'discovery_failed' -Level 'WARN' -Config $Config -Data @{
                    run_id = $runId; error_code = $discoveryCode; error = $discoveryText
                }
                return [pscustomobject]@{
                    RunId = $runId; Outcome = 'discovery_failed'; Reason = $discoveryCode
                    Reasons = @($discoveryCode); Processed = 0; Succeeded = 0; Failed = 0; Pending = 0
                    DiscoveryErrorCode = $discoveryCode; DiscoveryErrorText = $discoveryText
                    FailedSources = @(); PartialDiscovery = $false
                }
            }

            $sourceFailure = Get-SUPlanSourceFailure -Plan $plan -Config $Config
            $partialDiscovery = [bool]$sourceFailure.HasPartialFailure
            $failedSources = @($sourceFailure.FailedSources)
            $discoveryErrorText = [string]$sourceFailure.ErrorText
            $existingBeforeDiscovery = @($state.queue | Where-Object { $null -ne $_ })
            $preservedFailedQueue = New-Object 'System.Collections.Generic.List[object]'
            $preservedManualReviewQueue = New-Object 'System.Collections.Generic.List[object]'
            foreach ($oldItem in $existingBeforeDiscovery) {
                if ($null -eq $oldItem) { continue }
                if ([string](Get-SUSelectionValue -Object $oldItem -Name 'Status' -Default '') -eq 'needs_manual_review') {
                    $preservedManualReviewQueue.Add($oldItem)
                    continue
                }
                $oldSource = [string](Get-SUSelectionValue -Object $oldItem -Name 'Source' -Default '')
                if ($partialDiscovery -and (Test-SUSourceFailed -SourceFailure $sourceFailure -Source $oldSource)) {
                    Set-SUQueueItemSourceUnverified -Item $oldItem -Unverified $true
                    $preservedFailedQueue.Add($oldItem)
                }
            }
            $planAll = @(Get-SUSelectionValue -Object $plan -Name 'All' -Default @() | Where-Object { $null -ne $_ })
            $planSkippedOriginal = @(Get-SUSelectionValue -Object $plan -Name 'Skipped' -Default @() | Where-Object { $null -ne $_ })
            $planEligible = @(Get-SUSelectionValue -Object $plan -Name 'Eligible' -Default @() | Where-Object { $null -ne $_ })
            $failedSourceCandidateNotes = New-Object 'System.Collections.Generic.List[object]'
            $eligibleForQueue = New-Object 'System.Collections.Generic.List[object]'
            foreach ($candidate in $planEligible) {
                $candidateSource = [string](Get-SUSelectionValue -Object $candidate -Name 'Source' -Default '')
                if ($partialDiscovery -and (Test-SUSourceFailed -SourceFailure $sourceFailure -Source $candidateSource)) {
                    $failedSourceCandidateNotes.Add((New-SUSkippedSelectionEntry -Package $candidate -ReasonCode 'source_unverified' -Reason ('source_unverified: ' + $candidateSource)))
                    continue
                }
                $eligibleForQueue.Add($candidate)
            }
            $eligibleAmbiguity = Get-SUAmbiguousIdReport -Items @($eligibleForQueue.ToArray())
            $preservedIdKeys = @{}
            foreach ($preservedItem in $preservedFailedQueue) {
                $preservedId = ([string](Get-SUSelectionValue -Object $preservedItem -Name 'Id' -Default '')).Trim().ToLowerInvariant()
                if (-not [string]::IsNullOrWhiteSpace($preservedId)) { $preservedIdKeys[$preservedId] = $true }
            }
            $preservedManualReviewKeys = @{}
            foreach ($manualItem in $preservedManualReviewQueue) {
                $manualId = ([string](Get-SUSelectionValue -Object $manualItem -Name 'Id' -Default '')).Trim().ToLowerInvariant()
                if (-not [string]::IsNullOrWhiteSpace($manualId)) { $preservedManualReviewKeys[$manualId] = $true }
            }
            $preservedConflictNotes = New-Object 'System.Collections.Generic.List[object]'
            $uniqueEligible = New-Object 'System.Collections.Generic.List[object]'
            foreach ($candidate in @($eligibleForQueue.ToArray())) {
                $candidateId = ([string](Get-SUSelectionValue -Object $candidate -Name 'Id' -Default '')).Trim().ToLowerInvariant()
                if ($preservedManualReviewKeys.ContainsKey($candidateId)) {
                    $preservedConflictNotes.Add((New-SUSkippedSelectionEntry -Package $candidate -ReasonCode 'needs_manual_review' -Reason 'needs_manual_review: preserved until user confirms'))
                    continue
                }
                if ($preservedIdKeys.ContainsKey($candidateId)) {
                    $preservedConflictNotes.Add((New-SUSkippedSelectionEntry -Package $candidate -ReasonCode 'ambiguous_source' -Reason 'ambiguous_source: same id preserved from unverified source'))
                    continue
                }
                if ($eligibleAmbiguity.Keys.ContainsKey($candidateId)) { continue }
                $uniqueEligible.Add($candidate)
            }
            $hardSkipped = @($eligibleAmbiguity.Notes) + @($failedSourceCandidateNotes.ToArray()) + @($preservedConflictNotes.ToArray())
            $planSkipped = @($planSkippedOriginal) + @($hardSkipped)
            $hardReasonCodes = @($hardSkipped | ForEach-Object { [string]$_.ReasonCode } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
            $allSkipReasonCodes = @($planSkipped | ForEach-Object { [string]$_.ReasonCode } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
            Add-SUSkippedHistoryEntries -Skipped $planSkipped -RunId $runId -Trigger $Trigger -Config $Config
            foreach ($skipped in $planSkipped) {
                Write-SULog -Event 'candidate_skipped' -Config $Config -Data @{
                    run_id = $runId; package_id = $skipped.Id; reason_code = $skipped.ReasonCode
                }
            }
            $nowUtc = Get-SUNowUtcString
            $queueToRun = @($uniqueEligible.ToArray() | ForEach-Object { New-SUQueueItemFromPackage -Package $_ -NowUtc $nowUtc })
            $preservedQueueItems = @($preservedFailedQueue.ToArray()) + @($preservedManualReviewQueue.ToArray())
            $notDue = @($preservedQueueItems)
            $queueSnapshot = @($queueToRun) + @($preservedQueueItems)
            $skippedSnapshot = @($planSkipped | Select-Object -First 100 | ForEach-Object {
                [pscustomobject]@{ Id = $_.Id; Name = $_.Name; ReasonCode = $_.ReasonCode; AtUtc = $nowUtc }
            })
            $initialReasons = New-Object 'System.Collections.Generic.List[string]'
            if ($partialDiscovery) { $initialReasons.Add('discovery_partial_failure') }
            foreach ($hardCode in @($hardReasonCodes)) {
                if (-not $initialReasons.Contains([string]$hardCode)) { $initialReasons.Add([string]$hardCode) }
            }
            if ($queueToRun.Count -eq 0) {
                foreach ($skipCode in @($allSkipReasonCodes)) {
                    if (-not $initialReasons.Contains([string]$skipCode)) { $initialReasons.Add([string]$skipCode) }
                }
            }
            $initialOutcome = if ($partialDiscovery) { 'partial_success' } else { 'no_updates' }
            $initialReasonArray = @($initialReasons.ToArray())
            [void](Update-SUState -Mutate {
                param($s)
                $s.lastFullRunDate = Get-SULocalDateText
                $s.lastDiscoveryAtUtc = $nowUtc
                $s.nextDiscoveryAtUtc = $null
                $s.lastSkipped = @($skippedSnapshot)
                $s.queue = @($queueSnapshot)
                $s.phase = if ($queueToRun.Count -gt 0) { 'maintaining' } else { 'idle' }
                $s.lastPauseReasons = @()
            })
            Write-SULog -Event 'discovery_complete' -Config $Config -Data @{
                run_id = $runId; candidates = $planAll.Count; eligible = $queueToRun.Count; skipped = $planSkipped.Count
                failed_sources = ($failedSources -join ',')
            }
            $maintenanceSkipped = @($planSkipped)
            $maintenanceHardReasons = @($hardReasonCodes)
            $maintenancePartialDiscovery = $partialDiscovery
            $maintenanceFailedSources = @($failedSources)
            $maintenanceDiscoveryErrorText = $discoveryErrorText
            if ($queueToRun.Count -eq 0) {
                $ended = Get-SUNowUtcString
                $initialPrimaryReason = if ($initialReasonArray.Count -gt 0) { [string]$initialReasonArray[0] } else { 'no_updates' }
                $summary = [pscustomobject]@{
                    RunId = $runId; Trigger = $Trigger; StartedAtUtc = $runStarted; EndedAtUtc = $ended
                    Outcome = $initialOutcome; Processed = 0; Succeeded = 0; Failed = 0; Pending = $preservedQueueItems.Count
                    Reasons = @($initialReasonArray); DiscoveryErrorText = $discoveryErrorText; FailedSources = @($failedSources)
                }
                [void](Update-SUState -Mutate {
                    param($s)
                    $s.lastMaintenance = $summary
                    $s.lastCompletedAtUtc = $ended
                    $s.phase = 'idle'
                })
                Write-SULog -Event 'maintenance_complete' -Config $Config -Data @{
                    run_id = $runId; outcome = $initialOutcome; succeeded = 0; failed = 0; pending = $preservedQueueItems.Count
                    reasons = (@($initialReasonArray) -join ',')
                }
                return [pscustomobject]@{
                    RunId = $runId; Outcome = $initialOutcome; Reason = $initialPrimaryReason; Reasons = @($initialReasonArray)
                    Processed = 0; Succeeded = 0; Failed = 0; Pending = $preservedQueueItems.Count
                    RequestedIds = @(); SelectedIds = @(); Skipped = @($planSkipped); Results = @()
                    DiscoveryErrorCode = $null; DiscoveryErrorText = $discoveryErrorText
                    FailedSources = @($failedSources); PartialDiscovery = $partialDiscovery
                }
            }
        }
        else {
            $stateQueueAll = @($state.queue | Where-Object { $null -ne $_ })
            $queueAmbiguity = Get-SUAmbiguousIdReport -Items $stateQueueAll
            $runnable = New-Object 'System.Collections.Generic.List[object]'
            $ambiguousDue = New-Object 'System.Collections.Generic.List[object]'
            $unverifiedDue = New-Object 'System.Collections.Generic.List[object]'
            $dueAmbiguousKeys = @{}
            foreach ($dueItem in @($decision.Queue)) {
                if ($null -eq $dueItem) { continue }
                $dueKey = ([string](Get-SUSelectionValue -Object $dueItem -Name 'Id' -Default '')).Trim().ToLowerInvariant()
                if ($queueAmbiguity.Keys.Count -gt 0 -and $queueAmbiguity.Keys.ContainsKey($dueKey)) {
                    $ambiguousDue.Add($dueItem)
                    $dueAmbiguousKeys[$dueKey] = $true
                }
                elseif (Test-SUQueueItemSourceUnverified -Item $dueItem) {
                    $unverifiedDue.Add($dueItem)
                }
                else {
                    $runnable.Add($dueItem)
                }
            }
            $queueToRun = @($runnable.ToArray())
            $notDue = @($decision.NotDue) + @($ambiguousDue.ToArray()) + @($unverifiedDue.ToArray())
            $ambiguousNotes = @($queueAmbiguity.Notes | Where-Object {
                $noteKey = ([string](Get-SUSelectionValue -Object $_ -Name 'Id' -Default '')).Trim().ToLowerInvariant()
                return $dueAmbiguousKeys.ContainsKey($noteKey)
            })
            if ($ambiguousNotes.Count -gt 0) {
                Add-SUSkippedHistoryEntries -Skipped $ambiguousNotes -RunId $runId -Trigger $Trigger -Config $Config
                foreach ($ambiguousNote in $ambiguousNotes) {
                    Write-SULog -Event 'candidate_skipped' -Config $Config -Data @{
                        run_id = $runId; package_id = $ambiguousNote.Id; reason_code = $ambiguousNote.ReasonCode
                    }
                }
            }
            foreach ($unverifiedItem in $unverifiedDue) {
                Write-SULog -Event 'candidate_skipped' -Config $Config -Data @{
                    run_id = $runId; package_id = [string](Get-SUSelectionValue -Object $unverifiedItem -Name 'Id' -Default ''); reason_code = 'source_unverified'
                }
            }
            if ($queueToRun.Count -eq 0 -and ($unverifiedDue.Count -gt 0 -or $ambiguousDue.Count -gt 0)) {
                $blockReason = if ($unverifiedDue.Count -gt 0) { 'source_unverified' } else { 'ambiguous_source' }
                $filteredSkipped = New-Object 'System.Collections.Generic.List[object]'
                foreach ($unverifiedBlocked in $unverifiedDue) {
                    $filteredSkipped.Add((New-SUSkippedSelectionEntry -Package $unverifiedBlocked -ReasonCode 'source_unverified' -Reason 'source_unverified: discovery failed'))
                }
                if (@($ambiguousNotes).Count -gt 0) {
                    foreach ($ambiguousBlocked in @($ambiguousNotes)) { $filteredSkipped.Add($ambiguousBlocked) }
                }
                else {
                    foreach ($ambiguousItem in $ambiguousDue) {
                        $filteredSkipped.Add((New-SUSkippedSelectionEntry -Package $ambiguousItem -ReasonCode 'ambiguous_source'))
                    }
                }
                [void](Update-SUState -Mutate { param($s) $s.phase = 'blocked'; $s.lastPauseReasons = @($blockReason) })
                $blockedPendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
                Write-SULog -Event 'maintenance_complete' -Config $Config -Data @{
                    run_id = $runId; outcome = 'blocked'; processed = 0; succeeded = 0; failed = 0; pending = $blockedPendingCount; reasons = $blockReason
                }
                return [pscustomobject]@{
                    RunId = $runId; Outcome = 'blocked'; Reason = $blockReason; Reasons = @($blockReason)
                    Processed = 0; Succeeded = 0; Failed = 0; Pending = $blockedPendingCount
                    RequestedIds = @(); SelectedIds = @(); Skipped = @($filteredSkipped.ToArray()); Results = @()
                    DiscoveryErrorCode = $null; DiscoveryErrorText = $null; FailedSources = @(); PartialDiscovery = $false
                }
            }
            [void](Update-SUState -Mutate { param($s) $s.phase = 'maintaining'; $s.lastPauseReasons = @() })
        }

        $hooks = New-SUMaintenanceHooks -Config $Config

        $queueResult = Invoke-SUQueue -Config $Config -Queue $queueToRun -RunId $runId -Trigger $Trigger -Manual:$manual -Hooks $hooks
        $ended = Get-SUNowUtcString
        $combinedQueue = @($queueResult.Queue | Where-Object { $null -ne $_ }) + @($notDue | Where-Object { $null -ne $_ })
        $outcome = [string]$queueResult.Outcome
        $finalReasonList = New-Object 'System.Collections.Generic.List[string]'
        foreach ($queueReason in @($queueResult.Reasons)) {
            $queueReasonText = [string]$queueReason
            if (-not [string]::IsNullOrWhiteSpace($queueReasonText) -and -not $finalReasonList.Contains($queueReasonText)) {
                $finalReasonList.Add($queueReasonText)
            }
        }
        $queueExecutionSkipped = @()
        if ($null -ne $queueResult.PSObject.Properties['Skipped']) { $queueExecutionSkipped = @($queueResult.Skipped | Where-Object { $null -ne $_ }) }
        if ($queueExecutionSkipped.Count -gt 0) {
            $maintenanceSkipped = @($maintenanceSkipped) + @($queueExecutionSkipped)
            foreach ($queueSk in $queueExecutionSkipped) {
                $queueSkCode = [string](Get-SUSelectionValue -Object $queueSk -Name 'ReasonCode' -Default '')
                if (-not [string]::IsNullOrWhiteSpace($queueSkCode) -and -not $finalReasonList.Contains($queueSkCode)) {
                    $finalReasonList.Add($queueSkCode)
                }
            }
        }
        if ($decision.Type -eq 'full') {
            if ($maintenancePartialDiscovery -and -not $finalReasonList.Contains('discovery_partial_failure')) {
                $finalReasonList.Add('discovery_partial_failure')
            }
            foreach ($hardReason in @($maintenanceHardReasons)) {
                $hardReasonText = [string]$hardReason
                if (-not [string]::IsNullOrWhiteSpace($hardReasonText) -and -not $finalReasonList.Contains($hardReasonText)) {
                    $finalReasonList.Add($hardReasonText)
                }
            }
            if ((@($maintenanceHardReasons).Count -gt 0 -or $maintenancePartialDiscovery) -and $outcome -in @('completed', 'no_updates', 'no_work')) {
                $outcome = 'partial_success'
            }
        }
        $finalReasons = @($finalReasonList.ToArray())
        $finalReason = [string]$queueResult.Reason
        if ([string]::IsNullOrWhiteSpace($finalReason) -and $outcome -eq 'partial_success' -and $finalReasons.Count -gt 0) {
            $finalReason = [string]$finalReasons[0]
        }
        $summary = [pscustomobject]@{
            RunId = $runId; Trigger = $Trigger; StartedAtUtc = $runStarted; EndedAtUtc = $ended
            Outcome = $outcome; Processed = [int]$queueResult.Processed; Succeeded = [int]$queueResult.Succeeded
            Failed = [int]$queueResult.Failed; Pending = $combinedQueue.Count; Reasons = @($finalReasons)
            DiscoveryErrorText = $maintenanceDiscoveryErrorText; FailedSources = @($maintenanceFailedSources)
            PartialDiscovery = $maintenancePartialDiscovery
        }
        $resultOrphanPid = $queueResult.PSObject.Properties['OrphanProcessId']
        $resultOrphanPackage = $queueResult.PSObject.Properties['OrphanPackageId']
        $terminalOutcomeValue = $outcome
        if ($null -ne $queueResult.PSObject.Properties['TerminalOutcome'] -and -not [string]::IsNullOrWhiteSpace([string]$queueResult.TerminalOutcome)) {
            $terminalOutcomeValue = [string]$queueResult.TerminalOutcome
        }
        [void](Update-SUState -Mutate {
            param($s)
            $s.queue = @($combinedQueue)
            $s.activePackage = $null
            $s.lastMaintenance = $summary
            if ($terminalOutcomeValue -eq 'blocked') {
                $s.phase = 'blocked'
                $s.lastPauseReasons = @($queueResult.Reasons)
            }
            elseif ($terminalOutcomeValue -eq 'interrupted') {
                $s.phase = if ([string]$queueResult.Reason -eq 'outside_window') { 'paused' } else { 'interrupted' }
                $s.lastPauseReasons = @($queueResult.Reasons)
            }
            else {
                $s.phase = 'idle'
                $s.lastPauseReasons = @()
            }
            if ($null -ne $resultOrphanPid -and $null -ne $resultOrphanPid.Value) {
                $s.orphanProcess = [pscustomobject]@{
                    processId = $resultOrphanPid.Value; packageId = $resultOrphanPackage.Value
                    detectedAtUtc = $ended
                }
            }
            if ($outcome -in @('completed', 'partial_success')) {
                $s.lastCompletedAtUtc = $ended
            }
        })
        Write-SULog -Event 'maintenance_complete' -Config $Config -Data @{
            run_id = $runId; outcome = $outcome; processed = $queueResult.Processed
            succeeded = $queueResult.Succeeded; failed = $queueResult.Failed; pending = $combinedQueue.Count
            reasons = ($finalReasons -join ',')
        }
        return [pscustomobject]@{
            RunId = $runId; Outcome = $outcome; TerminalOutcome = $terminalOutcomeValue; Reason = $finalReason; Reasons = @($finalReasons)
            Processed = [int]$queueResult.Processed; Succeeded = [int]$queueResult.Succeeded
            Failed = [int]$queueResult.Failed; Pending = $combinedQueue.Count
            RequestedIds = @(); SelectedIds = @(); Skipped = @($maintenanceSkipped); Results = @($queueResult.Results)
            DiscoveryErrorCode = $null; DiscoveryErrorText = $maintenanceDiscoveryErrorText
            FailedSources = @($maintenanceFailedSources); PartialDiscovery = $maintenancePartialDiscovery
        }
    }
    finally {
        Exit-SUResourceLock -Lock $lock
    }
}
