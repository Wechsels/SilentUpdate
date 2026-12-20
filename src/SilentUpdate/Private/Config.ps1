$script:SUDefaultConfigJson = @'
{
  "schemaVersion": 1,
  "monitor": {
    "intervalSeconds": 60,
    "idleThresholdMinutes": 30,
    "startupDelaySeconds": 5,
    "taskRepeatMinutes": 15,
    "maintenanceLockWaitSeconds": 5
  },
  "safety": {
    "requireAcPower": true,
    "requireIdle": true,
    "cpu": {
      "enabled": true,
      "thresholdPercent": 30,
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
    "excludedSources": [
      "msstore"
    ],
    "discoveryTimeoutSeconds": 180,
    "packageTimeoutMinutes": 45,
    "onlyUserScope": true,
    "skipUnknownScope": true,
    "skipUnsafeInstaller": true,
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
    ]
  },
  "schedule": {
    "maxFullRunsPerDay": 1,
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

function Test-SUConfig {
    param([Parameter(Mandatory = $true)][object]$Config)

    $errors = New-Object 'System.Collections.Generic.List[string]'
    if ([int]$Config.schemaVersion -ne 1) { $errors.Add('schemaVersion must be 1') }
    if ([int]$Config.monitor.intervalSeconds -lt 1) { $errors.Add('monitor.intervalSeconds must be >= 1') }
    if ([double]$Config.monitor.idleThresholdMinutes -lt 0) { $errors.Add('monitor.idleThresholdMinutes must be >= 0') }
    if ([int]$Config.monitor.maintenanceLockWaitSeconds -lt 0) { $errors.Add('monitor.maintenanceLockWaitSeconds must be >= 0') }
    if ([double]$Config.safety.cpu.thresholdPercent -lt 0 -or [double]$Config.safety.cpu.thresholdPercent -gt 100) { $errors.Add('safety.cpu.thresholdPercent must be within 0..100') }
    if ([int]$Config.safety.cpu.sampleCount -lt 1) { $errors.Add('safety.cpu.sampleCount must be >= 1') }
    if ([int]$Config.safety.cpu.sampleIntervalMilliseconds -lt 10) { $errors.Add('safety.cpu.sampleIntervalMilliseconds must be >= 10') }
    if ([double]$Config.safety.memory.minimumAvailableMB -lt 0) { $errors.Add('safety.memory.minimumAvailableMB must be >= 0') }
    if ([double]$Config.safety.disk.thresholdPercent -lt 0 -or [double]$Config.safety.disk.thresholdPercent -gt 100) { $errors.Add('safety.disk.thresholdPercent must be within 0..100') }
    if ([int]$Config.safety.disk.sampleCount -lt 1) { $errors.Add('safety.disk.sampleCount must be >= 1') }
    if ([int]$Config.safety.disk.sampleIntervalMilliseconds -lt 10) { $errors.Add('safety.disk.sampleIntervalMilliseconds must be >= 10') }
    if ([int]$Config.winget.discoveryTimeoutSeconds -lt 5) { $errors.Add('winget.discoveryTimeoutSeconds must be >= 5') }
    if ([double]$Config.winget.packageTimeoutMinutes -lt 1) { $errors.Add('winget.packageTimeoutMinutes must be >= 1') }
    if ([int]$Config.schedule.maxFullRunsPerDay -ne 1) { $errors.Add('schedule.maxFullRunsPerDay must be 1') }
    if ([int]$Config.schedule.retry.maxAttemptsPerDay -lt 1) { $errors.Add('schedule.retry.maxAttemptsPerDay must be >= 1') }
    if ([int]$Config.interruption.pollIntervalMilliseconds -lt 100) { $errors.Add('interruption.pollIntervalMilliseconds must be >= 100') }
    if ([long]$Config.logging.maxFileBytes -lt 1024) { $errors.Add('logging.maxFileBytes must be >= 1024') }
    if ([int]$Config.logging.maxFiles -lt 1) { $errors.Add('logging.maxFiles must be >= 1') }
    if ([int]$Config.history.maxEntries -lt 1) { $errors.Add('history.maxEntries must be >= 1') }
    if ($errors.Count -gt 0) {
        throw ("Invalid configuration: " + ($errors -join '; '))
    }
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
