$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.ServiceProcess -ErrorAction SilentlyContinue

$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force
$script:Module = Get-Module SilentUpdate

$tempBase = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateMonitorTests-" + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempBase -Force)
$script:RootCounter = 0
$script:Passed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Invoke-MonitorTest {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
    }
    catch {
        throw ("[FAIL] " + $Name + " :: " + $_.Exception.Message)
    }
    $script:Passed++
    Write-Host ("[PASS] " + $Name)
}

function New-MonitorRoot {
    param([string]$Name = 'case')
    $script:RootCounter++
    $root = Join-Path $tempBase ("{0:D2}-{1}" -f $script:RootCounter, $Name)
    [void](New-Item -ItemType Directory -Path $root -Force)
    Copy-Item -LiteralPath (Join-Path $projectRoot 'resources') -Destination (Join-Path $root 'resources') -Recurse -Force
    Initialize-SUEnvironment -RootPath $root
    Initialize-SUDirectories
    Write-SUDefaultConfigIfMissing
    Initialize-SUStateFileIfMissing
    Initialize-SUControlIfMissing
    Initialize-SUHistoryFileIfMissing
    return $root
}

function Get-ModuleFunctionBody {
    param([string]$Name)
    return (& $script:Module { param($n) (Get-Item ("function:" + $n)).ScriptBlock } $Name)
}

function Set-ModuleFunction {
    param([string]$Name, [scriptblock]$Body)
    & $script:Module { param($n, $b) Set-Item -Path ("function:" + $n) -Value $b } $Name $Body
}

function Set-ModuleScriptFunction {
    param([string]$Name, [scriptblock]$Body, [bool]$Exists)
    if ($Exists) {
        & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } $Name $Body
    }
    else {
        & $script:Module { param($n, $b) New-Item -Path ("function:script:" + $n) -Value $b -Force | Out-Null } $Name $Body
    }
}

function Remove-ModuleScriptFunction {
    param([string]$Name)
    & $script:Module { param($n)
        Remove-Item -Path ("function:" + $n) -Force -ErrorAction SilentlyContinue
        Remove-Item -Path ("function:script:" + $n) -Force -ErrorAction SilentlyContinue
    } $Name
}

function Test-ModuleScriptFunctionExists {
    param([string]$Name)
    $command = & $script:Module { param($n) Get-Command $n -CommandType Function -ErrorAction SilentlyContinue } $Name
    if ($null -eq $command) { return $false }
    return ($command.CommandType -eq 'Function' -and -not [string]::IsNullOrWhiteSpace([string]$command.ModuleName))
}

function New-BaselineSnapshot {
    return [pscustomobject]@{
        CapturedAtUtc      = Get-SUNowUtcString
        IdleSeconds        = 3600
        AcPowerOk          = $true
        CpuAveragePercent  = 5
        CpuSamples         = @(5, 5, 5)
        MemoryAvailableMB  = 8192
        DiskAveragePercent = 2
        DiskSamples        = @(2, 2, 2)
        NetworkOk          = $true
        ComputeProcesses   = @()
        TransferProcesses  = @()
        ConflictProcesses  = @()
        Errors             = @()
    }
}

function Get-MonitorLogText {
    param([string]$Root)
    $logs = Join-Path $Root 'logs'
    if (-not (Test-Path -LiteralPath $logs)) { return '' }
    $parts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($file in @(Get-ChildItem -LiteralPath $logs -Filter '*.log' -File -ErrorAction SilentlyContinue)) {
        try { $parts.Add([IO.File]::ReadAllText($file.FullName)) } catch { }
    }
    return ($parts.ToArray() -join "`n")
}

function Get-TextOccurrences {
    param([string]$Text, [string]$Needle)
    if ([string]::IsNullOrEmpty($Text) -or [string]::IsNullOrEmpty($Needle)) { return 0 }
    $count = 0
    $index = 0
    while ($true) {
        $found = $Text.IndexOf($Needle, $index, [StringComparison]::Ordinal)
        if ($found -lt 0) { break }
        $count++
        $index = $found + $Needle.Length
    }
    return $count
}

$originalSystemSnapshot = Get-ModuleFunctionBody 'Get-SUSystemSnapshot'
$originalConflictWinget = Get-ModuleFunctionBody 'Get-SUConflictSources'
$global:SUMonMockSnapshot = $null
$global:SUMonMockWinget = @()
$global:SUMonMockParents = @{}
$global:SUMonMockServices = @{}
$global:SUMonMockProcesses = @()

Set-ModuleFunction 'Get-SUSystemSnapshot' {
    param($Config, $RootPath)
    return $global:SUMonMockSnapshot
}

try {
    Invoke-MonitorTest 'H3 winget command-line classification ignores read-only listing commands' {
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'winget upgrade --include-unknown --source winget --accept-source-agreements --disable-interactivity --output-locale en-US')) 'Discovery listing must not be treated as a mutating upgrade.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine '"C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_1.0_x64__8wekyb3d8bbwe\winget.exe" upgrade --include-unknown --source winget')) 'Quoted read-only upgrade listing must not be mutating.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'winget upgrade')) 'Bare upgrade listing must not be mutating.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'winget list --upgrade-available')) 'list must not be mutating.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'winget show --id Vendor.App --exact')) 'show must not be mutating.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'winget source list')) 'source must not be mutating.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'winget search --query install')) 'search containing mutating words as values must not be mutating.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'winget export --output packages.json')) 'export must not be mutating.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'winget download --id Vendor.App')) 'download must not be mutating.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'winget pin list')) 'pin list must not be mutating.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine 'C:\Program Files\Install Tools\winget.exe upgrade --include-unknown')) 'Path text containing install must not turn a read-only command into a conflict.'
        Assert-True (-not (Test-SUWingetMutatingCommandLine -CommandLine '')) 'Empty command line must not be mutating.'
    }

    Invoke-MonitorTest 'H3 winget command-line classification detects real mutations' {
        Assert-True (Test-SUWingetMutatingCommandLine -CommandLine 'winget upgrade --id Vendor.Alpha --exact --version 2.0 --source winget --silent --accept-package-agreements --scope user') 'Upgrade with --id/--version must be mutating.'
        Assert-True (Test-SUWingetMutatingCommandLine -CommandLine 'winget upgrade --all --silent') 'Upgrade --all must be mutating.'
        Assert-True (Test-SUWingetMutatingCommandLine -CommandLine 'winget upgrade --name "Vendor App"') 'Upgrade --name must be mutating.'
        Assert-True (Test-SUWingetMutatingCommandLine -CommandLine 'winget upgrade --exact') 'Upgrade with --exact must be mutating.'
        Assert-True (Test-SUWingetMutatingCommandLine -CommandLine 'winget install --id Vendor.App -e --silent') 'install must be mutating.'
        Assert-True (Test-SUWingetMutatingCommandLine -CommandLine 'winget uninstall --id Vendor.App') 'uninstall must be mutating.'
        Assert-True (Test-SUWingetMutatingCommandLine -CommandLine 'winget remove --id Vendor.App') 'remove must be mutating.'
        Assert-True (Test-SUWingetMutatingCommandLine -CommandLine 'winget add --id Vendor.App --exact') 'add must be mutating.'
        Assert-True (Test-SUWingetMutatingCommandLine -CommandLine '"C:\Program Files\WindowsApps\winget.exe" upgrade --id Vendor.Alpha') 'Quoted mutating upgrade must be mutating.'
    }

    Invoke-MonitorTest 'H3 self command-line detection matches runtime root and monitor scripts' {
        Assert-True (Test-SUSilentUpdateSelfCommandLine -CommandLine 'powershell.exe -File "C:\CustomRoot\scripts\monitor.ps1"' -RootPaths @('C:\CustomRoot')) 'Monitor launched from the configured root must be recognized as self.'
        Assert-True (Test-SUSilentUpdateSelfCommandLine -CommandLine 'powershell.exe -File "C:\ProgramData\SilentUpdate\scripts\silentupdate.ps1" update' -RootPaths @('C:\ProgramData\SilentUpdate')) 'CLI launched from the default root must be recognized as self.'
        Assert-True (-not (Test-SUSilentUpdateSelfCommandLine -CommandLine 'powershell.exe -File "C:\OtherApp\monitor.ps1"' -RootPaths @('C:\CustomRoot'))) 'Unrelated monitor script must not be treated as self.'
        Assert-True (-not (Test-SUSilentUpdateSelfCommandLine -CommandLine '' -RootPaths @('C:\CustomRoot'))) 'Empty command line must not be self.'
    }

    Invoke-MonitorTest 'H3 conflict sources exclude read-only, own and list winget processes but keep external mutating ones' {
        $root = New-MonitorRoot 'winget-conflicts'
        $config = Read-SUConfig
        $config.safety.conflicts.processNames = @()
        $config.safety.conflicts.serviceNames = @()
        $config.safety.conflicts.detectWingetCommandLine = $true

        $global:SUMonMockWinget = @(
            [pscustomobject]@{ ProcessId = 101; ParentProcessId = 900; CommandLine = 'winget upgrade --include-unknown --source winget --accept-source-agreements --disable-interactivity' },
            [pscustomobject]@{ ProcessId = 102; ParentProcessId = 900; CommandLine = '"C:\Program Files\WindowsApps\winget.exe" install --id Vendor.External -e --silent' },
            [pscustomobject]@{ ProcessId = 103; ParentProcessId = 777; CommandLine = 'winget upgrade --id Vendor.Self --exact --version 2.0 --source winget --silent --accept-package-agreements' },
            [pscustomobject]@{ ProcessId = 104; ParentProcessId = 888; CommandLine = 'winget upgrade --id Vendor.External2 --exact --silent' },
            [pscustomobject]@{ ProcessId = 105; ParentProcessId = $PID; CommandLine = 'winget upgrade --id Vendor.Self2 --exact --silent' }
        )
        $global:SUMonMockParents = @{
            777 = [pscustomobject]@{ ProcessId = 777; ParentProcessId = 0; CommandLine = 'powershell.exe -NoProfile -File "C:\TestRoot\scripts\monitor.ps1"' }
            888 = [pscustomobject]@{ ProcessId = 888; ParentProcessId = 0; CommandLine = 'powershell.exe -NoProfile -File C:\OtherApp\start.ps1' }
        }

        $existsServices = Test-ModuleScriptFunctionExists 'Get-Service'
        $existsCim = Test-ModuleScriptFunctionExists 'Get-CimInstance'
        $existsProcess = Test-ModuleScriptFunctionExists 'Get-Process'
        $originalServices = $null; $originalCim = $null; $originalProcess = $null
        if ($existsServices) { $originalServices = & $script:Module { (Get-Item 'function:script:Get-Service').ScriptBlock } }
        if ($existsCim) { $originalCim = & $script:Module { (Get-Item 'function:script:Get-CimInstance').ScriptBlock } }
        if ($existsProcess) { $originalProcess = & $script:Module { (Get-Item 'function:script:Get-Process').ScriptBlock } }
        try {
            Set-ModuleScriptFunction 'Get-Service' { param($Name, $ErrorAction) return [pscustomobject]@{ Name = $Name; Status = 'Stopped' } } $existsServices
            Set-ModuleScriptFunction 'Get-Process' {
                param($Id, $ErrorAction)
                if ($PSBoundParameters.ContainsKey('Id')) { return $null }
                return @()
            } $existsProcess
            Set-ModuleScriptFunction 'Get-CimInstance' {
                param($ClassName, $Filter, $ErrorAction)
                if ($ClassName -eq 'Win32_Process') {
                    if ($Filter -match "Name='winget\.exe'") { return @($global:SUMonMockWinget) }
                    if ($Filter -match 'ProcessId=(\d+)') {
                        $pidValue = [int]$Matches[1]
                        if ($global:SUMonMockParents.ContainsKey($pidValue)) { return $global:SUMonMockParents[$pidValue] }
                        return $null
                    }
                }
                return @()
            } $existsCim

            $sources = @(Get-SUConflictSources -Config $config -RootPath 'C:\TestRoot')
            Assert-True ($sources -contains 'winget:102') 'External mutating install must be a conflict.'
            Assert-True ($sources -contains 'winget:104') 'External mutating upgrade must be a conflict.'
            Assert-True (-not ($sources -contains 'winget:101')) 'Read-only upgrade listing must not be a conflict.'
            Assert-True (-not ($sources -contains 'winget:103')) 'Own winget launched under the runtime root must be excluded.'
            Assert-True (-not ($sources -contains 'winget:105')) 'Own winget whose parent is the current process must be excluded.'
        }
        finally {
            if ($existsServices) { Set-ModuleScriptFunction 'Get-Service' $originalServices $true } else { Remove-ModuleScriptFunction 'Get-Service' }
            if ($existsCim) { Set-ModuleScriptFunction 'Get-CimInstance' $originalCim $true } else { Remove-ModuleScriptFunction 'Get-CimInstance' }
            if ($existsProcess) { Set-ModuleScriptFunction 'Get-Process' $originalProcess $true } else { Remove-ModuleScriptFunction 'Get-Process' }
        }
    }

    Invoke-MonitorTest 'H1 resident sync clients are excluded by default and can be explicitly enforced' {
        $root = New-MonitorRoot 'transfer-classification'
        $config = Read-SUConfig
        $classification = Get-SUTransferProcessClassification -Config $config -Names @($config.safety.transfer.processNames)
        Assert-True (@($classification.Blocking) -contains 'robocopy') 'robocopy must stay a blocking transfer process.'
        Assert-True (@($classification.Blocking) -contains 'xcopy' -and @($classification.Blocking) -contains '7z' -and @($classification.Blocking) -contains 'fastcopy') 'Short-lived transfer tools must stay blocking.'
        Assert-True (-not (@($classification.Blocking) -contains 'onedrive')) 'onedrive must not be a default blocking transfer process.'
        Assert-True (-not (@($classification.Blocking) -contains 'dropbox') -and -not (@($classification.Blocking) -contains 'syncthing') -and -not (@($classification.Blocking) -contains 'rclone')) 'Resident sync clients must not be default blocking transfer processes.'
        Assert-True (@($classification.Resident) -contains 'onedrive' -and @($classification.Resident) -contains 'dropbox' -and @($classification.Resident) -contains 'syncthing' -and @($classification.Resident) -contains 'rclone') 'Resident sync clients should be classified as resident.'
        Assert-True (Test-SUResidentSyncProcessName -Name 'OneDrive.exe') 'Resident sync matching must ignore case and .exe suffix.'

        $config.safety.transfer | Add-Member -NotePropertyName 'blockResidentSyncClients' -NotePropertyValue $true -Force
        $enforced = Get-SUTransferProcessClassification -Config $config -Names @($config.safety.transfer.processNames)
        Assert-True (@($enforced.Blocking) -contains 'onedrive' -and @($enforced.Blocking) -contains 'syncthing') 'Explicit enforcement must restore resident sync clients as blocking.'
        Assert-True (@($enforced.Resident).Count -eq 0) 'No resident processes should be excluded when enforcement is enabled.'
    }

    Invoke-MonitorTest 'H2 maxDeferralHours defaults to 72, accepts zero to disable and rejects invalid values' {
        $config = Read-SUConfig
        Assert-True ([double](Get-SUMaxDeferralHours -Config $config) -eq 72.0) 'Missing maxDeferralHours must default to 72 hours.'
        $config.monitor | Add-Member -NotePropertyName 'maxDeferralHours' -NotePropertyValue 1.5 -Force
        Assert-True ([double](Get-SUMaxDeferralHours -Config $config) -eq 1.5) 'Configured maxDeferralHours must be honored.'
        $config.monitor.maxDeferralHours = 0
        Assert-True ([double](Get-SUMaxDeferralHours -Config $config) -eq 0.0) 'Zero maxDeferralHours must disable deferral.'
        $config.monitor.maxDeferralHours = -5
        Assert-True ([double](Get-SUMaxDeferralHours -Config $config) -eq 72.0) 'Negative maxDeferralHours must fall back to conservative default.'
        $config.monitor.maxDeferralHours = 'bad'
        Assert-True ([double](Get-SUMaxDeferralHours -Config $config) -eq 72.0) 'Non-numeric maxDeferralHours must fall back to conservative default.'
    }

    Invoke-MonitorTest 'H2 soft-condition deferral grants one bounded override while hard and protected conditions never degrade' {
        $root = New-MonitorRoot 'deferral-flow'
        try {
            $originalConfig = Read-SUConfig
            $originalConfig.monitor | Add-Member -NotePropertyName 'maxDeferralHours' -NotePropertyValue 1 -Force

            $softSnapshot = New-BaselineSnapshot
            $softSnapshot.CpuAveragePercent = 85
            $global:SUMonMockSnapshot = $softSnapshot

            $first = Test-SUSafety -Config $originalConfig -RootPath $root -RequireIdle
            Assert-True (-not $first.Ok -and (@($first.Reasons) -contains 'cpu_high')) 'Fresh soft condition must block.'
            $state = Read-SUState
            Assert-True ($null -ne $state.safetyBlockedSinceUtc -and $null -ne $state.softBlockedSinceUtc) 'First soft block must start both block timers.'
            Assert-True (@($state.softBlockedReasons) -contains 'cpu_high') 'Soft blocked reasons must be recorded.'

            $oldSoft = [DateTime]::UtcNow.AddHours(-2).ToString('o')
            [void](Update-SUState -Mutate {
                param($s)
                $s.safetyBlockedSinceUtc = $oldSoft
                $s.softBlockedSinceUtc = $oldSoft
            })

            $granted = Test-SUSafety -Config $originalConfig -RootPath $root -RequireIdle
            Assert-True ($granted.Ok -and $granted.DeferralApplied) 'Expired soft-condition block must be overridden when only waivable conditions remain.'
            Assert-True (@($granted.WaivedReasons) -contains 'cpu_high') 'Deferral must report waived soft reasons.'
            $grantedState = Read-SUState
            Assert-True ($null -ne $grantedState.deferralOverrideAtUtc) 'Deferral override timestamp must be persisted.'
            $logText = Get-MonitorLogText -Root $root
            Assert-True ((Get-TextOccurrences -Text $logText -Needle 'safety_deferral_applied') -ge 1) 'Deferral application must be logged.'
            Assert-True ((Get-TextOccurrences -Text $logText -Needle 'safety_block_summary') -ge 1) 'Block summary must be logged.'

            $beforeApplied = Get-TextOccurrences -Text (Get-MonitorLogText -Root $root) -Needle 'safety_deferral_applied'
            $again = Test-SUSafety -Config $originalConfig -RootPath $root -RequireIdle
            Assert-True ($again.Ok -and $again.DeferralApplied) 'Subsequent checks in the same deferred block must keep allowing the maintenance window.'
            $afterApplied = Get-TextOccurrences -Text (Get-MonitorLogText -Root $root) -Needle 'safety_deferral_applied'
            Assert-True ($beforeApplied -eq $afterApplied) 'Deferral must not be logged repeatedly within the same block.'

            $hardSnapshot = New-BaselineSnapshot
            $hardSnapshot.CpuAveragePercent = 85
            $hardSnapshot.ConflictProcesses = @('msiexec')
            $global:SUMonMockSnapshot = $hardSnapshot
            [void](Update-SUState -Mutate {
                param($s)
                $s.safetyBlockedSinceUtc = $oldSoft
                $s.softBlockedSinceUtc = $oldSoft
            })
            $hardBlocked = Test-SUSafety -Config $originalConfig -RootPath $root -RequireIdle
            Assert-True (-not $hardBlocked.Ok -and (@($hardBlocked.Reasons) -contains 'installer_conflict')) 'Hard installer conflict must never be waived by deferral.'
            $hardState = Read-SUState
            Assert-True ($null -eq $hardState.softBlockedSinceUtc) 'Hard condition must reset the soft-condition deferral timer.'

            $activeSnapshot = New-BaselineSnapshot
            $activeSnapshot.IdleSeconds = 10
            $activeSnapshot.CpuAveragePercent = 85
            $global:SUMonMockSnapshot = $activeSnapshot
            [void](Update-SUState -Mutate {
                param($s)
                $s.safetyBlockedSinceUtc = $oldSoft
                $s.softBlockedSinceUtc = $oldSoft
            })
            $activeBlocked = Test-SUSafety -Config $originalConfig -RootPath $root -RequireIdle
            Assert-True (-not $activeBlocked.Ok -and (@($activeBlocked.Reasons) -contains 'user_active')) 'Active user input must never be overridden by deferral.'
            $activeState = Read-SUState
            Assert-True ($null -ne $activeState.softBlockedSinceUtc) 'Protected soft block should keep its timer for visibility.'

            $batterySnapshot = New-BaselineSnapshot
            $batterySnapshot.AcPowerOk = $false
            $global:SUMonMockSnapshot = $batterySnapshot
            [void](Update-SUState -Mutate {
                param($s)
                $s.safetyBlockedSinceUtc = $oldSoft
                $s.softBlockedSinceUtc = $oldSoft
            })
            $batteryBlocked = Test-SUSafety -Config $originalConfig -RootPath $root -RequireIdle
            Assert-True (-not $batteryBlocked.Ok -and (@($batteryBlocked.Reasons) -contains 'on_battery')) 'Battery power must remain a hard block.'

            $disabledConfig = Read-SUConfig
            $disabledConfig.monitor | Add-Member -NotePropertyName 'maxDeferralHours' -NotePropertyValue 0 -Force
            $global:SUMonMockSnapshot = $softSnapshot
            [void](Update-SUState -Mutate {
                param($s)
                $s.safetyBlockedSinceUtc = $oldSoft
                $s.softBlockedSinceUtc = $oldSoft
            })
            $disabled = Test-SUSafety -Config $disabledConfig -RootPath $root -RequireIdle
            Assert-True (-not $disabled.Ok) 'maxDeferralHours=0 must disable deferral completely.'

            $clearSnapshot = New-BaselineSnapshot
            $global:SUMonMockSnapshot = $clearSnapshot
            $cleared = Test-SUSafety -Config $originalConfig -RootPath $root -RequireIdle
            Assert-True ($cleared.Ok -and -not $cleared.DeferralApplied) 'Healthy conditions must pass normally.'
            $clearedState = Read-SUState
            Assert-True ($null -eq $clearedState.safetyBlockedSinceUtc -and $null -eq $clearedState.softBlockedSinceUtc -and $null -eq $clearedState.deferralOverrideAtUtc) 'Healthy evaluation must clear block tracking and deferral override.'
        }
        finally {
            $global:SUMonMockSnapshot = $null
        }
    }

    Invoke-MonitorTest 'H2 block summary logs once per reason change and once per day' {
        $root = New-MonitorRoot 'block-summary-log'
        $config = Read-SUConfig
        $config.monitor | Add-Member -NotePropertyName 'maxDeferralHours' -NotePropertyValue 72 -Force
        $snapshot = New-BaselineSnapshot
        $snapshot.CpuAveragePercent = 85
        $global:SUMonMockSnapshot = $snapshot
        try {
            [void](Test-SUSafety -Config $config -RootPath $root -RequireIdle)
            $count1 = Get-TextOccurrences -Text (Get-MonitorLogText -Root $root) -Needle '"event":"safety_block_summary"'
            if ($count1 -eq 0) { $count1 = Get-TextOccurrences -Text (Get-MonitorLogText -Root $root) -Needle 'safety_block_summary' }
            Assert-True ($count1 -ge 1) 'First blocked state must log a summary.'
            [void](Test-SUSafety -Config $config -RootPath $root -RequireIdle)
            $count2 = Get-TextOccurrences -Text (Get-MonitorLogText -Root $root) -Needle 'safety_block_summary'
            Assert-True ($count2 -eq $count1) 'Repeated identical block on the same day must not spam the log.'
            [void](Update-SUState -Mutate { param($s) $s.blockLogDate = [DateTime]::UtcNow.AddDays(-1).ToLocalTime().ToString('yyyy-MM-dd') })
            [void](Test-SUSafety -Config $config -RootPath $root -RequireIdle)
            $count3 = Get-TextOccurrences -Text (Get-MonitorLogText -Root $root) -Needle 'safety_block_summary'
            Assert-True ($count3 -eq ($count2 + 1)) 'Blocked state must log a daily summary once per day.'
            $snapshot.NetworkOk = $false
            [void](Test-SUSafety -Config $config -RootPath $root -RequireIdle)
            $count4 = Get-TextOccurrences -Text (Get-MonitorLogText -Root $root) -Needle 'safety_block_summary'
            Assert-True ($count4 -eq ($count3 + 1)) 'Changed block reasons must log a new summary.'
        }
        finally {
            $global:SUMonMockSnapshot = $null
        }
    }

    Invoke-MonitorTest 'M2 wuauserv only conflicts during an active Windows Update install unless explicitly enforced' {
        $root = New-MonitorRoot 'wuauserv'
        $config = Read-SUConfig
        $config.safety.conflicts.processNames = @()
        $config.safety.conflicts.serviceNames = @('msiserver', 'wuauserv')
        $config.safety.conflicts.detectWingetCommandLine = $false

        $existsServices = Test-ModuleScriptFunctionExists 'Get-Service'
        $existsCim = Test-ModuleScriptFunctionExists 'Get-CimInstance'
        $existsProcess = Test-ModuleScriptFunctionExists 'Get-Process'
        $originalServices = $null; $originalCim = $null; $originalProcess = $null
        if ($existsServices) { $originalServices = & $script:Module { (Get-Item 'function:script:Get-Service').ScriptBlock } }
        if ($existsCim) { $originalCim = & $script:Module { (Get-Item 'function:script:Get-CimInstance').ScriptBlock } }
        if ($existsProcess) { $originalProcess = & $script:Module { (Get-Item 'function:script:Get-Process').ScriptBlock } }
        try {
            Set-ModuleScriptFunction 'Get-Service' {
                param($Name, $ErrorAction)
                if ($Name -eq 'msiserver' -or $Name -eq 'wuauserv') {
                    return [pscustomobject]@{ Name = $Name; Status = [System.ServiceProcess.ServiceControllerStatus]::Running }
                }
                return [pscustomobject]@{ Name = $Name; Status = [System.ServiceProcess.ServiceControllerStatus]::Stopped }
            } $existsServices
            Set-ModuleScriptFunction 'Get-Process' {
                param($Id, $ErrorAction)
                if ($PSBoundParameters.ContainsKey('Id')) { return $null }
                return @($global:SUMonMockProcesses)
            } $existsProcess
            Set-ModuleScriptFunction 'Get-CimInstance' {
                param($ClassName, $Filter, $ErrorAction)
                if ($ClassName -eq 'Win32_Process' -and $Filter -match "msiexec") { return @($global:SUMonMockMsiProcesses) }
                return @()
            } $existsCim

            $global:SUMonMockProcesses = @()
            $global:SUMonMockMsiProcesses = @()
            $idleSources = @(Get-SUConflictSources -Config $config -RootPath $root)
            Assert-True (-not ($idleSources -contains 'service:msiserver')) 'Idle msiserver Running must not block maintenance.'
            Assert-True (-not ($idleSources -contains 'service:wuauserv')) 'Idle demand-started wuauserv must not block maintenance.'

            $global:SUMonMockMsiProcesses = @([pscustomobject]@{ ProcessId = 4242; CommandLine = 'msiexec.exe /i "C:\temp\app.msi" /qn' })
            $msiSources = @(Get-SUConflictSources -Config $config -RootPath $root)
            Assert-True ($msiSources -contains 'service:msiserver') 'msiserver must conflict while an MSI install is active.'
            $config.safety.conflicts.processNames = @('msiexec')
            $global:SUMonMockProcesses = @([pscustomobject]@{ ProcessName = 'msiexec' })
            $activeSources = @(Get-SUConflictSources -Config $config -RootPath $root)
            Assert-True ($activeSources -contains 'msiexec') 'Active msiexec install must conflict even when msiserver service is disabled.'
            $global:SUMonMockMsiProcesses = @([pscustomobject]@{ ProcessId = 4243; CommandLine = 'msiexec.exe /V' })
            $idleMsiSources = @(Get-SUConflictSources -Config $config -RootPath $root)
            Assert-True (-not ($idleMsiSources -contains 'msiexec') -and -not ($idleMsiSources -contains 'service:msiserver')) 'Idle msiexec /V service host must not conflict by process name.'
            $config.safety.conflicts.processNames = @()
            $global:SUMonMockMsiProcesses = @()
            $global:SUMonMockProcesses = @([pscustomobject]@{ ProcessName = 'TiWorker' })
            $activeSources = @(Get-SUConflictSources -Config $config -RootPath $root)
            Assert-True ($activeSources -contains 'service:wuauserv') 'wuauserv must conflict while a Windows Update installer worker is active.'

            $config.safety.conflicts | Add-Member -NotePropertyName 'wuauservRequiresActiveInstall' -NotePropertyValue $false -Force
            $global:SUMonMockProcesses = @()
            $enforcedSources = @(Get-SUConflictSources -Config $config -RootPath $root)
            Assert-True ($enforcedSources -contains 'service:wuauserv') 'Explicit legacy compatibility switch must restore unconditional wuauserv conflict.'
        }
        finally {
            $global:SUMonMockProcesses = @()
            $global:SUMonMockMsiProcesses = @()
            if ($existsServices) { Set-ModuleScriptFunction 'Get-Service' $originalServices $true } else { Remove-ModuleScriptFunction 'Get-Service' }
            if ($existsCim) { Set-ModuleScriptFunction 'Get-CimInstance' $originalCim $true } else { Remove-ModuleScriptFunction 'Get-CimInstance' }
            if ($existsProcess) { Set-ModuleScriptFunction 'Get-Process' $originalProcess $true } else { Remove-ModuleScriptFunction 'Get-Process' }
        }
    }

    Invoke-MonitorTest 'M3 orphan process evaluation rejects reused PIDs and expires unverifiable stale records' {
        $now = [DateTime]::UtcNow
        $start = $now.AddMinutes(-10)
        $orphan = [pscustomobject]@{ processId = 1234; packageId = 'Vendor.App'; detectedAtUtc = $now.AddMinutes(-5).ToString('o') }
        $exited = Get-SUOrphanProcessEvaluation -Orphan $orphan -ProcessFound $false -ProcessStartTimeUtc $null -NowUtc $now
        Assert-True (-not $exited.Keep -and $exited.Disposition -eq 'exited') 'Missing process must clear orphan.'

        $reused = Get-SUOrphanProcessEvaluation -Orphan $orphan -ProcessFound $true -ProcessStartTimeUtc $now.AddMinutes(5) -NowUtc $now
        Assert-True (-not $reused.Keep -and $reused.Disposition -eq 'pid_reused') 'Process started after orphan detection indicates PID reuse.'

        $orphanWithStart = [pscustomobject]@{ processId = 1234; packageId = 'Vendor.App'; detectedAtUtc = $now.AddMinutes(-5).ToString('o'); processStartTimeUtc = $start.ToString('o') }
        $alive = Get-SUOrphanProcessEvaluation -Orphan $orphanWithStart -ProcessFound $true -ProcessStartTimeUtc $start -NowUtc $now
        Assert-True ($alive.Keep -and $alive.Disposition -eq 'alive_start_time') 'Matching recorded start time must keep orphan blocking.'

        $mismatch = Get-SUOrphanProcessEvaluation -Orphan $orphanWithStart -ProcessFound $true -ProcessStartTimeUtc $start.AddMinutes(3) -NowUtc $now
        Assert-True (-not $mismatch.Keep -and $mismatch.Disposition -eq 'pid_reused') 'Mismatched recorded start time indicates PID reuse.'

        $oldOrphan = [pscustomobject]@{ processId = 1234; packageId = 'Vendor.App'; detectedAtUtc = $now.AddHours(-30).ToString('o'); processStartTimeUtc = $start.ToString('o') }
        $expired = Get-SUOrphanProcessEvaluation -Orphan $oldOrphan -ProcessFound $true -ProcessStartTimeUtc $null -NowUtc $now -MaxAgeHours 24
        Assert-True (-not $expired.Keep -and $expired.Disposition -eq 'expired_unverified') 'Unverifiable stale orphan must expire after threshold instead of blocking forever.'

        $oldNoStart = [pscustomobject]@{ processId = 1234; packageId = 'Vendor.App'; detectedAtUtc = $now.AddHours(-30).ToString('o') }
        $expired2 = Get-SUOrphanProcessEvaluation -Orphan $oldNoStart -ProcessFound $true -ProcessStartTimeUtc $null -NowUtc $now -MaxAgeHours 24
        Assert-True (-not $expired2.Keep -and $expired2.Disposition -eq 'expired_unverified') 'Missing start time must expire after threshold.'
    }

    Invoke-MonitorTest 'M3 Read-SUState invalidates reused monitor and orphan PIDs by process start time' {
        $root = New-MonitorRoot 'pid-reuse-read'
        $current = Get-Process -Id $PID -ErrorAction Stop
        $actualStart = $current.StartTime.ToUniversalTime()

        [void](Update-SUState -Mutate {
            param($s)
            $s.monitor.running = $true
            $s.monitor.processId = $PID
            $s.monitor.startedAtUtc = [DateTime]::UtcNow.ToString('o')
            $s.monitor.processStartTimeUtc = $actualStart.ToString('o')
            $s.orphanProcess = [pscustomobject]@{
                processId = $PID; packageId = 'Vendor.Alive'; detectedAtUtc = [DateTime]::UtcNow.ToString('o')
                processStartTimeUtc = $actualStart.ToString('o')
            }
        })
        $valid = Read-SUState
        Assert-True ([bool]$valid.monitor.running) 'Matching monitor process start time must remain running.'
        Assert-True ($null -ne $valid.orphanProcess) 'Matching orphan process start time must stay blocking.'

        [void](Update-SUState -Mutate {
            param($s)
            $s.monitor.processStartTimeUtc = $actualStart.AddHours(-1).ToString('o')
            $s.orphanProcess = [pscustomobject]@{
                processId = $PID; packageId = 'Vendor.Reused'; detectedAtUtc = [DateTime]::UtcNow.AddHours(-1).ToString('o')
            }
        })
        $stale = Read-SUState
        Assert-True (-not ([bool]$stale.monitor.running)) 'Mismatched monitor start time must mark monitor not running.'
        Assert-True ($null -eq $stale.orphanProcess) 'Orphan PID reused by a newer process must be treated as exited.'

        [void](Update-SUState -Mutate {
            param($s)
            $s.monitor.running = $true
            $s.monitor.processId = $PID
            $s.monitor.processStartTimeUtc = $null
            $s.monitor.startedAtUtc = [DateTime]::UtcNow.AddHours(-2).ToString('o')
            $s.orphanProcess = $null
        })
        $legacyStale = Read-SUState
        Assert-True (-not ([bool]$legacyStale.monitor.running)) 'Legacy monitor record with process started much later than startedAtUtc must be treated as reused.'
    }

    Invoke-MonitorTest 'M3 stale orphan and monitor records are cleaned up with logs' {
        $root = New-MonitorRoot 'pid-reuse-cleanup'
        $config = Read-SUConfig
        $actualStart = (Get-Process -Id $PID -ErrorAction Stop).StartTime.ToUniversalTime()
        [void](Update-SUState -Mutate {
            param($s)
            $s.monitor.running = $true
            $s.monitor.processId = $PID
            $s.monitor.startedAtUtc = [DateTime]::UtcNow.ToString('o')
            $s.monitor.processStartTimeUtc = $actualStart.AddHours(-3).ToString('o')
            $s.orphanProcess = [pscustomobject]@{
                processId = $PID; packageId = 'Vendor.Stale'; detectedAtUtc = [DateTime]::UtcNow.AddHours(-1).ToString('o')
            }
        })
        $repair = Repair-SUStaleProcessState -Config $config
        Assert-True ([bool]$repair.OrphanCleared) 'Stale orphan must be reported as cleared.'
        Assert-True ([bool]$repair.MonitorCleared) 'Stale monitor identity must be reported as cleared.'
        $state = Read-SUState
        Assert-True ($null -eq $state.orphanProcess) 'Stale orphan must be removed from state.'
        Assert-True (-not ([bool]$state.monitor.running)) 'Stale monitor must be marked not running in state.'
        $logText = Get-MonitorLogText -Root $root
        Assert-True ((Get-TextOccurrences -Text $logText -Needle 'orphan_process_cleared') -ge 1) 'Orphan cleanup must be logged.'
        Assert-True ((Get-TextOccurrences -Text $logText -Needle 'monitor_identity_cleared') -ge 1) 'Monitor identity cleanup must be logged.'

        $persisted = [IO.File]::ReadAllText((Join-Path $root 'state.json')) | ConvertFrom-Json
        Assert-True ($null -eq $persisted.orphanProcess) 'Stale orphan must be removed from the persisted state file.'
        Assert-True (-not ([bool]$persisted.monitor.running)) 'Stale monitor flag must be false in the persisted state file.'
    }

    Invoke-MonitorTest 'M3 stale orphan no longer blocks conflict detection even while its reused PID is alive' {
        $root = New-MonitorRoot 'pid-reuse-conflict'
        $config = Read-SUConfig
        $config.safety.conflicts.processNames = @()
        $config.safety.conflicts.serviceNames = @()
        $config.safety.conflicts.detectWingetCommandLine = $false
        [void](Update-SUState -Mutate {
            param($s)
            $s.orphanProcess = [pscustomobject]@{
                processId = $PID; packageId = 'Vendor.Stale'; detectedAtUtc = [DateTime]::UtcNow.AddHours(-1).ToString('o')
            }
        })
        $sources = @(Get-SUConflictSources -Config $config -RootPath $root)
        Assert-True (-not ($sources -contains ("silentupdate-installer:" + $PID))) 'Reused orphan PID must not appear as an installer conflict.'
    }

    Invoke-MonitorTest 'H2 active user tracking accumulates visibility timer without granting deferral' {
        $root = New-MonitorRoot 'user-active-tracking'
        $config = Read-SUConfig
        $config.monitor | Add-Member -NotePropertyName 'maxDeferralHours' -NotePropertyValue 1 -Force
        $tracking = Update-SUSafetyBlockTracking -Config $config -Reasons @('user_active') -AllowDeferral
        Assert-True (-not $tracking.DeferralGranted) 'user_active must never be waived.'
        $state = Read-SUState
        Assert-True ($null -ne $state.safetyBlockedSinceUtc -and $null -ne $state.softBlockedSinceUtc) 'user_active block must be tracked.'
        $old = [DateTime]::UtcNow.AddHours(-3).ToString('o')
        [void](Update-SUState -Mutate { param($s) $s.safetyBlockedSinceUtc = $old; $s.softBlockedSinceUtc = $old })
        $expired = Update-SUSafetyBlockTracking -Config $config -Reasons @('user_active') -AllowDeferral
        Assert-True ($expired.DeferralExpired -and -not $expired.DeferralGranted) 'Expired protected block must stay blocked but report expired.'
        $reset = Update-SUSafetyBlockTracking -Config $config -Reasons @() -Reset
        $after = Read-SUState
        Assert-True ($null -eq $after.safetyBlockedSinceUtc -and $null -eq $after.softBlockedSinceUtc) 'Reset must clear block tracking.'
    }
}
finally {
    Set-ModuleFunction 'Get-SUSystemSnapshot' $originalSystemSnapshot
    $global:SUMonMockSnapshot = $null
    $global:SUMonMockWinget = @()
    $global:SUMonMockParents = @{}
    $global:SUMonMockServices = @{}
    $global:SUMonMockProcesses = @()
    if (Test-Path -LiteralPath $tempBase) {
        Remove-Item -LiteralPath $tempBase -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ("Monitor fallback tests passed: " + $script:Passed)
exit 0
