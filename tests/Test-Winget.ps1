$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force

$script:Module = Get-Module SilentUpdate
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateWingetTests-" + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempRoot -Force)
Copy-Item -LiteralPath (Join-Path $projectRoot 'resources') -Destination (Join-Path $tempRoot 'resources') -Recurse -Force
Initialize-SUEnvironment -RootPath $tempRoot
Initialize-SUDirectories

$script:Passed = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Invoke-TestCase {
    param([string]$Name, [scriptblock]$Body)
    & $Body
    $script:Passed++
    Write-Host ("[PASS] " + $Name)
}
function Convert-EscapedText {
    param([string]$Text)
    return [regex]::Unescape($Text)
}

function Get-ModuleFunctionBody {
    param([string]$Name)
    return (& $script:Module { param($n) (Get-Item ("function:" + $n)).ScriptBlock } $Name)
}
function Set-ModuleFunction {
    param([string]$Name, [scriptblock]$Body)
    & $script:Module { param($n, $b) Set-Item -Path ("function:" + $n) -Value $b } $Name $Body
}

$originalCapture = Get-ModuleFunctionBody 'Invoke-SUProcessCapture'
$originalExecutable = Get-ModuleFunctionBody 'Get-SUWingetExecutable'
$originalUpgrades = Get-ModuleFunctionBody 'Get-SUWingetUpgrades'
$originalArp = Get-ModuleFunctionBody 'Get-SUArpEntries'
$originalPackageInfo = Get-ModuleFunctionBody 'Get-SUWingetPackageInfo'

$mockStartWingetProcess = {
    param(
        [string]$FilePath,
        [string]$ArgumentList,
        [string]$RedirectStandardOutput,
        [string]$RedirectStandardError
    )
    $state = $global:SUWingetTestMock
    [void]$state.UpdateCalls.Add([pscustomobject]@{
        FilePath = $FilePath
        ArgumentList = $ArgumentList
        RedirectStandardOutput = $RedirectStandardOutput
        RedirectStandardError = $RedirectStandardError
    })
    if (-not [string]::IsNullOrEmpty($RedirectStandardOutput)) {
        [IO.File]::WriteAllText($RedirectStandardOutput, [string]$state.UpdateStdOut)
    }
    if (-not [string]::IsNullOrEmpty($RedirectStandardError)) {
        [IO.File]::WriteAllText($RedirectStandardError, [string]$state.UpdateStdErr)
    }
    $fake = [pscustomobject]@{
        Id = 4242
        HasExited = $true
        ExitCode = [int]$state.UpdateExitCode
    }
    $fake | Add-Member -MemberType ScriptMethod -Name Refresh -Value { }
    $fake | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { }
    $fake | Add-Member -MemberType ScriptMethod -Name CloseMainWindow -Value { return $false }
    $fake | Add-Member -MemberType ScriptMethod -Name Dispose -Value { }
    return $fake
}

$mockCapture = {
    param([string]$FilePath, [string[]]$Arguments, [int]$TimeoutSeconds)
    $state = $global:SUWingetTestMock
    [void]$state.Calls.Add([pscustomobject]@{
        FilePath = $FilePath
        Arguments = @($Arguments)
        TimeoutSeconds = $TimeoutSeconds
    })
    if ($state.Responses.Count -eq 0) { throw 'No mock capture response remaining.' }
    $response = $state.Responses.Dequeue()
    if ($response -is [scriptblock]) { return (& $response $FilePath $Arguments $TimeoutSeconds) }
    return $response
}
$mockExecutable = {
    return 'C:\mock\winget.exe'
}
$mockUpgrades = {
    param([object]$Config, [string]$RootPath)
    return $global:SUWingetTestMock.Discovery
}
$mockArp = {
    param([string[]]$Scopes = @('User', 'Machine'))
    $entries = @($global:SUWingetTestMock.Arp | Where-Object { $Scopes -contains $_.Scope })
    return $entries
}
$mockPackageInfo = {
    param([object]$Package, [object]$Config)
    $info = $null
    if ($null -ne $global:SUWingetTestMock.InfoById) {
        $info = $global:SUWingetTestMock.InfoById[([string]$Package.Id)]
    }
    if ($null -eq $info) {
        $info = [pscustomobject]@{
            Ok = $true; Applicable = $true; InstallerTypes = @('msi')
            SilentSafe = $true; Error = $null; ProcessId = 1
        }
    }
    return $info
}

function Initialize-MockState {
    $global:SUWingetTestMock = @{
        Calls = New-Object 'System.Collections.Generic.List[object]'
        Responses = New-Object 'System.Collections.Generic.Queue[object]'
        Arp = @()
        InfoById = @{}
        Discovery = $null
    }
}
function Add-MockResponse {
    param([object]$Response)
    $global:SUWingetTestMock.Responses.Enqueue($Response)
}
function New-CaptureResult {
    param(
        [object]$ExitCode = 0,
        [string]$StdOut = '',
        [string]$StdErr = '',
        [bool]$TimedOut = $false,
        [string]$ErrorText = '',
        [object]$ProcessId = 1234
    )
    return [pscustomobject]@{
        ExitCode = $ExitCode
        StdOut = $StdOut
        StdErr = $StdErr
        Combined = ($StdOut + "`n" + $StdErr).Trim()
        TimedOut = $TimedOut
        ProcessId = $ProcessId
        LeakingProcess = $TimedOut
        Error = $ErrorText
    }
}
function New-DiscoveryPackage {
    param([string]$Name, [string]$Id, [string]$Version, [string]$Available, [string]$Source = 'winget')
    return [pscustomobject]@{
        Name = $Name; Id = $Id; Version = $Version; Available = $Available; Source = $Source
    }
}
function Assert-PassReason {
    param([object]$Reason, [string]$Message)
    if ($null -ne $Reason -and [string]$Reason -ne '') {
        throw ("$Message (expected pass, got '$Reason')")
    }
}

try {
    Set-ModuleFunction 'Invoke-SUProcessCapture' $mockCapture
    Set-ModuleFunction 'Get-SUWingetExecutable' $mockExecutable

    Invoke-TestCase 'Test-SUPackageFilter source, exclusion priority, includeIds and old config' {
        $config = Get-SUDefaultConfig
        $config.winget.excludeIds = @('Microsoft.VCRedist.*')
        $config.winget.excludeNamePatterns = @('(?i)\b(driver|firmware)\b')

        $reason = Test-SUPackageFilter -Config $config -Id 'Google.Chrome' -Name 'Google Chrome' -Source 'winget'
        Assert-PassReason $reason 'Normal winget package should pass.'

        $reason = Test-SUPackageFilter -Config $config -Id 'Google.Chrome' -Name 'Google Chrome' -Source 'msstore'
        Assert-True ($reason -is [string] -and $reason -eq 'excluded_source') "Excluded source returned '$reason'."

        $reason = Test-SUPackageFilter -Config $config -Id 'Google.Chrome' -Name 'Google Chrome' -Source 'WINGET'
        Assert-PassReason $reason 'Source comparison should be case-insensitive.'

        $reason = Test-SUPackageFilter -Config $config -Id 'Private.App' -Name 'Private App' -Source 'private'
        Assert-True ($reason -eq 'excluded_source') "Source outside allowlist returned '$reason'."

        $reason = Test-SUPackageFilter -Config $config -Id 'microsoft.vcredist.2015' -Name 'VCRedist' -Source 'winget'
        Assert-True ($reason -eq 'excluded_id') "Exclude ID wildcard returned '$reason'."

        $reason = Test-SUPackageFilter -Config $config -Id 'Contoso.DriverTool' -Name 'Contoso Driver Tool' -Source 'winget'
        Assert-True ($reason -eq 'system_component_or_driver') "Exclude name pattern returned '$reason'."

        $oldConfig = [pscustomobject]@{
            winget = [pscustomobject]@{
                sources = @('winget')
                excludedSources = @('msstore')
                excludeIds = @('Microsoft.VCRedist.*')
                excludeNamePatterns = @('(?i)\b(driver|firmware)\b')
            }
        }
        $reason = Test-SUPackageFilter -Config $oldConfig -Id 'Google.Chrome' -Name 'Google Chrome' -Source 'winget'
        Assert-PassReason $reason 'Old config without includeIds should not restrict packages.'
        $reason = Test-SUPackageFilter -Config $oldConfig -Id 'Google.Chrome' -Name 'Google Chrome' -Source 'msstore'
        Assert-True ($reason -eq 'excluded_source') "Old config source filter returned '$reason'."

        $config.winget | Add-Member -NotePropertyName includeIds -NotePropertyValue @('Google.*', '*PowerToys*') -Force
        $reason = Test-SUPackageFilter -Config $config -Id 'google.chrome' -Name 'Google Chrome' -Source 'winget'
        Assert-PassReason $reason 'Included wildcard should be case-insensitive.'
        $reason = Test-SUPackageFilter -Config $config -Id 'Microsoft.PowerToys' -Name 'PowerToys' -Source 'winget'
        Assert-PassReason $reason 'Included wildcard should match full ID.'
        $reason = Test-SUPackageFilter -Config $config -Id 'Mozilla.Firefox' -Name 'Mozilla Firefox' -Source 'winget'
        Assert-True ($reason -is [string] -and $reason -eq 'not_included') "Unmatched includeIds returned '$reason'."
        $reason = Test-SUPackageFilter -Config $config -Id 'Microsoft.VCRedist.2015' -Name 'VCRedist' -Source 'winget'
        Assert-True ($reason -eq 'excluded_id') "Exclusion should take priority over includeIds, got '$reason'."
        $reason = Test-SUPackageFilter -Config $config -Id 'Sample.App' -Name 'Google.*' -Source 'winget'
        Assert-True ($reason -eq 'not_included') "includeIds should match ID, not display name, got '$reason'."

        $config.winget.includeIds = @()
        $reason = Test-SUPackageFilter -Config $config -Id 'Mozilla.Firefox' -Name 'Mozilla Firefox' -Source 'winget'
        Assert-PassReason $reason 'Empty includeIds should mean unrestricted.'
        $config.winget.includeIds = $null
        $reason = Test-SUPackageFilter -Config $config -Id 'Mozilla.Firefox' -Name 'Mozilla Firefox' -Source 'winget'
        Assert-PassReason $reason 'Null includeIds should mean unrestricted.'
    }

    Invoke-TestCase 'Winget upgrade parser handles old/new columns, CJK, progress and localization' {
        $cjkName = Convert-EscapedText '\u5FAE\u4FE1'
        $oldText = @(
            'Name                          Id                        Version      Available',
            '----------------------------------------------------------------------------',
            'Microsoft Visual C++ (x64)   Microsoft.VCRedist.2015  14.0.0.0     14.40.0.0',
            "$cjkName                     Tencent.WeChat           3.9.0        4.0.0",
            '2 upgrades available.'
        ) -join "`r`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $oldText)
        Assert-True ($parsed.Count -eq 2) "Old format should parse 2 packages, got $($parsed.Count)."
        Assert-True ($parsed[0].Id -eq 'Microsoft.VCRedist.2015' -and $parsed[0].Available -eq '14.40.0.0') 'Old format row parsed incorrectly.'
        Assert-True ($parsed[1].Name -eq $cjkName -and $parsed[1].Id -eq 'Tencent.WeChat') 'CJK row parsed incorrectly.'

        $newText = @(
            'Name               Id                    Version    Available   Source',
            '------------------------------------------------------------------------',
            'Git                Git.Git               2.41.0     2.42.0      winget',
            "$cjkName           Tencent.WeChat        3.9.0      Unknown     winget",
            '5 upgrades available.'
        ) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $newText)
        Assert-True ($parsed.Count -eq 2) "New Source-column format should parse 2 packages, got $($parsed.Count)."
        Assert-True ($parsed[0].Source -eq 'winget' -and $parsed[0].Version -eq '2.41.0') 'New format Source/Version parsed incorrectly.'
        Assert-True ($parsed[1].Name -eq $cjkName -and $parsed[1].Available -eq 'Unknown') 'New format CJK/Unknown parsed incorrectly.'

        $header = Convert-EscapedText '\u540D\u79F0    ID    \u7248\u672C    \u53EF\u7528    \u6E90'
        $summary = Convert-EscapedText '2 \u4E2A\u5347\u7EA7\u53EF\u7528\u3002'
        $chineseText = @(
            '   - \ | / ',
            $header,
            '----------------------------------------------',
            "$cjkName    Tencent.WeChat    3.9.0    4.0.0    winget",
            $summary
        ) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $chineseText)
        Assert-True ($parsed.Count -eq 1 -and $parsed[0].Id -eq 'Tencent.WeChat') 'Chinese header/output was not parsed.'

        $esc = [string][char]27
        $spinner = "   - \ | /`r" + $esc + '[2K' + $esc + '[1G'
        $progressText = $spinner + 'Name' + "`b`b`b`b" + 'Name         Id             Version   Available  Source' + "`n" +
            $esc + '[32mGit          Git.Git        2.41.0    2.42.0     winget' + $esc + '[0m' + "`n" +
            '1 upgrade available.'
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $progressText)
        Assert-True ($parsed.Count -eq 1 -and $parsed[0].Id -eq 'Git.Git') 'ANSI/progress/backspace output was not parsed.'
        Assert-True (@(ConvertFrom-SUWingetUpgradeOutput -Text $progressText).Count -eq 1) 'Progress marker should not be parsed as a package.'
        $emptyParsed = @(ConvertFrom-SUWingetUpgradeOutput -Text '')
        Assert-True ($emptyParsed.Count -eq 0) 'Empty output should yield no packages.'
        $noUpdateParsed = @(ConvertFrom-SUWingetUpgradeOutput -Text 'No installed package found matching input criteria.')
        Assert-True ($noUpdateParsed.Count -eq 0) 'No-update text should yield no packages.'

        Assert-True (Test-SUWingetNoUpdatesOutput -Text 'No installed package found matching input criteria.') 'English no-update message not recognized.'
        Assert-True (Test-SUWingetNoUpdatesOutput -Text 'No applicable update found.') 'English no-applicable-update message not recognized.'
        $noUpdatesZh = Convert-EscapedText '\u627E\u4E0D\u5230\u4E0E\u8F93\u5165\u6761\u4EF6\u5339\u914D\u7684\u5DF2\u5B89\u88C5\u7A0B\u5E8F\u5305'
        Assert-True (Test-SUWingetNoUpdatesOutput -Text $noUpdatesZh) 'Chinese no-update message not recognized.'
        Assert-True (-not (Test-SUWingetNoUpdatesOutput -Text '0x8A15000F : Unexpected failure')) 'Error text should not be treated as no updates.'
    }

    Invoke-TestCase 'Get-SUWingetUpgrades fails safely instead of reporting zero updates' {
        $config = Get-SUDefaultConfig
        $config.winget.discoveryTimeoutSeconds = 17
        $header = "Name Id Version Available Source`n---- -- ------- --------- ------`nGit Git.Git 2.41.0 2.42.0 winget`n"
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $header)
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 1) 'Mocked discovery should succeed.'
        Assert-True (@($result.Packages)[0].Source -eq 'winget') 'Package source should be the queried source.'
        $call = $global:SUWingetTestMock.Calls[0]
        Assert-True (($call.Arguments -join ' ') -eq 'upgrade --include-unknown --source winget --accept-source-agreements --disable-interactivity --output-locale en-US') 'Discovery args changed unexpectedly.'
        Assert-True ($call.TimeoutSeconds -eq 17) "Configured discovery timeout not used, got $($call.TimeoutSeconds)."
        Assert-True (-not (($call.Arguments -join ' ') -match '(?i)install|--silent')) 'Discovery must stay read-only.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 1 -StdOut '' -StdErr '0x8A15000F : Unexpected failure')
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True (-not [bool]$result.Ok) 'Non-zero exit with error text must not be reported as zero updates.'
        Assert-True ($result.ErrorCode -eq 'winget_discovery_failed') "Unexpected error code '$($result.ErrorCode)'."
        Assert-True ([string]$result.ErrorText -match 'winget:1') "Error text missing exit code: $($result.ErrorText)"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 1 -StdOut $header -StdErr 'incomplete list')
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True (-not $result.Ok -and $result.Packages.Count -eq 0) 'A failed command must not supply install candidates.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'unexpected garbage output' -StdErr '')
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True (-not [bool]$result.Ok) 'Exit 0 with unparseable output must not be reported as zero updates.'
        Assert-True ([string]$result.ErrorText -match 'unrecognized_output') "Error text missing unrecognized_output: $($result.ErrorText)"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'No installed package found matching input criteria.')
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 0) 'Explicit no-update output should succeed with zero packages.'

        $noUpdatesZh = Convert-EscapedText '\u6CA1\u6709\u53EF\u7528\u7684\u5347\u7EA7\u3002'
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 1 -StdOut $noUpdatesZh)
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 0) 'Explicit localized no-update output should succeed with zero packages.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode $null -TimedOut $true -ProcessId 4321)
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True (-not [bool]$result.Ok -and $result.ErrorCode -eq 'winget_discovery_timeout') 'Timeout should return winget_discovery_timeout.'
        Assert-True ($result.ProcessId -eq 4321) 'Timeout should preserve the leaking process ID.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode $null -ErrorText 'start failed')
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True (-not [bool]$result.Ok) 'Process start failure should fail discovery.'
        Assert-True ([string]$result.ErrorText -match 'start failed') "Start failure details missing: $($result.ErrorText)"

        Initialize-MockState
        $configBoth = Get-SUDefaultConfig
        $configBoth.winget.sources = @('winget', 'private')
        $configBoth.winget.excludedSources = @('msstore')
        Add-MockResponse (New-CaptureResult -ExitCode 1 -StdErr 'first source failed')
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $header)
        $result = Get-SUWingetUpgrades -Config $configBoth
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 1) 'Partial source success should return parsed packages.'
        Assert-True ([string]$result.ErrorText -match 'winget:1') 'Partial source failure should stay visible in ErrorText.'
        Assert-True ($global:SUWingetTestMock.Calls.Count -eq 2) 'Both enabled sources should be queried.'

        Initialize-MockState
        $configOnly = Get-SUDefaultConfig
        $configOnly.winget.sources = @('msstore')
        $configOnly.winget.excludedSources = @('msstore')
        $result = Get-SUWingetUpgrades -Config $configOnly
        Assert-True (-not [bool]$result.Ok -and $result.ErrorCode -eq 'no_enabled_sources') 'No enabled sources should fail discovery.'
        Assert-True ($global:SUWingetTestMock.Calls.Count -eq 0) 'Excluded source should never be queried.'
    }

    Invoke-TestCase 'Package info parsing and plan integration keep user scope safe' {
        $config = Get-SUDefaultConfig
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut "Installer Type: inno`nInstaller Type: wix`n")
        $pkg = New-DiscoveryPackage -Name 'Example' -Id 'Example.App' -Version '1.0' -Available '2.0'
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True ($info.Ok -and $info.Applicable -and $info.SilentSafe -and @($info.InstallerTypes).Count -eq 2) 'Safe installer types should be detected.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut "Installer Type: exe`n")
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True ($info.Ok -and -not $info.SilentSafe) 'Disallowed installer type should be marked unsafe.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'No applicable installer found.')
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True (-not $info.Applicable) 'No-applicable-installer output should be recognized.'

        Set-ModuleFunction 'Get-SUWingetUpgrades' $mockUpgrades
        Set-ModuleFunction 'Get-SUArpEntries' $mockArp
        Set-ModuleFunction 'Get-SUWingetPackageInfo' $mockPackageInfo

        Initialize-MockState
        $planConfig = Get-SUDefaultConfig
        $planConfig.winget | Add-Member -NotePropertyName includeIds -NotePropertyValue @('Allowed.*', 'Microsoft.*') -Force
        $packages = @(
            (New-DiscoveryPackage -Name 'Allowed App' -Id 'Allowed.App' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'Other App' -Id 'Other.App' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'VCRedist' -Id 'Microsoft.VCRedist.2015' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'Machine App' -Id 'Allowed.Machine' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'Unknown App' -Id 'Allowed.Unknown' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'Unsafe App' -Id 'Allowed.Unsafe' -Version '1.0' -Available '2.0')
        )
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; Packages = $packages; ErrorCode = $null; ErrorText = $null; ExitCode = 0
        }
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Allowed App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Other App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u2' },
            [pscustomobject]@{ DisplayName = 'VCRedist'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u3' },
            [pscustomobject]@{ DisplayName = 'Machine App'; DisplayVersion = '1.0'; Scope = 'Machine'; RegistryKey = 'm1' },
            [pscustomobject]@{ DisplayName = 'Unsafe App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u4' }
        )
        $global:SUWingetTestMock.InfoById = @{
            'Allowed.Unsafe' = [pscustomobject]@{
                Ok = $true; Applicable = $true; InstallerTypes = @('exe'); SilentSafe = $false; Error = $null; ProcessId = 1
            }
        }
        $plan = Get-SUUpgradePlan -Config $planConfig
        Assert-True ([bool]$plan.DiscoverySucceeded) 'Plan discovery should succeed.'
        Assert-True (@($plan.All).Count -eq 6) "Plan should retain all 6 candidates, got $(@($plan.All).Count)."
        Assert-True (@($plan.Eligible).Count -eq 1 -and @($plan.Eligible)[0].Id -eq 'Allowed.App') 'Only the allowed user-scope package should be eligible.'
        $reasons = @{}
        foreach ($item in @($plan.All)) { $reasons[([string]$item.Id)] = [string]$item.ReasonCode }
        Assert-True ($reasons['Other.App'] -eq 'not_included') "Other.App reason '$($reasons['Other.App'])'."
        Assert-True ($reasons['Microsoft.VCRedist.2015'] -eq 'excluded_id') "VCRedist reason '$($reasons['Microsoft.VCRedist.2015'])'."
        Assert-True ($reasons['Allowed.Machine'] -eq 'scope_machine') "Machine reason '$($reasons['Allowed.Machine'])'."
        Assert-True ($reasons['Allowed.Unknown'] -eq 'scope_unknown') "Unknown reason '$($reasons['Allowed.Unknown'])'."
        Assert-True ($reasons['Allowed.Unsafe'] -eq 'unsafe_interactive_installer') "Unsafe reason '$($reasons['Allowed.Unsafe'])'."
        Assert-True ($reasons['Allowed.App'] -eq '') 'Eligible package should have no reason code.'

        Initialize-MockState
        $oldPlanConfig = Get-SUDefaultConfig
        $oldPlanConfig.winget.PSObject.Properties.Remove('onlyUserScope')
        $oldPlanConfig.winget.PSObject.Properties.Remove('skipUnknownScope')
        $oldPlanConfig.winget.PSObject.Properties.Remove('skipUnsafeInstaller')
        $oldPackages = @(
            (New-DiscoveryPackage -Name 'User App' -Id 'User.App' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'Machine App' -Id 'Machine.App' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'Unknown App' -Id 'Unknown.App' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'Unsafe App' -Id 'Unsafe.App' -Version '1.0' -Available '2.0')
        )
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; Packages = $oldPackages; ErrorCode = $null; ErrorText = $null; ExitCode = 0
        }
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'User App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Machine App'; DisplayVersion = '1.0'; Scope = 'Machine'; RegistryKey = 'm1' },
            [pscustomobject]@{ DisplayName = 'Unsafe App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u2' }
        )
        $global:SUWingetTestMock.InfoById = @{
            'Unsafe.App' = [pscustomobject]@{
                Ok = $true; Applicable = $true; InstallerTypes = @('exe'); SilentSafe = $false; Error = $null; ProcessId = 1
            }
        }
        $plan = Get-SUUpgradePlan -Config $oldPlanConfig
        Assert-True ([bool]$plan.DiscoverySucceeded) 'Old-config plan discovery should succeed.'
        Assert-True (@($plan.Eligible).Count -eq 1 -and @($plan.Eligible)[0].Id -eq 'User.App') 'Missing safety keys must default to safe user-scope behavior.'
        $oldReasons = @{}
        foreach ($item in @($plan.All)) { $oldReasons[([string]$item.Id)] = [string]$item.ReasonCode }
        Assert-True ($oldReasons['Machine.App'] -eq 'scope_machine') 'Old config must still skip machine scope.'
        Assert-True ($oldReasons['Unknown.App'] -eq 'scope_unknown') 'Old config must still skip unknown scope.'
        Assert-True ($oldReasons['Unsafe.App'] -eq 'unsafe_interactive_installer') 'Old config must still skip unsafe installers.'

        Initialize-MockState
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $false; Packages = @(); ErrorCode = 'winget_discovery_failed'; ErrorText = 'mock failure'; ExitCode = $null
        }
        $failedPlan = Get-SUUpgradePlan -Config $oldPlanConfig
        Assert-True (-not [bool]$failedPlan.DiscoverySucceeded -and @($failedPlan.All).Count -eq 0) 'Discovery failure must not look like zero updates.'

        $updateDef = [string](Get-Command Invoke-SUPackageUpdate).Definition
        Assert-True ($updateDef -match 'Get-SUPackageUpdateArguments') 'Update command must build scope-aware arguments.'
        $legacyArgs = @(Get-SUPackageUpdateArguments -Package ([pscustomobject]@{ Id = 'Legacy.App'; Name = 'Legacy'; Source = 'winget'; Scope = 'Machine'; FromVersion = '1'; ToVersion = '2' }) -Config (Get-SUDefaultConfig))
        Assert-True (($legacyArgs -join ' ') -match '--scope user') 'Legacy config must keep --scope user.'
    }

    Invoke-TestCase 'Elevation mode allows machine scope while preserving unknown, filter and unsafe rules' {
        Set-ModuleFunction 'Get-SUWingetUpgrades' $mockUpgrades
        Set-ModuleFunction 'Get-SUArpEntries' $mockArp
        Set-ModuleFunction 'Get-SUWingetPackageInfo' $mockPackageInfo

        Initialize-MockState
        $packages = @(
            (New-DiscoveryPackage -Name 'Machine App' -Id 'Allowed.Machine' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'User App' -Id 'Allowed.User' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'Unknown App' -Id 'Allowed.Unknown' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'Unsafe App' -Id 'Allowed.Unsafe' -Version '1.0' -Available '2.0'),
            (New-DiscoveryPackage -Name 'VCRedist' -Id 'Microsoft.VCRedist.2015' -Version '1.0' -Available '2.0')
        )
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; Packages = $packages; ErrorCode = $null; ErrorText = $null; ExitCode = 0
        }
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Machine App'; DisplayVersion = '1.0'; Scope = 'Machine'; RegistryKey = 'm1' },
            [pscustomobject]@{ DisplayName = 'User App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Unsafe App'; DisplayVersion = '1.0'; Scope = 'Machine'; RegistryKey = 'm2' },
            [pscustomobject]@{ DisplayName = 'VCRedist'; DisplayVersion = '1.0'; Scope = 'Machine'; RegistryKey = 'm3' }
        )
        $global:SUWingetTestMock.InfoById = @{
            'Allowed.Unsafe' = [pscustomobject]@{
                Ok = $true; Applicable = $true; InstallerTypes = @('exe'); SilentSafe = $false; Error = $null; ProcessId = 1
            }
        }

        $config = Get-SUDefaultConfig
        $config.elevation.enabled = $true
        $plan = Get-SUUpgradePlan -Config $config
        $reasons = @{}
        foreach ($item in @($plan.All)) { $reasons[([string]$item.Id)] = [string]$item.ReasonCode }
        $eligible = @($plan.Eligible | ForEach-Object { [string]$_.Id })
        Assert-True ($eligible -contains 'Allowed.Machine') 'Elevation mode must allow machine-scope candidates without rejecting for missing admin rights.'
        Assert-True ($eligible -contains 'Allowed.User') 'Elevation mode must keep user-scope candidates.'
        Assert-True ($eligible -notcontains 'Allowed.Unknown' -and $reasons['Allowed.Unknown'] -eq 'scope_unknown') 'Elevation mode must keep conservative unknown-scope skipping.'
        Assert-True ($reasons['Allowed.Unsafe'] -eq 'unsafe_interactive_installer') 'Unsafe installer rule must remain active in elevation mode.'
        Assert-True ($reasons['Microsoft.VCRedist.2015'] -eq 'excluded_id') 'Exclusion rule must remain active in elevation mode.'
        Assert-True (@($plan.All).Count -eq 5) 'Elevation mode plan must retain all candidates.'

        $config.winget.skipUnknownScope = $false
        $planUnknown = Get-SUUpgradePlan -Config $config
        $eligibleUnknown = @($planUnknown.Eligible | ForEach-Object { [string]$_.Id })
        Assert-True ($eligibleUnknown -contains 'Allowed.Unknown') 'skipUnknownScope=false should allow unknown-scope candidates when elevation mode is on.'

        $config.winget.onlyUserScope = $true
        $config.winget.skipUnknownScope = $true
        $config.elevation.enabled = $false
        $planLegacy = Get-SUUpgradePlan -Config $config
        $legacyReasons = @{}
        foreach ($item in @($planLegacy.All)) { $legacyReasons[([string]$item.Id)] = [string]$item.ReasonCode }
        Assert-True ($legacyReasons['Allowed.Machine'] -eq 'scope_machine') 'Legacy mode must still skip machine scope with reason.scope_machine.'
        Assert-True (@($planLegacy.Eligible | Where-Object { [string]$_.Id -eq 'Allowed.Machine' }).Count -eq 0) 'Legacy mode must not allow machine scope.'
    }

    Invoke-TestCase 'Elevation mode selects winget scope arguments and scope-aware ARP verification' {
        Set-ModuleFunction 'Get-SUWingetUpgrades' $mockUpgrades
        Set-ModuleFunction 'Get-SUArpEntries' $mockArp
        Set-ModuleFunction 'Get-SUWingetPackageInfo' $mockPackageInfo
        Set-ModuleFunction 'Get-SUWingetExecutable' $mockExecutable
        Set-ModuleFunction 'Start-SUWingetProcess' $mockStartWingetProcess

        $legacy = Get-SUDefaultConfig
        $admin = Get-SUDefaultConfig
        $admin.elevation.enabled = $true
        $cases = @(
            @{ Name = 'legacy-machine'; Config = $legacy; Scope = 'Machine'; ExpectScope = @('--scope', 'user') },
            @{ Name = 'legacy-unknown'; Config = $legacy; Scope = 'Unknown'; ExpectScope = @('--scope', 'user') },
            @{ Name = 'admin-machine'; Config = $admin; Scope = 'Machine'; ExpectScope = @('--scope', 'machine') },
            @{ Name = 'admin-user'; Config = $admin; Scope = 'User'; ExpectScope = @('--scope', 'user') },
            @{ Name = 'admin-unknown'; Config = $admin; Scope = 'Unknown'; ExpectScope = @() }
        )
        foreach ($case in $cases) {
            $package = [pscustomobject]@{
                Id = 'Case.App'; Name = 'Case App'; Source = 'winget'; Scope = $case.Scope
                FromVersion = '1.0'; ToVersion = '2.0'
            }
            $arguments = @(Get-SUPackageUpdateArguments -Package $package -Config $case.Config)
            $text = ConvertTo-SUArgumentString -Arguments $arguments
            if (@($case.ExpectScope).Count -gt 0) {
                Assert-True ($text -match ([regex]::Escape(($case.ExpectScope -join ' ')))) "$($case.Name) expected $($case.ExpectScope -join ' '), got $text"
            }
            else {
                Assert-True ($text -notmatch '--scope') "admin-unknown must omit --scope, got $text"
            }
        }
        $quotedPackage = [pscustomobject]@{
            Id = 'Vendor App "x"'; Name = 'Vendor App'; Source = 'winget'; Scope = 'Machine'
            FromVersion = '1.0 build 2'; ToVersion = '2.0 build 3'
        }
        $quotedText = ConvertTo-SUArgumentString -Arguments @(Get-SUPackageUpdateArguments -Package $quotedPackage -Config $admin)
        Assert-True ($quotedText -match '--id "Vendor App \\"x\\""') 'Package ID with quote must be quoted correctly.'
        Assert-True ($quotedText -match '--version "2\.0 build 3"') 'Package version with spaces must be quoted correctly.'
        Assert-True ($quotedText -match '--scope machine') 'Machine scope argument must be present with quoting test.'

        $packageMachine = [pscustomobject]@{
            Id = 'Scope.App'; Name = 'Scope App'; Source = 'winget'; Scope = 'Machine'
            FromVersion = '1.0'; ToVersion = '2.0'
        }
        Initialize-MockState
        $global:SUWingetTestMock.UpdateCalls = New-Object 'System.Collections.Generic.List[object]'
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateStdErr = ''
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '2.0'; Scope = 'Machine'; RegistryKey = 'm1' }
        )
        $result = Invoke-SUPackageUpdate -Package $packageMachine -Config $admin
        Assert-True ($result.Status -eq 'success' -and $result.AfterVersion -eq '2.0') "Machine update should verify machine ARP and succeed, got status=$($result.Status) error=$($result.ErrorCode) text=$($result.ErrorText) after=$($result.AfterVersion)"
        Assert-True ($global:SUWingetTestMock.UpdateCalls.Count -eq 1) 'Machine update should start winget once.'
        Assert-True ($global:SUWingetTestMock.UpdateCalls[0].ArgumentList -match '--scope machine') 'Machine update must pass --scope machine.'

        Initialize-MockState
        $global:SUWingetTestMock.UpdateCalls = New-Object 'System.Collections.Generic.List[object]'
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateStdErr = ''
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '2.0'; Scope = 'User'; RegistryKey = 'u1' }
        )
        $packageUser = [pscustomobject]@{
            Id = 'Scope.App'; Name = 'Scope App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }
        $userResult = Invoke-SUPackageUpdate -Package $packageUser -Config $admin
        Assert-True ($userResult.Status -eq 'success') 'User update should verify user ARP.'
        Assert-True ($global:SUWingetTestMock.UpdateCalls[0].ArgumentList -match '--scope user') 'User update in elevation mode must pass --scope user.'

        Initialize-MockState
        $global:SUWingetTestMock.UpdateCalls = New-Object 'System.Collections.Generic.List[object]'
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateStdErr = ''
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '2.0'; Scope = 'Machine'; RegistryKey = 'm1' }
        )
        $packageUnknown = [pscustomobject]@{
            Id = 'Scope.App'; Name = 'Scope App'; Source = 'winget'; Scope = 'Unknown'
            FromVersion = '1.0'; ToVersion = '2.0'
        }
        $unknownResult = Invoke-SUPackageUpdate -Package $packageUnknown -Config $admin
        Assert-True ($unknownResult.Status -eq 'success' -and $unknownResult.AfterVersion -eq '2.0') 'Unknown scope update should merge user and machine ARP versions.'
        Assert-True ($global:SUWingetTestMock.UpdateCalls[0].ArgumentList -notmatch '--scope') 'Unknown scope update must not pass --scope.'

        Initialize-MockState
        $global:SUWingetTestMock.UpdateCalls = New-Object 'System.Collections.Generic.List[object]'
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateStdErr = ''
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '2.0'; Scope = 'Machine'; RegistryKey = 'm1' }
        )
        $legacyResult = Invoke-SUPackageUpdate -Package $packageMachine -Config $legacy
        Assert-True ($legacyResult.Status -eq 'failed' -and $legacyResult.ErrorCode -eq 'version_not_changed') 'Legacy mode must keep user-scope ARP verification and --scope user.'
        Assert-True ($global:SUWingetTestMock.UpdateCalls[0].ArgumentList -match '--scope user') 'Legacy mode must always pass --scope user.'
        Assert-True ((Get-SUInstalledVersionForPackage -Package $packageMachine -Config $admin) -eq '2.0') 'Admin machine ARP lookup must select machine version.'
        Assert-True ((Get-SUInstalledVersionForPackage -Package $packageUnknown -Config $admin) -eq '2.0') 'Admin unknown ARP lookup must merge scopes.'
        Assert-True ((Get-SUInstalledVersionForPackage -Package $packageMachine -Config $legacy) -eq '1.0') 'Legacy ARP lookup must only use user scope.'
    }

    Invoke-TestCase 'Argument quoting and process capture timeout/error paths' {
        Set-ModuleFunction 'Invoke-SUProcessCapture' $originalCapture
        Assert-True ((ConvertTo-SUQuotedArgument -Value 'simple') -eq 'simple') 'Simple argument should stay unquoted.'
        Assert-True ((ConvertTo-SUQuotedArgument -Value '') -eq '""') 'Empty argument should be quoted.'
        Assert-True ((ConvertTo-SUQuotedArgument -Value 'a b') -eq '"a b"') 'Space argument should be quoted.'
        Assert-True ((ConvertTo-SUQuotedArgument -Value 'a"b') -eq '"a\"b"') 'Embedded quote was not escaped.'
        Assert-True ((ConvertTo-SUQuotedArgument -Value 'a b\') -eq '"a b\\"') 'Trailing backslash was not doubled.'
        Assert-True ((ConvertTo-SUQuotedArgument -Value 'C:\dir\') -eq 'C:\dir\') 'Unquoted trailing backslash should stay unchanged.'
        $joined = ConvertTo-SUArgumentString -Arguments @('upgrade', '--id', 'Some App', 'a"b')
        Assert-True ($joined -eq 'upgrade --id "Some App" "a\"b"') "Argument string quoting wrong: $joined"

        $ps = (Get-Command 'powershell.exe').Source
        $fixture = Join-Path $tempRoot 'echo-args.ps1'
        $fixtureText = @(
            'param([string]$First = "", [string]$Second = "", [string]$Third = "", [int]$Exit = 0, [switch]$EmitStderr)',
            'Write-Output ("FIRST=" + $First)',
            'Write-Output ("SECOND=" + $Second)',
            'Write-Output ("THIRD=" + $Third)',
            'if ($EmitStderr) { [Console]::Error.WriteLine("ERR-LINE") }',
            'exit $Exit'
        ) -join "`r`n"
        [IO.File]::WriteAllText($fixture, $fixtureText, (New-Object Text.UTF8Encoding($false)))

        $capture = Invoke-SUProcessCapture -FilePath $ps -Arguments @(
            '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $fixture,
            '-First', 'hello world', '-Second', 'two  spaces', '-Third', 'simple-value'
        ) -TimeoutSeconds 30
        Assert-True (-not $capture.TimedOut -and $capture.ExitCode -eq 0) "Fixture process failed: $($capture.Combined)"
        Assert-True ($capture.StdOut -match 'FIRST=hello world') 'Quoted argument with spaces was not preserved.'
        Assert-True ($capture.StdOut -match 'SECOND=two  spaces') 'Multiple internal spaces were not preserved.'
        Assert-True ($capture.StdOut -match 'THIRD=simple-value') 'Third argument was not preserved.'
        Assert-True ([string]::IsNullOrEmpty([string]$capture.Error)) 'Successful capture should not report an error.'
        $leftover = @(Get-ChildItem -LiteralPath (Get-SUPath 'temp') -Filter 'capture-*' -ErrorAction SilentlyContinue)
        Assert-True ($leftover.Count -eq 0) 'Successful capture should clean its temp files.'

        $capture = Invoke-SUProcessCapture -FilePath $ps -Arguments @(
            '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $fixture,
            '-Exit', '7', '-EmitStderr'
        ) -TimeoutSeconds 30
        Assert-True ($capture.ExitCode -eq 7) "Non-zero exit code not preserved, got $($capture.ExitCode)."
        Assert-True ($capture.StdErr -match 'ERR-LINE') 'Stderr was not captured.'

        $missing = Join-Path $tempRoot 'definitely-missing-tool.exe'
        $failed = Invoke-SUProcessCapture -FilePath $missing -Arguments @('x') -TimeoutSeconds 5
        Assert-True ($null -eq $failed.ExitCode -and -not $failed.TimedOut) 'Process start failure should return a failed capture object.'
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$failed.Error)) 'Process start failure should carry an error message.'
        $leftover = @(Get-ChildItem -LiteralPath (Get-SUPath 'temp') -Filter 'capture-*' -ErrorAction SilentlyContinue)
        Assert-True ($leftover.Count -eq 0) 'Failed process start should not leave temp files.'

        $timedOut = $null
        try {
            $timedOut = Invoke-SUProcessCapture -FilePath $ps -Arguments @(
                '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 20'
            ) -TimeoutSeconds 1
            Assert-True ($timedOut.TimedOut -and $timedOut.LeakingProcess) 'Slow process should time out and report leaking process.'
            Assert-True ($null -eq $timedOut.ExitCode -and $timedOut.ProcessId -gt 0) 'Timed-out capture should have no exit code and keep ProcessId.'
        }
        finally {
            if ($null -ne $timedOut -and $timedOut.ProcessId -gt 0) {
                Stop-Process -Id ([int]$timedOut.ProcessId) -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Write-Host ("All Winget tests passed: " + $script:Passed)
}
finally {
    Set-ModuleFunction 'Invoke-SUProcessCapture' $originalCapture
    Set-ModuleFunction 'Get-SUWingetExecutable' $originalExecutable
    Set-ModuleFunction 'Get-SUWingetUpgrades' $originalUpgrades
    Set-ModuleFunction 'Get-SUArpEntries' $originalArp
    Set-ModuleFunction 'Get-SUWingetPackageInfo' $originalPackageInfo
    & $script:Module { Remove-Item -Path 'function:Start-SUWingetProcess' -ErrorAction SilentlyContinue }
    Remove-Variable -Name SUWingetTestMock -Scope Global -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
