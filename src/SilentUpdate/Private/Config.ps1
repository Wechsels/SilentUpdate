$script:SUDefaultConfigJson = @'
{
  "schemaVersion": 1,
  "monitor": {
    "intervalSeconds": 60,
    "idleThresholdMinutes": 30,
    "startupDelaySeconds": 5,
    "taskRepeatMinutes": 15,
    "maintenanceLockWaitSeconds": 5,
    "maxDeferralHours": 72,
    "suspendMaxHours": 168
  },
  "safety": {
    "requireAcPower": true,
    "requireIdle": true,
    "cpu": {
      "enabled": true,
      "thresholdPercent": 50,
      "sampleCount": 3,
      "sampleIntervalMilliseconds": 1000
    },
    "memory": {
      "enabled": true,
      "minimumAvailableMB": 2048
    },
    "disk": {
      "enabled": true,
      "thresholdPercent": 80,
      "sampleCount": 3,
      "sampleIntervalMilliseconds": 1000
    },
    "network": {
      "enabled": true,
      "probeUrls": [
        "https://cdn.winget.microsoft.com/cache/source.msix"
      ],
      "timeoutSeconds": 8
    },
    "compute": {
      "enabled": true,
      "processNames": [
        "vasp",
        "vasp_std",
        "vasp_gam",
        "vasp_ncl",
        "lammps",
        "lmp",
        "g16",
        "g09",
        "orca",
        "cp2k",
        "pw.x",
        "cp.x"
      ]
    },
    "transfer": {
      "enabled": true,
      "blockResidentSyncClients": false,
      "processNames": [
        "robocopy",
        "xcopy",
        "teracopy",
        "fastcopy",
        "rclone",
        "7z",
        "7zfm",
        "winscp",
        "filezilla",
        "syncthing",
        "dropbox",
        "onedrive",
        "rsync",
        "freefilesync"
      ]
    },
    "conflicts": {
      "enabled": true,
      "wuauservRequiresActiveInstall": true,
      "msiserverRequiresActiveInstall": true,
      "processNames": [
        "msiexec",
        "trustedinstaller",
        "tiworker",
        "wuauclt",
        "mousocoreworker",
        "usoshared",
        "officec2rclient",
        "setup",
        "installshield",
        "isbew64"
      ],
      "serviceNames": [
        "msiserver",
        "wuauserv"
      ],
      "detectWingetCommandLine": true
    }
  },
  "winget": {
    "sources": [
      "winget"
    ],
    "excludedSources": [],
    "discoveryTimeoutSeconds": 180,
    "packageTimeoutMinutes": 45,
    "onlyUserScope": true,
    "skipUnknownScope": true,
    "skipUnsafeInstaller": true,
    "allowOutputOnlyVerification": false,
    "acceptStaleArpIds": [],
    "staleArpReviewThreshold": 2,
    "allowedSilentInstallerTypes": [
      "msi",
      "wix",
      "burn",
      "inno",
      "nullsoft",
      "nsis",
      "msix",
      "msixbundle",
      "appx",
      "portable"
    ],
    "includeIds": [],
    "excludeIds": [
      "Microsoft.VCRedist.*",
      "Microsoft.DotNet.*",
      "Microsoft.WindowsAppRuntime.*",
      "Microsoft.EdgeWebView2Runtime",
      "Microsoft.EdgeUpdate",
      "Microsoft.WindowsUpdate.*",
      "*Driver*",
      "*Firmware*"
    ],
    "excludeNamePatterns": [
      "(?i)\\b(driver|firmware|redistributable|system component|webview2 runtime)\\b"
    ],
    "allowUntrustedPath": false,
    "trustedPaths": []
  },
  "schedule": {
    "maxFullRunsPerDay": 1,
    "maxPackagesPerRun": 0,
    "window": {
      "enabled": false,
      "start": "22:00",
      "end": "07:00",
      "days": [1, 2, 3, 4, 5, 6, 0]
    },
    "retry": {
      "baseDelayMinutes": 180,
      "maxDelayMinutes": 1440,
      "maxAttemptsPerDay": 3,
      "discoveryFailureDelayMinutes": 30
    }
  },
  "interruption": {
    "pollIntervalMilliseconds": 1000,
    "safeCancelPackageIds": []
  },
  "logging": {
    "maxFileBytes": 2097152,
    "maxFiles": 5
  },
  "history": {
    "maxEntries": 1000
  },
  "elevation": {
    "enabled": false
  },
  "install": {
    "commandDirectory": "",
    "stopWaitSeconds": 45
  }
}
'@

function Get-SUDefaultConfig {
    return ($script:SUDefaultConfigJson | ConvertFrom-Json)
}

function Merge-SUObjectDefaults {
    param(
        [Parameter(Mandatory = $true)][object]$Defaults,
        [Parameter(Mandatory = $true)][object]$Actual
    )

    foreach ($property in $Defaults.PSObject.Properties) {
        $actualProperty = $Actual.PSObject.Properties[$property.Name]
        if ($null -eq $actualProperty) {
            $Actual | Add-Member -NotePropertyName $property.Name -NotePropertyValue $property.Value
        }
        elseif ($property.Value -is [pscustomobject] -and $actualProperty.Value -is [pscustomobject]) {
            [void](Merge-SUObjectDefaults -Defaults $property.Value -Actual $actualProperty.Value)
        }
    }
    return $Actual
}

function Test-SUConfigObjectValue {
    param([object]$Value)
    return ($null -ne $Value -and $Value.GetType().FullName -eq 'System.Management.Automation.PSCustomObject')
}

function Test-SUConfigIntegerValue {
    param([object]$Value)
    if ($null -eq $Value -or $Value -is [bool]) { return $false }
    return ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [sbyte] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64])
}

function Test-SUConfigNumberValue {
    param([object]$Value)
    if ($null -eq $Value -or $Value -is [bool]) { return $false }
    if ($Value -is [double] -or $Value -is [single]) {
        $number = [double]$Value
        if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { return $false }
    }
    return ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal] -or $Value -is [single] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [sbyte] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64])
}

function Get-SUConfigFieldProperty {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object -or $Object.GetType().FullName -ne 'System.Management.Automation.PSCustomObject') { return $null }
    return $Object.PSObject.Properties[$Name]
}

function Test-SUConfigBooleanField {
    param(
        [object]$Object,
        [string]$Name,
        [string]$Path,
        [System.Collections.Generic.List[string]]$Errors
    )
    $prop = Get-SUConfigFieldProperty -Object $Object -Name $Name
    if ($null -eq $prop -or -not ($prop.Value -is [bool])) {
        [void]$Errors.Add("$Path has an invalid value or data type (expected a boolean)")
    }
}

function Test-SUConfigStringField {
    param(
        [object]$Object,
        [string]$Name,
        [string]$Path,
        [System.Collections.Generic.List[string]]$Errors
    )
    $prop = Get-SUConfigFieldProperty -Object $Object -Name $Name
    if ($null -eq $prop -or -not ($prop.Value -is [string])) {
        [void]$Errors.Add("$Path has an invalid value or data type (expected a string)")
    }
}

function Test-SUConfigIntegerField {
    param(
        [object]$Object,
        [string]$Name,
        [string]$Path,
        [long]$Minimum = [long]::MinValue,
        [long]$Maximum = [long]::MaxValue,
        [System.Collections.Generic.List[string]]$Errors
    )
    $prop = Get-SUConfigFieldProperty -Object $Object -Name $Name
    if ($null -eq $prop -or -not (Test-SUConfigIntegerValue -Value $prop.Value)) {
        [void]$Errors.Add("$Path has an invalid value or data type (expected an integer)")
        return
    }
    $number = [long]$prop.Value
    if ($number -lt $Minimum) {
        [void]$Errors.Add("$Path must be >= $Minimum")
        return
    }
    if ($number -gt $Maximum) {
        [void]$Errors.Add("$Path must be <= $Maximum")
    }
}

function Test-SUConfigNumberField {
    param(
        [object]$Object,
        [string]$Name,
        [string]$Path,
        [double]$Minimum = [double]::NegativeInfinity,
        [double]$Maximum = [double]::PositiveInfinity,
        [string]$RangeMessage = '',
        [System.Collections.Generic.List[string]]$Errors
    )
    $prop = Get-SUConfigFieldProperty -Object $Object -Name $Name
    if ($null -eq $prop -or -not (Test-SUConfigNumberValue -Value $prop.Value)) {
        if ($null -ne $prop -and (Test-SUNonFiniteNumber -Value $prop.Value)) {
            [void]$Errors.Add("$Path must be a finite number")
        }
        else {
            [void]$Errors.Add("$Path has an invalid value or data type (expected a number)")
        }
        return
    }
    $number = [double]$prop.Value
    if ($number -lt $Minimum) {
        if ([string]::IsNullOrEmpty($RangeMessage) -or $Maximum -eq [double]::PositiveInfinity) {
            if ($Minimum -eq [double]::NegativeInfinity) { [void]$Errors.Add("$Path is out of range") }
            else { [void]$Errors.Add("$Path must be >= $Minimum") }
        }
        else { [void]$Errors.Add($RangeMessage) }
        return
    }
    if ($number -gt $Maximum) {
        if ([string]::IsNullOrEmpty($RangeMessage)) { [void]$Errors.Add("$Path must be <= $Maximum") }
        else { [void]$Errors.Add($RangeMessage) }
    }
}

function Test-SUConfigStringArrayField {
    param(
        [object]$Object,
        [string]$Name,
        [string]$Path,
        [System.Collections.Generic.List[string]]$Errors,
        [switch]$NonEmpty,
        [switch]$NonBlank,
        [switch]$Patterns,
        [switch]$Wildcards,
        [switch]$Urls,
        [switch]$SafeSourceNames,
        [switch]$AbsolutePaths
    )
    $prop = Get-SUConfigFieldProperty -Object $Object -Name $Name
    if ($null -eq $prop -or -not ($prop.Value -is [System.Collections.IList]) -or $prop.Value -is [string]) {
        [void]$Errors.Add("$Path has an invalid value or data type (expected an array of strings)")
        return
    }
    $items = $prop.Value
    if ($NonEmpty -and $items.Count -eq 0) {
        [void]$Errors.Add("$Path must contain at least one entry")
        return
    }
    for ($index = 0; $index -lt $items.Count; $index++) {
        $item = $items[$index]
        if (-not ($item -is [string])) {
            [void]$Errors.Add("${Path}[$index] has an invalid value or data type (expected a string)")
            continue
        }
        $text = [string]$item
        if (($NonBlank -or $Patterns) -and [string]::IsNullOrWhiteSpace($text)) {
            [void]$Errors.Add("${Path}[$index] must not be empty")
            continue
        }
        if ($SafeSourceNames) {
            $trimmedSource = $text.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmedSource)) {
                [void]$Errors.Add("${Path}[$index] must not be empty")
                continue
            }
            if ($trimmedSource.StartsWith('-') -or ($trimmedSource -match '[\s\x00-\x1F\x7F"]')) {
                [void]$Errors.Add("${Path}[$index] contains unsafe source name characters or starts with '-'")
                continue
            }
        }
        if ($AbsolutePaths) {
            $isRooted = $false
            if (-not [string]::IsNullOrWhiteSpace($text) -and ($text -notmatch '[\x00-\x1F\x7F"]')) {
                $isRooted = [IO.Path]::IsPathRooted($text)
            }
            if (-not $isRooted) {
                [void]$Errors.Add("${Path}[$index] must be an absolute file path")
                continue
            }
        }
        if ($Wildcards) {
            try {
                $wildcard = [System.Management.Automation.WildcardPattern]::new($text)
                [void]$wildcard.IsMatch('')
            }
            catch {
                [void]$Errors.Add("${Path}[$index] is not a valid wildcard pattern")
            }
        }
        if ($Patterns) {
            try {
                $null = [System.Text.RegularExpressions.Regex]::new($text)
            }
            catch {
                [void]$Errors.Add("${Path}[$index] is not a valid regular expression")
                continue
            }
        }
        if ($Urls) {
            $uri = $null
            $valid = (-not [string]::IsNullOrWhiteSpace($text)) -and [Uri]::TryCreate($text, [UriKind]::Absolute, [ref]$uri) -and ($uri.Scheme -eq 'http' -or $uri.Scheme -eq 'https')
            if (-not $valid) {
                [void]$Errors.Add("${Path}[$index] must be an absolute http or https URL")
            }
        }
    }
}

function Test-SUConfigWindowTime {
    param([object]$Value)
    if (-not ($Value -is [string])) { return $false }
    $text = [string]$Value
    if ($text -notmatch '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$') { return $false }
    return $true
}

function Test-SUConfig {
    param([Parameter(Mandatory = $true)][object]$Config)

    if (-not (Test-SUConfigObjectValue -Value $Config)) {
        throw 'Invalid configuration: configuration root must be a JSON object'
    }
    $errors = New-Object 'System.Collections.Generic.List[string]'

    $schemaProp = Get-SUConfigFieldProperty -Object $Config -Name 'schemaVersion'
    if ($null -eq $schemaProp -or -not (Test-SUConfigIntegerValue -Value $schemaProp.Value)) {
        [void]$errors.Add('schemaVersion has an invalid value or data type (expected integer 1)')
    }
    elseif ([long]$schemaProp.Value -ne 1) {
        [void]$errors.Add('schemaVersion must be 1')
    }

    $monitor = $null
    $monitorProp = Get-SUConfigFieldProperty -Object $Config -Name 'monitor'
    if ($null -eq $monitorProp -or -not (Test-SUConfigObjectValue -Value $monitorProp.Value)) {
        [void]$errors.Add('monitor has an invalid value or data type (expected an object)')
    }
    else {
        $monitor = $monitorProp.Value
        Test-SUConfigIntegerField -Object $monitor -Name 'intervalSeconds' -Path 'monitor.intervalSeconds' -Minimum 1 -Errors $errors
        Test-SUConfigNumberField -Object $monitor -Name 'idleThresholdMinutes' -Path 'monitor.idleThresholdMinutes' -Minimum 0 -Errors $errors
        Test-SUConfigIntegerField -Object $monitor -Name 'startupDelaySeconds' -Path 'monitor.startupDelaySeconds' -Minimum 0 -Errors $errors
        Test-SUConfigIntegerField -Object $monitor -Name 'taskRepeatMinutes' -Path 'monitor.taskRepeatMinutes' -Minimum 1 -Errors $errors
        Test-SUConfigIntegerField -Object $monitor -Name 'maintenanceLockWaitSeconds' -Path 'monitor.maintenanceLockWaitSeconds' -Minimum 0 -Errors $errors
        Test-SUConfigNumberField -Object $monitor -Name 'maxDeferralHours' -Path 'monitor.maxDeferralHours' -Minimum 0 -Errors $errors
        Test-SUConfigNumberField -Object $monitor -Name 'suspendMaxHours' -Path 'monitor.suspendMaxHours' -Minimum 0 -Errors $errors
    }

    $safetyProp = Get-SUConfigFieldProperty -Object $Config -Name 'safety'
    if ($null -eq $safetyProp -or -not (Test-SUConfigObjectValue -Value $safetyProp.Value)) {
        [void]$errors.Add('safety has an invalid value or data type (expected an object)')
    }
    else {
        $safety = $safetyProp.Value
        Test-SUConfigBooleanField -Object $safety -Name 'requireAcPower' -Path 'safety.requireAcPower' -Errors $errors
        Test-SUConfigBooleanField -Object $safety -Name 'requireIdle' -Path 'safety.requireIdle' -Errors $errors

        $cpuProp = Get-SUConfigFieldProperty -Object $safety -Name 'cpu'
        if ($null -eq $cpuProp -or -not (Test-SUConfigObjectValue -Value $cpuProp.Value)) {
            [void]$errors.Add('safety.cpu has an invalid value or data type (expected an object)')
        }
        else {
            $cpu = $cpuProp.Value
            Test-SUConfigBooleanField -Object $cpu -Name 'enabled' -Path 'safety.cpu.enabled' -Errors $errors
            Test-SUConfigNumberField -Object $cpu -Name 'thresholdPercent' -Path 'safety.cpu.thresholdPercent' -Minimum 0 -Maximum 100 -RangeMessage 'safety.cpu.thresholdPercent must be within 0..100' -Errors $errors
            Test-SUConfigIntegerField -Object $cpu -Name 'sampleCount' -Path 'safety.cpu.sampleCount' -Minimum 1 -Errors $errors
            Test-SUConfigIntegerField -Object $cpu -Name 'sampleIntervalMilliseconds' -Path 'safety.cpu.sampleIntervalMilliseconds' -Minimum 10 -Errors $errors
        }

        $memoryProp = Get-SUConfigFieldProperty -Object $safety -Name 'memory'
        if ($null -eq $memoryProp -or -not (Test-SUConfigObjectValue -Value $memoryProp.Value)) {
            [void]$errors.Add('safety.memory has an invalid value or data type (expected an object)')
        }
        else {
            $memory = $memoryProp.Value
            Test-SUConfigBooleanField -Object $memory -Name 'enabled' -Path 'safety.memory.enabled' -Errors $errors
            Test-SUConfigNumberField -Object $memory -Name 'minimumAvailableMB' -Path 'safety.memory.minimumAvailableMB' -Minimum 0 -Errors $errors
        }

        $diskProp = Get-SUConfigFieldProperty -Object $safety -Name 'disk'
        if ($null -eq $diskProp -or -not (Test-SUConfigObjectValue -Value $diskProp.Value)) {
            [void]$errors.Add('safety.disk has an invalid value or data type (expected an object)')
        }
        else {
            $disk = $diskProp.Value
            Test-SUConfigBooleanField -Object $disk -Name 'enabled' -Path 'safety.disk.enabled' -Errors $errors
            Test-SUConfigNumberField -Object $disk -Name 'thresholdPercent' -Path 'safety.disk.thresholdPercent' -Minimum 0 -Maximum 100 -RangeMessage 'safety.disk.thresholdPercent must be within 0..100' -Errors $errors
            Test-SUConfigIntegerField -Object $disk -Name 'sampleCount' -Path 'safety.disk.sampleCount' -Minimum 1 -Errors $errors
            Test-SUConfigIntegerField -Object $disk -Name 'sampleIntervalMilliseconds' -Path 'safety.disk.sampleIntervalMilliseconds' -Minimum 10 -Errors $errors
        }

        $networkProp = Get-SUConfigFieldProperty -Object $safety -Name 'network'
        if ($null -eq $networkProp -or -not (Test-SUConfigObjectValue -Value $networkProp.Value)) {
            [void]$errors.Add('safety.network has an invalid value or data type (expected an object)')
        }
        else {
            $network = $networkProp.Value
            $networkEnabledProp = Get-SUConfigFieldProperty -Object $network -Name 'enabled'
            $networkEnabled = ($null -ne $networkEnabledProp -and $networkEnabledProp.Value -is [bool] -and [bool]$networkEnabledProp.Value)
            Test-SUConfigBooleanField -Object $network -Name 'enabled' -Path 'safety.network.enabled' -Errors $errors
            if ($networkEnabled) {
                Test-SUConfigStringArrayField -Object $network -Name 'probeUrls' -Path 'safety.network.probeUrls' -Errors $errors -NonEmpty -Urls
            }
            else {
                Test-SUConfigStringArrayField -Object $network -Name 'probeUrls' -Path 'safety.network.probeUrls' -Errors $errors -Urls
            }
            Test-SUConfigNumberField -Object $network -Name 'timeoutSeconds' -Path 'safety.network.timeoutSeconds' -Minimum 1 -Errors $errors
        }

        $computeProp = Get-SUConfigFieldProperty -Object $safety -Name 'compute'
        if ($null -eq $computeProp -or -not (Test-SUConfigObjectValue -Value $computeProp.Value)) {
            [void]$errors.Add('safety.compute has an invalid value or data type (expected an object)')
        }
        else {
            $compute = $computeProp.Value
            $computeEnabledProp = Get-SUConfigFieldProperty -Object $compute -Name 'enabled'
            $computeEnabled = ($null -ne $computeEnabledProp -and $computeEnabledProp.Value -is [bool] -and [bool]$computeEnabledProp.Value)
            Test-SUConfigBooleanField -Object $compute -Name 'enabled' -Path 'safety.compute.enabled' -Errors $errors
            if ($computeEnabled) {
                Test-SUConfigStringArrayField -Object $compute -Name 'processNames' -Path 'safety.compute.processNames' -Errors $errors -NonEmpty -NonBlank
            }
            else {
                Test-SUConfigStringArrayField -Object $compute -Name 'processNames' -Path 'safety.compute.processNames' -Errors $errors -NonBlank
            }
        }

        $transferProp = Get-SUConfigFieldProperty -Object $safety -Name 'transfer'
        if ($null -eq $transferProp -or -not (Test-SUConfigObjectValue -Value $transferProp.Value)) {
            [void]$errors.Add('safety.transfer has an invalid value or data type (expected an object)')
        }
        else {
            $transfer = $transferProp.Value
            $transferEnabledProp = Get-SUConfigFieldProperty -Object $transfer -Name 'enabled'
            $transferEnabled = ($null -ne $transferEnabledProp -and $transferEnabledProp.Value -is [bool] -and [bool]$transferEnabledProp.Value)
            Test-SUConfigBooleanField -Object $transfer -Name 'enabled' -Path 'safety.transfer.enabled' -Errors $errors
            Test-SUConfigBooleanField -Object $transfer -Name 'blockResidentSyncClients' -Path 'safety.transfer.blockResidentSyncClients' -Errors $errors
            if ($transferEnabled) {
                Test-SUConfigStringArrayField -Object $transfer -Name 'processNames' -Path 'safety.transfer.processNames' -Errors $errors -NonEmpty -NonBlank
            }
            else {
                Test-SUConfigStringArrayField -Object $transfer -Name 'processNames' -Path 'safety.transfer.processNames' -Errors $errors -NonBlank
            }
        }

        $conflictsProp = Get-SUConfigFieldProperty -Object $safety -Name 'conflicts'
        if ($null -eq $conflictsProp -or -not (Test-SUConfigObjectValue -Value $conflictsProp.Value)) {
            [void]$errors.Add('safety.conflicts has an invalid value or data type (expected an object)')
        }
        else {
            $conflicts = $conflictsProp.Value
            $conflictsEnabledProp = Get-SUConfigFieldProperty -Object $conflicts -Name 'enabled'
            $conflictsEnabled = ($null -ne $conflictsEnabledProp -and $conflictsEnabledProp.Value -is [bool] -and [bool]$conflictsEnabledProp.Value)
            Test-SUConfigBooleanField -Object $conflicts -Name 'enabled' -Path 'safety.conflicts.enabled' -Errors $errors
            if ($conflictsEnabled) {
                Test-SUConfigStringArrayField -Object $conflicts -Name 'processNames' -Path 'safety.conflicts.processNames' -Errors $errors -NonEmpty -NonBlank
            }
            else {
                Test-SUConfigStringArrayField -Object $conflicts -Name 'processNames' -Path 'safety.conflicts.processNames' -Errors $errors -NonBlank
            }
            Test-SUConfigStringArrayField -Object $conflicts -Name 'serviceNames' -Path 'safety.conflicts.serviceNames' -Errors $errors -NonBlank
            Test-SUConfigBooleanField -Object $conflicts -Name 'wuauservRequiresActiveInstall' -Path 'safety.conflicts.wuauservRequiresActiveInstall' -Errors $errors
            Test-SUConfigBooleanField -Object $conflicts -Name 'msiserverRequiresActiveInstall' -Path 'safety.conflicts.msiserverRequiresActiveInstall' -Errors $errors
            Test-SUConfigBooleanField -Object $conflicts -Name 'detectWingetCommandLine' -Path 'safety.conflicts.detectWingetCommandLine' -Errors $errors
        }
    }

    $wingetProp = Get-SUConfigFieldProperty -Object $Config -Name 'winget'
    if ($null -eq $wingetProp -or -not (Test-SUConfigObjectValue -Value $wingetProp.Value)) {
        [void]$errors.Add('winget has an invalid value or data type (expected an object)')
    }
    else {
        $winget = $wingetProp.Value
        Test-SUConfigStringArrayField -Object $winget -Name 'sources' -Path 'winget.sources' -Errors $errors -NonEmpty -NonBlank -SafeSourceNames
        Test-SUConfigStringArrayField -Object $winget -Name 'excludedSources' -Path 'winget.excludedSources' -Errors $errors -NonBlank -SafeSourceNames
        Test-SUConfigIntegerField -Object $winget -Name 'discoveryTimeoutSeconds' -Path 'winget.discoveryTimeoutSeconds' -Minimum 5 -Errors $errors
        Test-SUConfigNumberField -Object $winget -Name 'packageTimeoutMinutes' -Path 'winget.packageTimeoutMinutes' -Minimum 1 -Errors $errors
        Test-SUConfigBooleanField -Object $winget -Name 'onlyUserScope' -Path 'winget.onlyUserScope' -Errors $errors
        Test-SUConfigBooleanField -Object $winget -Name 'skipUnknownScope' -Path 'winget.skipUnknownScope' -Errors $errors
        Test-SUConfigBooleanField -Object $winget -Name 'skipUnsafeInstaller' -Path 'winget.skipUnsafeInstaller' -Errors $errors
        Test-SUConfigBooleanField -Object $winget -Name 'allowOutputOnlyVerification' -Path 'winget.allowOutputOnlyVerification' -Errors $errors
        Test-SUConfigStringArrayField -Object $winget -Name 'acceptStaleArpIds' -Path 'winget.acceptStaleArpIds' -Errors $errors -NonBlank
        Test-SUConfigIntegerField -Object $winget -Name 'staleArpReviewThreshold' -Path 'winget.staleArpReviewThreshold' -Minimum 1 -Maximum 100 -Errors $errors
        Test-SUConfigBooleanField -Object $winget -Name 'allowUntrustedPath' -Path 'winget.allowUntrustedPath' -Errors $errors
        Test-SUConfigStringArrayField -Object $winget -Name 'trustedPaths' -Path 'winget.trustedPaths' -Errors $errors -NonBlank -AbsolutePaths
        Test-SUConfigStringArrayField -Object $winget -Name 'allowedSilentInstallerTypes' -Path 'winget.allowedSilentInstallerTypes' -Errors $errors -NonEmpty -NonBlank
        Test-SUConfigStringArrayField -Object $winget -Name 'includeIds' -Path 'winget.includeIds' -Errors $errors -NonBlank -Wildcards
        Test-SUConfigStringArrayField -Object $winget -Name 'excludeIds' -Path 'winget.excludeIds' -Errors $errors -NonBlank -Wildcards
        Test-SUConfigStringArrayField -Object $winget -Name 'excludeNamePatterns' -Path 'winget.excludeNamePatterns' -Errors $errors -Patterns
    }

    $scheduleProp = Get-SUConfigFieldProperty -Object $Config -Name 'schedule'
    if ($null -eq $scheduleProp -or -not (Test-SUConfigObjectValue -Value $scheduleProp.Value)) {
        [void]$errors.Add('schedule has an invalid value or data type (expected an object)')
    }
    else {
        $schedule = $scheduleProp.Value
        $fullRunsProp = Get-SUConfigFieldProperty -Object $schedule -Name 'maxFullRunsPerDay'
        if ($null -eq $fullRunsProp -or -not (Test-SUConfigIntegerValue -Value $fullRunsProp.Value)) {
            [void]$errors.Add('schedule.maxFullRunsPerDay has an invalid value or data type (expected an integer)')
        }
        elseif ([long]$fullRunsProp.Value -ne 1) {
            [void]$errors.Add('schedule.maxFullRunsPerDay must be 1')
        }
        Test-SUConfigIntegerField -Object $schedule -Name 'maxPackagesPerRun' -Path 'schedule.maxPackagesPerRun' -Minimum 0 -Errors $errors

        $windowProp = Get-SUConfigFieldProperty -Object $schedule -Name 'window'
        if ($null -eq $windowProp -or -not (Test-SUConfigObjectValue -Value $windowProp.Value)) {
            [void]$errors.Add('schedule.window has an invalid value or data type (expected an object)')
        }
        else {
            $window = $windowProp.Value
            Test-SUConfigBooleanField -Object $window -Name 'enabled' -Path 'schedule.window.enabled' -Errors $errors
            $startProp = Get-SUConfigFieldProperty -Object $window -Name 'start'
            $endProp = Get-SUConfigFieldProperty -Object $window -Name 'end'
            $startValid = ($null -ne $startProp -and (Test-SUConfigWindowTime -Value $startProp.Value))
            $endValid = ($null -ne $endProp -and (Test-SUConfigWindowTime -Value $endProp.Value))
            if (-not $startValid) { [void]$errors.Add('schedule.window.start has an invalid value or data type (expected HH:mm time string)') }
            if (-not $endValid) { [void]$errors.Add('schedule.window.end has an invalid value or data type (expected HH:mm time string)') }
            if ($startValid -and $endValid -and [string]$startProp.Value -eq [string]$endProp.Value) {
                [void]$errors.Add('schedule.window.start and end must not be equal')
            }
            $daysProp = Get-SUConfigFieldProperty -Object $window -Name 'days'
            if ($null -eq $daysProp -or -not ($daysProp.Value -is [System.Collections.IList]) -or $daysProp.Value -is [string]) {
                [void]$errors.Add('schedule.window.days has an invalid value or data type (expected an array of weekdays)')
            }
            else {
                $days = $daysProp.Value
                if ($days.Count -eq 0) {
                    [void]$errors.Add('schedule.window.days must contain at least one weekday')
                }
                $seenDays = @{}
                for ($index = 0; $index -lt $days.Count; $index++) {
                    $dayValue = $days[$index]
                    if (-not (Test-SUConfigIntegerValue -Value $dayValue)) {
                        [void]$errors.Add("schedule.window.days[$index] has an invalid value or data type (expected an integer)")
                        continue
                    }
                    $dayNumber = [int]$dayValue
                    if ($dayNumber -lt 0 -or $dayNumber -gt 6) {
                        [void]$errors.Add("schedule.window.days[$index] must be within 0..6")
                        continue
                    }
                    if ($seenDays.ContainsKey($dayNumber)) {
                        [void]$errors.Add("schedule.window.days[$index] is duplicated")
                        continue
                    }
                    $seenDays[$dayNumber] = $true
                }
            }
        }

        $retryProp = Get-SUConfigFieldProperty -Object $schedule -Name 'retry'
        if ($null -eq $retryProp -or -not (Test-SUConfigObjectValue -Value $retryProp.Value)) {
            [void]$errors.Add('schedule.retry has an invalid value or data type (expected an object)')
        }
        else {
            $retry = $retryProp.Value
            Test-SUConfigNumberField -Object $retry -Name 'baseDelayMinutes' -Path 'schedule.retry.baseDelayMinutes' -Minimum 0 -Errors $errors
            Test-SUConfigNumberField -Object $retry -Name 'maxDelayMinutes' -Path 'schedule.retry.maxDelayMinutes' -Minimum 0 -Errors $errors
            Test-SUConfigIntegerField -Object $retry -Name 'maxAttemptsPerDay' -Path 'schedule.retry.maxAttemptsPerDay' -Minimum 1 -Errors $errors
            Test-SUConfigNumberField -Object $retry -Name 'discoveryFailureDelayMinutes' -Path 'schedule.retry.discoveryFailureDelayMinutes' -Minimum 0 -Errors $errors
            $baseProp = Get-SUConfigFieldProperty -Object $retry -Name 'baseDelayMinutes'
            $maxProp = Get-SUConfigFieldProperty -Object $retry -Name 'maxDelayMinutes'
            if ($null -ne $baseProp -and $null -ne $maxProp -and (Test-SUConfigNumberValue -Value $baseProp.Value) -and (Test-SUConfigNumberValue -Value $maxProp.Value) -and [double]$maxProp.Value -lt [double]$baseProp.Value) {
                [void]$errors.Add('schedule.retry.maxDelayMinutes must be >= schedule.retry.baseDelayMinutes')
            }
        }
    }

    $interruptionProp = Get-SUConfigFieldProperty -Object $Config -Name 'interruption'
    if ($null -eq $interruptionProp -or -not (Test-SUConfigObjectValue -Value $interruptionProp.Value)) {
        [void]$errors.Add('interruption has an invalid value or data type (expected an object)')
    }
    else {
        $interruption = $interruptionProp.Value
        Test-SUConfigIntegerField -Object $interruption -Name 'pollIntervalMilliseconds' -Path 'interruption.pollIntervalMilliseconds' -Minimum 100 -Errors $errors
        Test-SUConfigStringArrayField -Object $interruption -Name 'safeCancelPackageIds' -Path 'interruption.safeCancelPackageIds' -Errors $errors -NonBlank
    }

    $loggingProp = Get-SUConfigFieldProperty -Object $Config -Name 'logging'
    if ($null -eq $loggingProp -or -not (Test-SUConfigObjectValue -Value $loggingProp.Value)) {
        [void]$errors.Add('logging has an invalid value or data type (expected an object)')
    }
    else {
        $logging = $loggingProp.Value
        Test-SUConfigIntegerField -Object $logging -Name 'maxFileBytes' -Path 'logging.maxFileBytes' -Minimum 1024 -Maximum 67108864 -Errors $errors
        Test-SUConfigIntegerField -Object $logging -Name 'maxFiles' -Path 'logging.maxFiles' -Minimum 1 -Maximum 100 -Errors $errors
    }

    $historyProp = Get-SUConfigFieldProperty -Object $Config -Name 'history'
    if ($null -eq $historyProp -or -not (Test-SUConfigObjectValue -Value $historyProp.Value)) {
        [void]$errors.Add('history has an invalid value or data type (expected an object)')
    }
    else {
        $history = $historyProp.Value
        Test-SUConfigIntegerField -Object $history -Name 'maxEntries' -Path 'history.maxEntries' -Minimum 1 -Maximum 100000 -Errors $errors
    }

    $elevationProp = Get-SUConfigFieldProperty -Object $Config -Name 'elevation'
    if ($null -eq $elevationProp -or -not (Test-SUConfigObjectValue -Value $elevationProp.Value)) {
        [void]$errors.Add('elevation has an invalid value or data type (expected an object)')
    }
    else {
        $elevation = $elevationProp.Value
        Test-SUConfigBooleanField -Object $elevation -Name 'enabled' -Path 'elevation.enabled' -Errors $errors
    }

    $installProp = Get-SUConfigFieldProperty -Object $Config -Name 'install'
    if ($null -eq $installProp -or -not (Test-SUConfigObjectValue -Value $installProp.Value)) {
        [void]$errors.Add('install has an invalid value or data type (expected an object)')
    }
    else {
        $install = $installProp.Value
        Test-SUConfigStringField -Object $install -Name 'commandDirectory' -Path 'install.commandDirectory' -Errors $errors
        Test-SUConfigIntegerField -Object $install -Name 'stopWaitSeconds' -Path 'install.stopWaitSeconds' -Minimum 0 -Errors $errors
    }

    if ($errors.Count -gt 0) {
        throw ("Invalid configuration: " + ($errors -join '; '))
    }
}

function ConvertTo-SUWindowMinute {
    param([object]$Value)
    if (-not ($Value -is [string])) { return -1 }
    $text = [string]$Value
    if ($text -notmatch '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$') { return -1 }
    $parts = $text.Split(':')
    return ([int]$parts[0] * 60 + [int]$parts[1])
}

function Test-SUScheduleWindow {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [DateTime]$Time = (Get-Date)
    )

    $scheduleProp = Get-SUConfigFieldProperty -Object $Config -Name 'schedule'
    if ($null -eq $scheduleProp -or -not (Test-SUConfigObjectValue -Value $scheduleProp.Value)) { return $true }
    $windowProp = Get-SUConfigFieldProperty -Object $scheduleProp.Value -Name 'window'
    if ($null -eq $windowProp -or -not (Test-SUConfigObjectValue -Value $windowProp.Value)) { return $true }
    $window = $windowProp.Value
    $enabledProp = Get-SUConfigFieldProperty -Object $window -Name 'enabled'
    if ($null -eq $enabledProp -or -not ($enabledProp.Value -is [bool]) -or -not [bool]$enabledProp.Value) { return $true }

    $startProp = Get-SUConfigFieldProperty -Object $window -Name 'start'
    $endProp = Get-SUConfigFieldProperty -Object $window -Name 'end'
    $startMinutes = if ($null -ne $startProp) { ConvertTo-SUWindowMinute -Value $startProp.Value } else { -1 }
    $endMinutes = if ($null -ne $endProp) { ConvertTo-SUWindowMinute -Value $endProp.Value } else { -1 }
    if ($startMinutes -lt 0 -or $endMinutes -lt 0 -or $startMinutes -eq $endMinutes) { return $false }

    $daysProp = Get-SUConfigFieldProperty -Object $window -Name 'days'
    if ($null -eq $daysProp -or -not ($daysProp.Value -is [System.Collections.IList]) -or $daysProp.Value -is [string]) { return $false }
    $allowedDays = @{}
    foreach ($dayValue in @($daysProp.Value)) {
        if (-not (Test-SUConfigIntegerValue -Value $dayValue)) { continue }
        $dayNumber = [int]$dayValue
        if ($dayNumber -ge 0 -and $dayNumber -le 6) { $allowedDays[$dayNumber] = $true }
    }
    if ($allowedDays.Count -eq 0) { return $false }

    if ($Time.Kind -eq [DateTimeKind]::Utc) { $Time = $Time.ToLocalTime() }
    $minuteOfDay = $Time.Hour * 60 + $Time.Minute
    $today = [int]$Time.DayOfWeek
    if ($startMinutes -lt $endMinutes) {
        if ($minuteOfDay -lt $startMinutes -or $minuteOfDay -ge $endMinutes) { return $false }
        return $allowedDays.ContainsKey($today)
    }
    if ($minuteOfDay -ge $startMinutes) {
        return $allowedDays.ContainsKey($today)
    }
    if ($minuteOfDay -lt $endMinutes) {
        $startDay = ($today + 6) % 7
        return $allowedDays.ContainsKey($startDay)
    }
    return $false
}

function Read-SUConfig {
    $defaults = Get-SUDefaultConfig
    $path = Get-SUPath 'config'
    if (-not (Test-Path -LiteralPath $path)) {
        Test-SUConfig -Config $defaults
        return $defaults
    }

    try {
        $actual = Read-SUJsonFile -Path $path
        if ($actual -isnot [pscustomobject]) {
            throw 'configuration root must be a JSON object'
        }
        $merged = Merge-SUObjectDefaults -Defaults $defaults -Actual $actual
        Test-SUConfig -Config $merged
        return $merged
    }
    catch {
        $message = Get-SUText 'error.config_invalid' @($path, $_.Exception.Message)
        throw $message
    }
}

function Write-SUDefaultConfigIfMissing {
    $path = Get-SUPath 'config'
    if (-not (Test-Path -LiteralPath $path)) {
        Write-SUJsonAtomic -Path $path -Object (Get-SUDefaultConfig) -Depth 12
    }
}
