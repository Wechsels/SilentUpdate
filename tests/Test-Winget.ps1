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
$originalHostArchitecture = Get-ModuleFunctionBody 'Get-SUHostArchitecture'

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
            Publisher = ''; SignatureVerified = $true; SilentCapability = 'manifest'
        }
    }
    return $info
}

function Initialize-MockState {
    $global:SUWingetTestMock = @{
        Calls = New-Object 'System.Collections.Generic.List[object]'
        Responses = New-Object 'System.Collections.Generic.Queue[object]'
        UpdateCalls = New-Object 'System.Collections.Generic.List[object]'
        UpdateStdOut = ''
        UpdateStdErr = ''
        UpdateExitCode = 0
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
function New-ShowText {
    param(
        [string]$Name = 'Example',
        [string]$Id = 'Example.App',
        [string]$Version = '2.0',
        [string]$Publisher = 'Contoso',
        [string]$InstallerType = 'msi',
        [string]$Hash = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        [string]$StoreId = '',
        [string]$Extra = ''
    )
    $lines = @(
        "Found $Name [$Id]",
        "Version: $Version",
        "Publisher: $Publisher"
    )
    if (-not [string]::IsNullOrWhiteSpace($StoreId)) { $lines += "Store Product Id: $StoreId" }
    if (-not [string]::IsNullOrWhiteSpace($InstallerType)) {
        $lines += 'Installer:'
        $lines += "  Installer Type: $InstallerType"
        if (-not [string]::IsNullOrWhiteSpace($Hash)) { $lines += "  Installer SHA256: $Hash" }
    }
    if (-not [string]::IsNullOrWhiteSpace($Extra)) { $lines += $Extra }
    return ($lines -join "`n")
}

try {
    Set-ModuleFunction 'Invoke-SUProcessCapture' $mockCapture
    Set-ModuleFunction 'Get-SUWingetExecutable' $mockExecutable

    Invoke-TestCase 'Test-SUPackageFilter source, exclusion priority, includeIds and old config' {
        $config = Get-SUDefaultConfig
        $config.winget.excludedSources = @('msstore')
        $config.winget.excludeIds = @('Microsoft.VCRedist.*')
        $config.winget.excludeNamePatterns = @('(?i)\b(driver|firmware)\b')

        $reason = Test-SUPackageFilter -Config $config -Id 'Google.Chrome' -Name 'Google Chrome' -Source 'winget'
        Assert-PassReason $reason 'Normal winget package should pass.'

        $reason = Test-SUPackageFilter -Config $config -Id 'Google.Chrome' -Name 'Google Chrome' -Source 'msstore'
        Assert-True ($reason -is [string] -and $reason -eq 'excluded_source') "Excluded source returned '$reason'."

        $configMs = Get-SUDefaultConfig
        $configMs.winget.sources = @('winget', 'msstore')
        $configMs.winget.excludedSources = @()
        $reason = Test-SUPackageFilter -Config $configMs -Id '9NBLGGH4R32N' -Name 'Feedback Hub' -Source 'msstore'
        Assert-PassReason $reason 'Enabled msstore source should pass source filtering.'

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
        Assert-True ($parsed[0].Id -eq 'Git.Git' -and $parsed[0].Source -eq 'winget') 'Source column not parsed.'
        Assert-True ($parsed[1].Name -eq $cjkName -and $parsed[1].Available -eq 'Unknown') 'CJK row with Unknown available parsed incorrectly.'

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

    Invoke-TestCase 'ARP scope resolution handles versioned names, ambiguity and system entries' {
        $arp = @(
            [pscustomobject]@{ DisplayName = 'WinRAR 7.23 (64-bit)'; DisplayVersion = '7.23.0'; Scope = 'Machine'; RegistryKey = 'WinRAR archiver'; Publisher = 'win.rar GmbH' },
            [pscustomobject]@{ DisplayName = 'lolPing 0.5.1'; DisplayVersion = '0.5.1'; Scope = 'Machine'; RegistryKey = 'lolping'; Publisher = 'Danrui Meng' },
            [pscustomobject]@{ DisplayName = 'Both App'; DisplayVersion = '1.0.0'; Scope = 'User'; RegistryKey = 'u2' },
            [pscustomobject]@{ DisplayName = 'Both App'; DisplayVersion = '1.0.0'; Scope = 'Machine'; RegistryKey = 'm2' },
            [pscustomobject]@{ DisplayName = 'VC Runtime'; DisplayVersion = '1.0.0'; Scope = 'Machine'; RegistryKey = 'sys'; SystemComponent = 1 },
            [pscustomobject]@{ DisplayName = 'VC Runtime'; DisplayVersion = '1.0.0'; Scope = 'User'; RegistryKey = 'usr' }
        )
        $winrar = [pscustomobject]@{ Name = 'WinRAR 7.23 (64-bit)'; Version = '7.23.0' }
        Assert-True ((Resolve-SUPackageScope -Package $winrar -ArpEntries $arp) -eq 'Machine') 'WinRAR machine scope was not resolved.'
        $winrarRenamed = [pscustomobject]@{ Name = 'WinRAR 7.30 (64-bit)'; Version = '7.30.0' }
        Assert-True ((Resolve-SUPackageScope -Package ([pscustomobject]@{ Name = 'WinRAR 7.23 (64-bit)'; Version = '7.23.0' }) -ArpEntries $arp) -eq 'Machine') 'Version-suffixed display name should resolve by exact match.'
        $lolping = [pscustomobject]@{ Name = 'lolPing 0.6.1'; Version = '0.6.1' }
        Assert-True ((Resolve-SUPackageScope -Package $lolping -ArpEntries $arp) -eq 'Machine') 'Renamed version-suffixed package should resolve by normalized match.'
        $both = [pscustomobject]@{ Name = 'Both App'; Version = '1.0.0' }
        Assert-True ((Resolve-SUPackageScope -Package $both -ArpEntries $arp) -eq 'Unknown') 'Ambiguous scope should stay Unknown.'
        $vc = [pscustomobject]@{ Name = 'VC Runtime'; Version = '1.0.0' }
        Assert-True ((Resolve-SUPackageScope -Package $vc -ArpEntries $arp) -eq 'User') 'Non-system ARP entry should beat SystemComponent entry.'
        $none = [pscustomobject]@{ Name = 'Missing App'; Version = '1.0.0' }
        Assert-True ((Resolve-SUPackageScope -Package $none -ArpEntries $arp) -eq 'Unknown') 'Missing ARP entry should be Unknown.'
    }

    Invoke-TestCase 'Package info verifies identity, source, publisher, hash, silent capability and msstore' {
        $config = Get-SUDefaultConfig
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -InstallerType 'inno' -Hash ('a' * 64)))
        $pkg = New-DiscoveryPackage -Name 'Example' -Id 'Example.App' -Version '1.0' -Available '2.0'
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True ($info.Ok -and $info.Applicable -and $info.SilentSafe -and @($info.InstallerTypes).Count -eq 1) 'Valid show output should be silent-safe.'
        Assert-True ($info.IdVerified -and $info.PublisherVerified -and $info.SignatureVerified -and $info.SourceVerified) 'Valid show output should verify identity, publisher, signature and source.'
        $callText = $global:SUWingetTestMock.Calls[0].Arguments -join ' '
        Assert-True ($callText -match '--id Example\.App --exact --version 2\.0 --source winget --accept-source-agreements') "Show args missing exact identity/source: $callText"
        Assert-True ($callText -match '--disable-interactivity' -and $callText -notmatch '(?i)install|--ignore-security-hash') 'Show must be read-only and never ignore hashes.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -InstallerType 'exe'))
        $configExe = Get-SUDefaultConfig
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $configExe
        Assert-True ($info.Ok -and $info.Applicable -and -not $info.SilentSafe -and $info.SilentCapability -eq 'unverified_exe') 'Generic exe without silent evidence should be unverified, not guessed safe.'

        $recordHash = 'fd96b506f92e06f5875734f7804ac8352058b892e547f6809f5c9946b83730b5'
        $winrarPkg = New-DiscoveryPackage -Name 'WinRAR 7.23 (64-bit)' -Id 'RARLab.WinRAR' -Version '7.23.0' -Available '7.30.0'
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'WinRAR' -Id 'RARLab.WinRAR' -Version '7.30.0' -Publisher 'win.rar GmbH' -InstallerType 'exe' -Hash $recordHash -Extra '  Installer Url: https://www.rarlab.com/rar/winrar-x64-730.exe'))
        $info = Get-SUWingetPackageInfo -Package $winrarPkg -Config $configExe
        Assert-True ($info.Ok -and $info.SilentSafe -and $info.SilentCapability -eq 'verified_record') 'Reviewed WinRAR 7.30.0 manifest record should confirm silent capability.'
        Assert-True ([string]$info.SilentEvidence -match 'github\.com/microsoft/winget-pkgs/.+RARLab\.WinRAR\.installer\.yaml') 'Known capability should expose its public manifest evidence link.'

        $winrarUnknown = New-DiscoveryPackage -Name 'WinRAR 7.23 (64-bit)' -Id 'RARLab.WinRAR' -Version '7.23.0' -Available '7.31.0'
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'WinRAR' -Id 'RARLab.WinRAR' -Version '7.31.0' -Publisher 'win.rar GmbH' -InstallerType 'exe' -Hash $recordHash))
        $info = Get-SUWingetPackageInfo -Package $winrarUnknown -Config $configExe
        Assert-True ($info.Ok -and -not $info.SilentSafe -and $info.SilentCapability -eq 'unverified_exe') 'Unknown WinRAR version must not inherit silent approval.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'WinRAR' -Id 'RARLab.WinRAR' -Version '7.30.0' -Publisher 'win.rar GmbH' -InstallerType 'exe' -Hash ('b' * 64)))
        $info = Get-SUWingetPackageInfo -Package $winrarPkg -Config $configExe
        Assert-True ($info.Ok -and $info.SignatureVerified -and -not $info.SilentSafe -and $info.SilentCapability -eq 'unverified_exe') 'Mismatched hash must not inherit silent approval.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'WinRAR' -Id 'RARLab.WinRAR' -Version '7.30.0' -Publisher 'Other Publisher' -InstallerType 'exe' -Hash $recordHash))
        $info = Get-SUWingetPackageInfo -Package $winrarPkg -Config $configExe
        Assert-True ($info.Ok -and -not $info.SilentSafe -and $info.SilentCapability -eq 'unverified_exe') 'Mismatched publisher must not inherit silent approval.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -InstallerType 'exe' -Extra '  Silent Switches: /S'))
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $configExe
        Assert-True ($info.Ok -and $info.SilentSafe -and $info.SilentCapability -eq 'manifest') 'Generic exe with explicit silent switches should be safe.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -InstallerType 'exe'))
        $configExeAllowed = Get-SUDefaultConfig
        $configExeAllowed.winget.allowedSilentInstallerTypes = @('exe')
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $configExeAllowed
        Assert-True ($info.Ok -and $info.SilentSafe) 'Explicitly allowed exe type should be safe.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -InstallerType 'null'))
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True ($info.Ok -and -not $info.SilentSafe) 'Null installer type must be unsafe.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -InstallerType 'msi' -Hash ''))
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True (-not $info.Ok -and $info.Error -eq 'signature_unverified') "Missing installer hash must fail verification, got $($info.Error)"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Id 'Other.App' -InstallerType 'msi'))
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True (-not $info.Ok -and $info.Error -eq 'id_mismatch') "ID mismatch must fail verification, got $($info.Error)"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Version '9.9' -InstallerType 'msi'))
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True (-not $info.Ok -and $info.Error -eq 'version_mismatch') "Version mismatch must fail verification, got $($info.Error)"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Publisher '' -InstallerType 'msi'))
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True (-not $info.Ok -and $info.Error -eq 'publisher_missing') "Missing publisher must fail verification, got $($info.Error)"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'No applicable installer found.')
        $info = Get-SUWingetPackageInfo -Package $pkg -Config $config
        Assert-True (-not $info.Applicable -and $info.Ok) 'No-applicable-installer output should be recognized as applicable=false.'

        $msConfig = Get-SUDefaultConfig
        $msConfig.winget.sources = @('winget', 'msstore')
        $msConfig.winget.excludedSources = @()
        $msPkg = New-DiscoveryPackage -Name 'Feedback Hub' -Id '9NBLGGH4R32N' -Version 'Unknown' -Available 'Unknown' -Source 'msstore'
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'Feedback Hub' -Id '9NBLGGH4R32N' -Version 'Unknown' -Publisher 'Microsoft Corporation' -InstallerType 'msstore' -Hash '' -StoreId '9NBLGGH4R32N'))
        $info = Get-SUWingetPackageInfo -Package $msPkg -Config $msConfig
        Assert-True ($info.Ok -and $info.Applicable -and $info.SilentSafe -and $info.SignatureVerified -and $info.SilentCapability -eq 'store') 'Official msstore package should be verified and silent-safe.'
        $callText = $global:SUWingetTestMock.Calls[0].Arguments -join ' '
        Assert-True ($callText -match '--id 9NBLGGH4R32N --exact --source msstore') "msstore show args wrong: $callText"
        Assert-True ($callText -notmatch '--version') 'Unknown store version must not be passed to winget show.'
        Assert-True ($callText -notmatch '--accept-source-agreements') 'Non-winget show must not accept source agreements automatically.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdErr 'You must accept the source agreements before using this source. 0x8A15000B')
        $info = Get-SUWingetPackageInfo -Package $msPkg -Config $msConfig
        Assert-True (-not $info.Ok -and $info.Error -eq 'agreement_required') "Non-winget show agreement prompt must fail as agreement_required, got $($info.Error)"

        Initialize-MockState
        $genericPkg = New-DiscoveryPackage -Name 'Generic Tool' -Id 'Vendor.GenericTool' -Version '1.0' -Available '2.0'
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'Generic Tool' -Id 'Vendor.GenericTool' -Version '2.0' -Publisher 'Contoso' -InstallerType 'msi' -Extra '  Installer Url: https://example.invalid/arm64-compatible/tool-x64.exe'))
        if (-not (Test-SUHostIsArm64)) {
            $info = Get-SUWingetPackageInfo -Package $genericPkg -Config $config
            Assert-True ($info.Ok -and $info.Applicable -and $info.SilentSafe) 'Installer URL substring containing arm64 must not trigger architecture rejection.'
        }

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'Generic Tool' -Id 'Vendor.GenericTool' -Version '2.0' -Publisher 'Contoso' -InstallerType 'msi' -Extra '  Architecture: arm64'))
        if (-not (Test-SUHostIsArm64)) {
            $info = Get-SUWingetPackageInfo -Package $genericPkg -Config $config
            Assert-True (-not $info.Ok -and $info.Error -eq 'architecture_mismatch') "Explicit arm64 architecture on non-ARM64 host must be rejected, got $($info.Error)"
        }

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'Visual C++' -Id 'Vendor.Generic.arm64' -Version '2.0' -Publisher 'Contoso' -InstallerType 'msi' -Extra '  Installer Url: https://example.invalid/x64/notes.txt'))
        if (-not (Test-SUHostIsArm64)) {
            $armPkg = New-DiscoveryPackage -Name 'Generic ARM Package' -Id 'Vendor.Generic.arm64' -Version '1.0' -Available '2.0'
            $info = Get-SUWingetPackageInfo -Package $armPkg -Config $config
            Assert-True (-not $info.Ok -and $info.Error -eq 'architecture_mismatch') "ARM64 package ID on non-ARM64 host must be rejected, got $($info.Error)"
        }

        Assert-True ((Resolve-SUHostArchitecture -RuntimeArchitecture 'Arm64' -MachineArchitecture 'AMD64' -FallbackArchitecture 'AMD64') -eq 'ARM64') 'Runtime OS architecture must beat x64 emulated process variables.'
        Assert-True ((Resolve-SUHostArchitecture -RuntimeArchitecture '' -MachineArchitecture 'ARM64' -FallbackArchitecture 'AMD64') -eq 'ARM64') 'Machine-level architecture must beat emulated process variables.'
        Set-ModuleFunction 'Get-SUHostArchitecture' { return 'ARM64' }
        try {
            Initialize-MockState
            Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'Visual C++' -Id 'Vendor.Generic.arm64' -Version '2.0' -Publisher 'Contoso' -InstallerType 'msi' -Extra '  Installer Url: https://example.invalid/arm64/notes.txt'))
            $info = Get-SUWingetPackageInfo -Package ([pscustomobject]@{ Name = 'ARM Package'; Id = 'Vendor.Generic.arm64'; Version = '1.0'; Available = '2.0'; Source = 'winget' }) -Config $config
            Assert-True ($info.Ok -and $info.Applicable -and $info.SilentSafe) 'ARM64 package must be allowed on an ARM64 machine even if the process architecture is x64 emulation.'
        }
        finally {
            Set-ModuleFunction 'Get-SUHostArchitecture' $originalHostArchitecture
        }

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'Feedback Hub' -Id '9NBLGGH4R32N' -Version 'Unknown' -Publisher 'Microsoft Corporation' -InstallerType 'msstore' -Hash '' -StoreId '9DIFFERENT'))
        $info = Get-SUWingetPackageInfo -Package $msPkg -Config $msConfig
        Assert-True (-not $info.Ok -and $info.Error -eq 'store_product_id_mismatch') "Store product ID mismatch must fail, got $($info.Error)"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut (New-ShowText -Name 'Feedback Hub' -Id '9NBLGGH4R32N' -Version 'Unknown' -Publisher 'Microsoft Corporation' -InstallerType 'msstore' -Hash '' -StoreId '9NBLGGH4R32N'))
        $info = Get-SUWingetPackageInfo -Package $msPkg -Config $config
        Assert-True (-not $info.Ok -and $info.Error -eq 'source_not_allowed') "Disabled source must fail verification, got $($info.Error)"
    }

    Invoke-TestCase 'Upgrade plan handles machine authorization, publisher checks, msstore and old config' {
        Set-ModuleFunction 'Get-SUWingetUpgrades' $mockUpgrades
        Set-ModuleFunction 'Get-SUArpEntries' $mockArp
        Set-ModuleFunction 'Get-SUWingetPackageInfo' $mockPackageInfo

        Initialize-MockState
        $planConfig = Get-SUDefaultConfig
        $planConfig.winget.excludedSources = @('msstore')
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
                Publisher = ''; SignatureVerified = $true; SilentCapability = 'unverified_exe'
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
        $oldPlanConfig.winget.excludedSources = @('msstore')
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
        $noMachineAuth = Get-SUDefaultConfig
        $noMachineAuth.winget.onlyUserScope = $false
        $noMachineAuth.winget.skipUnknownScope = $false
        $noMachineAuth.elevation.enabled = $false
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; ErrorCode = $null; ErrorText = $null; ExitCode = 0
            Packages = @((New-DiscoveryPackage -Name 'Machine App' -Id 'Allowed.Machine' -Version '1.0' -Available '2.0'))
        }
        $global:SUWingetTestMock.Arp = @([pscustomobject]@{ DisplayName = 'Machine App'; DisplayVersion = '1.0'; Scope = 'Machine'; RegistryKey = 'm1' })
        $plan = Get-SUUpgradePlan -Config $noMachineAuth
        Assert-True (@($plan.Eligible).Count -eq 0) 'Machine scoped update must still require elevation authorization even when onlyUserScope=false.'
        Assert-True (@($plan.Skipped)[0].ReasonCode -eq 'scope_machine') 'Unauthorized machine candidate must be reported as scope_machine.'

        Initialize-MockState
        $pubConfig = Get-SUDefaultConfig
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; ErrorCode = $null; ErrorText = $null; ExitCode = 0
            Packages = @((New-DiscoveryPackage -Name 'Pub App' -Id 'Vendor.PubApp' -Version '1.0' -Available '2.0'))
        }
        $global:SUWingetTestMock.Arp = @([pscustomobject]@{ DisplayName = 'Pub App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1'; Publisher = 'Real Vendor' })
        $global:SUWingetTestMock.InfoById = @{
            'Vendor.PubApp' = [pscustomobject]@{
                Ok = $true; Applicable = $true; InstallerTypes = @('msi'); SilentSafe = $true; Error = $null; ProcessId = 1
                Publisher = 'Impostor Vendor'; SignatureVerified = $true; SilentCapability = 'manifest'
            }
        }
        $plan = Get-SUUpgradePlan -Config $pubConfig
        Assert-True (@($plan.Eligible).Count -eq 0) 'Publisher mismatch against installed ARP must reject the candidate.'
        Assert-True (@($plan.Skipped)[0].ReasonCode -eq 'inspection_failed' -and @($plan.Skipped)[0].ReasonDetail -eq 'publisher_mismatch') 'Publisher mismatch should be recorded as verification failure.'

        Initialize-MockState
        $pubScopeConfig = Get-SUDefaultConfig
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; ErrorCode = $null; ErrorText = $null; ExitCode = 0
            Packages = @((New-DiscoveryPackage -Name 'Pub App' -Id 'Vendor.PubApp' -Version '1.0' -Available '2.0'))
        }
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Pub App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1'; Publisher = 'Real Vendor, Inc.' },
            [pscustomobject]@{ DisplayName = 'Pub App'; DisplayVersion = '0.9'; Scope = 'Machine'; RegistryKey = 'm0'; Publisher = 'Residual Vendor' }
        )
        $global:SUWingetTestMock.InfoById = @{
            'Vendor.PubApp' = [pscustomobject]@{
                Ok = $true; Applicable = $true; InstallerTypes = @('msi'); SilentSafe = $true; Error = $null; ProcessId = 1
                Publisher = 'Real Vendor Inc.'; SignatureVerified = $true; SilentCapability = 'manifest'
            }
        }
        $plan = Get-SUUpgradePlan -Config $pubScopeConfig
        Assert-True (@($plan.Eligible).Count -eq 1 -and @($plan.Eligible)[0].Id -eq 'Vendor.PubApp') 'Publisher comparison must ignore residual other-scope entries and normalize punctuation/whitespace.'
        Assert-True (@($plan.All)[0].Scope -eq 'User') 'Installed version should select the matching scope before publisher comparison.'

        Initialize-MockState
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; ErrorCode = $null; ErrorText = $null; ExitCode = 0
            Packages = @((New-DiscoveryPackage -Name 'Pub App' -Id 'Vendor.PubApp' -Version '1.0' -Available '2.0'))
        }
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Pub App'; DisplayVersion = '0.9'; Scope = 'User'; RegistryKey = 'u0'; Publisher = 'Residual Vendor' },
            [pscustomobject]@{ DisplayName = 'Pub App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1'; Publisher = 'Real Vendor, Inc.' }
        )
        $global:SUWingetTestMock.InfoById = @{
            'Vendor.PubApp' = [pscustomobject]@{
                Ok = $true; Applicable = $true; InstallerTypes = @('msi'); SilentSafe = $true; Error = $null; ProcessId = 1
                Publisher = 'Real Vendor Inc'; SignatureVerified = $true; SilentCapability = 'manifest'
            }
        }
        $plan = Get-SUUpgradePlan -Config $pubScopeConfig
        Assert-True (@($plan.Eligible).Count -eq 1) 'Publisher comparison must use the installed version and not residual older ARP entries.'

        Initialize-MockState
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; ErrorCode = $null; ErrorText = $null; ExitCode = 0
            Packages = @((New-DiscoveryPackage -Name 'Pub App' -Id 'Vendor.PubApp' -Version '1.0' -Available '2.0'))
        }
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Pub App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1'; Publisher = 'Real Vendor, Inc.' }
        )
        $global:SUWingetTestMock.InfoById = @{
            'Vendor.PubApp' = [pscustomobject]@{
                Ok = $true; Applicable = $true; InstallerTypes = @('msi'); SilentSafe = $true; Error = $null; ProcessId = 1
                Publisher = 'Different Vendor Inc.'; SignatureVerified = $true; SilentCapability = 'manifest'
            }
        }
        $plan = Get-SUUpgradePlan -Config $pubScopeConfig
        Assert-True (@($plan.Eligible).Count -eq 0 -and @($plan.Skipped)[0].ReasonDetail -eq 'publisher_mismatch') 'Clearly different vendors must still be rejected after normalization.'

        Initialize-MockState
        $msPlanConfig = Get-SUDefaultConfig
        $msPlanConfig.winget.sources = @('winget', 'msstore')
        $msPlanConfig.winget.excludedSources = @()
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; ErrorCode = $null; ErrorText = $null; ExitCode = 0
            Packages = @((New-DiscoveryPackage -Name 'Feedback Hub' -Id '9NBLGGH4R32N' -Version 'Unknown' -Available 'Unknown' -Source 'msstore'))
        }
        $global:SUWingetTestMock.Arp = @()
        $global:SUWingetTestMock.InfoById = @{
            '9NBLGGH4R32N' = [pscustomobject]@{
                Ok = $true; Applicable = $true; InstallerTypes = @('msstore'); SilentSafe = $true; Error = $null; ProcessId = 1
                Publisher = 'Microsoft Corporation'; SignatureVerified = $true; SilentCapability = 'store'
            }
        }
        $plan = Get-SUUpgradePlan -Config $msPlanConfig
        Assert-True (@($plan.Eligible).Count -eq 1 -and @($plan.Eligible)[0].Id -eq '9NBLGGH4R32N') 'Enabled msstore package without ARP scope should stay eligible.'
        Assert-True (-not (@($plan.Eligible)[0].RequiresElevation)) 'msstore package must not require machine elevation.'
        Assert-True ([string](@($plan.Eligible)[0].Scope) -eq 'User') 'msstore provider scope must be declared as User so manual and automatic policy agree.'

        Initialize-MockState
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $false; Packages = @(); ErrorCode = 'winget_discovery_failed'; ErrorText = 'mock failure'; ExitCode = $null
        }
        $failedPlan = Get-SUUpgradePlan -Config $oldPlanConfig
        Assert-True (-not [bool]$failedPlan.DiscoverySucceeded -and @($failedPlan.All).Count -eq 0) 'Discovery failure must not look like zero updates.'

        $updateDef = [string](Get-Command Invoke-SUPackageUpdate).Definition
        Assert-True ($updateDef -match 'Get-SUPackageUpdateArguments') 'Update command must build scope-aware arguments.'
        $legacyArgs = @(Get-SUPackageUpdateArguments -Package ([pscustomobject]@{ Id = 'Legacy.App'; Name = 'Legacy'; Source = 'winget'; Scope = 'Machine'; FromVersion = '1'; ToVersion = '2' }) -Config (Get-SUDefaultConfig))
        $legacyArgsText = $legacyArgs -join ' '
        Assert-True ($legacyArgsText -notmatch '--scope') 'Legacy unauthorized machine update arguments must not force --scope user or machine.'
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
                Publisher = ''; SignatureVerified = $true; SilentCapability = 'unverified_exe'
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

    Invoke-TestCase 'Update arguments carry exact source/id and only pass confirmed scope' {
        Set-ModuleFunction 'Get-SUWingetUpgrades' $mockUpgrades
        Set-ModuleFunction 'Get-SUArpEntries' $mockArp
        Set-ModuleFunction 'Get-SUWingetPackageInfo' $mockPackageInfo
        Set-ModuleFunction 'Get-SUWingetExecutable' $mockExecutable
        Set-ModuleFunction 'Start-SUWingetProcess' $mockStartWingetProcess

        $legacy = Get-SUDefaultConfig
        $admin = Get-SUDefaultConfig
        $admin.elevation.enabled = $true
        $cases = @(
            @{ Name = 'legacy-machine'; Config = $legacy; Scope = 'Machine'; ExpectScope = @() },
            @{ Name = 'legacy-unknown'; Config = $legacy; Scope = 'Unknown'; ExpectScope = @() },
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
                Assert-True ($text -notmatch '--scope') "$($case.Name) must omit --scope rather than guessing, got $text"
            }
            Assert-True ($text -match '--id Case\.App --exact --version 2\.0 --source winget') "$($case.Name) missing exact identity/source: $text"
            Assert-True ($text -match '--accept-source-agreements') "$($case.Name) must keep winget source agreement flag: $text"
            Assert-True ($text -match '--silent' -and $text -notmatch '(?i)ignore-security-hash|--override|--custom') "$($case.Name) must request silent mode without overriding switches or ignoring hashes: $text"
        }

        $msArgsConfig = Get-SUDefaultConfig
        $msArgsConfig.winget.sources = @('winget', 'msstore')
        $msArgsConfig.winget.excludedSources = @()
        $msArgs = @(Get-SUPackageUpdateArguments -Package ([pscustomobject]@{
            Id = '9NBLGGH4R32N'; Name = 'Feedback Hub'; Source = 'msstore'; Scope = 'Machine'; FromVersion = 'Unknown'; ToVersion = 'Unknown'
        }) -Config $msArgsConfig)
        $msText = ConvertTo-SUArgumentString -Arguments $msArgs
        Assert-True ($msText -match '--id 9NBLGGH4R32N --exact --source msstore') "msstore args missing identity/source: $msText"
        Assert-True ($msText -notmatch '--scope' -and $msText -notmatch '--version') "msstore args must omit scope and Unknown version: $msText"
        Assert-True ($msText -match '--silent') 'msstore args must keep silent request.'
        Assert-True ($msText -notmatch '--accept-source-agreements') 'Non-winget upgrade must not accept source agreements automatically.'

        Initialize-MockState
        $injected = $false
        try {
            $null = Get-SUPackageUpdateArguments -Package ([pscustomobject]@{
                Id = 'Vendor.App'; Name = 'Vendor App'; Source = 'private'; Scope = 'User'; FromVersion = '1.0'; ToVersion = '2.0'
            }) -Config $admin
        }
        catch { $injected = $true }
        Assert-True $injected 'Unconfigured custom source must not be injected into winget arguments.'
        $injected = $false
        try {
            $null = Get-SUPackageUpdateArguments -Package ([pscustomobject]@{
                Id = 'Vendor.App'; Name = 'Vendor App'; Source = '--source'; Scope = 'User'; FromVersion = '1.0'; ToVersion = '2.0'
            }) -Config $admin
        }
        catch { $injected = $true }
        Assert-True $injected 'Option-like source value must be rejected.'

        $quotedPackage = [pscustomobject]@{
            Id = 'Vendor App "x"'; Name = 'Vendor App'; Source = 'winget'; Scope = 'Machine'
            FromVersion = '1.0 build 2'; ToVersion = '2.0 build 3'
        }
        $quotedText = ConvertTo-SUArgumentString -Arguments @(Get-SUPackageUpdateArguments -Package $quotedPackage -Config $admin)
        Assert-True ($quotedText -match '--id "Vendor App \\"x\\""') 'Package ID with quote must be quoted correctly.'
        Assert-True ($quotedText -match '--version "2\.0 build 3"') 'Package version with spaces must be quoted correctly.'
        Assert-True ($quotedText -match '--scope machine') 'Machine scope argument must be present with quoting test.'
    }

    Invoke-TestCase 'Update execution authorizes machine scope, verifies post-state and re-queries' {
        Set-ModuleFunction 'Get-SUWingetUpgrades' $mockUpgrades
        Set-ModuleFunction 'Get-SUArpEntries' $mockArp
        Set-ModuleFunction 'Get-SUWingetPackageInfo' $mockPackageInfo
        Set-ModuleFunction 'Get-SUWingetExecutable' $mockExecutable
        Set-ModuleFunction 'Start-SUWingetProcess' $mockStartWingetProcess

        $legacy = Get-SUDefaultConfig
        $admin = Get-SUDefaultConfig
        $admin.elevation.enabled = $true

        $packageMachine = [pscustomobject]@{
            Id = 'Scope.App'; Name = 'Scope App'; Source = 'winget'; Scope = 'Machine'
            FromVersion = '1.0'; ToVersion = '2.0'
        }
        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '2.0'; Scope = 'Machine'; RegistryKey = 'm1' }
        )
        $result = Invoke-SUPackageUpdate -Package $packageMachine -Config $admin
        Assert-True ($result.Status -eq 'success' -and $result.AfterVersion -eq '2.0') "Machine update should verify machine ARP and succeed, got status=$($result.Status) error=$($result.ErrorCode) after=$($result.AfterVersion)"
        Assert-True ($global:SUWingetTestMock.UpdateCalls.Count -eq 1) 'Machine update should start winget once.'
        Assert-True ($global:SUWingetTestMock.UpdateCalls[0].ArgumentList -match '--scope machine') 'Machine update must pass --scope machine.'

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '2.0'; Scope = 'User'; RegistryKey = 'u1' }
        )
        $packageUser = [pscustomobject]@{
            Id = 'Scope.App'; Name = 'Scope App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }
        $userResult = Invoke-SUPackageUpdate -Package $packageUser -Config $admin
        Assert-True ($userResult.Status -eq 'success' -and $userResult.AfterVersion -eq '2.0') 'User update should verify user ARP.'
        Assert-True ($global:SUWingetTestMock.UpdateCalls[0].ArgumentList -match '--scope user') 'User update in elevation mode must pass --scope user.'

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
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
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '2.0'; Scope = 'Machine'; RegistryKey = 'm1' }
        )
        $legacyMachine = Invoke-SUPackageUpdate -Package $packageMachine -Config $legacy
        Assert-True ($legacyMachine.Status -eq 'failed' -and $legacyMachine.ErrorCode -eq 'scope_machine') "Unauthorized machine update must be refused, got status=$($legacyMachine.Status) error=$($legacyMachine.ErrorCode)"
        Assert-True ($global:SUWingetTestMock.UpdateCalls.Count -eq 0) 'Unauthorized machine update must not start winget.'

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' }
        )
        $legacyUser = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'Scope.App'; Name = 'Scope App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }) -Config $legacy
        Assert-True ($legacyUser.Status -eq 'failed' -and $legacyUser.ErrorCode -eq 'version_not_changed') 'Unchanged user ARP version must still fail post-check.'
        Assert-True ($global:SUWingetTestMock.UpdateCalls[0].ArgumentList -match '--scope user') 'Confirmed legacy user scope must pass --scope user.'

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'lolPing 0.6.1'; DisplayVersion = '0.6.1'; Scope = 'Machine'; RegistryKey = 'lolping' },
            [pscustomobject]@{ DisplayName = 'WinRAR 7.30 (64-bit)'; DisplayVersion = '7.30.0'; Scope = 'Machine'; RegistryKey = 'WinRAR archiver' }
        )
        $lolResult = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'darrenprx.lolPing'; Name = 'lolPing 0.5.1'; Source = 'winget'; Scope = 'Machine'
            FromVersion = '0.5.1'; ToVersion = '0.6.1'
        }) -Config $admin
        Assert-True ($lolResult.Status -eq 'success' -and $lolResult.AfterVersion -eq '0.6.1') "Versioned display name changed by update should verify, got status=$($lolResult.Status) after=$($lolResult.AfterVersion)"
        $winrarResult = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'RARLab.WinRAR'; Name = 'WinRAR 7.23 (64-bit)'; Source = 'winget'; Scope = 'Machine'
            FromVersion = '7.23.0'; ToVersion = '7.30.0'
        }) -Config $admin
        Assert-True ($winrarResult.Status -eq 'success' -and $winrarResult.AfterVersion -eq '7.30.0') "WinRAR display name version change should verify, got status=$($winrarResult.Status) after=$($winrarResult.AfterVersion)"

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @()
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut "Name Id Version Available`n-----------------------`nFoo App Foo.App 1.0 2.0`nBar App Bar.App 2.0`n")
        $fallbackResult = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'Bar.App'; Name = 'Bar App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }) -Config $legacy
        Assert-True ($fallbackResult.Status -eq 'success' -and $fallbackResult.AfterVersion -eq '2.0') "Missing ARP row should be re-queried via winget list, got status=$($fallbackResult.Status) error=$($fallbackResult.ErrorCode) after=$($fallbackResult.AfterVersion)"
        Assert-True ($global:SUWingetTestMock.Calls.Count -eq 1) 'Post-check should use one read-only winget list query.'
        $listArgs = $global:SUWingetTestMock.Calls[0].Arguments -join ' '
        Assert-True ($listArgs -match '^list --id Bar\.App --exact --source winget --accept-source-agreements' -and $listArgs -notmatch '(?i)install|upgrade|--silent') "Post-check query must be read-only list for exact ID: $listArgs"

        $msConfig = Get-SUDefaultConfig
        $msConfig.winget.sources = @('winget', 'msstore')
        $msConfig.winget.excludedSources = @()
        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @()
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'No installed package found matching input criteria.')
        $msPackage = [pscustomobject]@{
            Id = '9NBLGGH4R32N'; Name = 'Feedback Hub'; Source = 'msstore'; Scope = 'Unknown'
            FromVersion = 'Unknown'; ToVersion = 'Unknown'
        }
        $msResult = Invoke-SUPackageUpdate -Package $msPackage -Config $msConfig
        Assert-True ($msResult.Status -eq 'failed' -and $msResult.ErrorCode -eq 'version_unverified') "msstore update with no ARP version must not trust output text by default, got status=$($msResult.Status) error=$($msResult.ErrorCode)"
        Assert-True ($global:SUWingetTestMock.UpdateCalls[0].ArgumentList -match '--source msstore' -and $global:SUWingetTestMock.UpdateCalls[0].ArgumentList -notmatch '--scope') 'msstore update must target source msstore without guessing scope.'

        $msConfig.winget.allowOutputOnlyVerification = $true
        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @()
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'No installed package found matching input criteria.')
        $msCompatResult = Invoke-SUPackageUpdate -Package $msPackage -Config $msConfig
        Assert-True ($msCompatResult.Status -eq 'success' -and $msCompatResult.Verification -eq 'winget_output') "Explicit low-confidence opt-in should allow winget output verification, got status=$($msCompatResult.Status) error=$($msCompatResult.ErrorCode)"

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Done'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @()
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'Name Id Version Available`n-----------------------')
        $unverified = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'Ghost.App'; Name = 'Ghost App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }) -Config $legacy
        Assert-True ($unverified.Status -eq 'failed' -and $unverified.ErrorCode -eq 'version_unverified') "Unverifiable post-state without success text should fail, got $($unverified.ErrorCode)"

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @()
        $excludedResult = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'Microsoft.VCRedist.2015+.arm64'; Name = 'VCRedist'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }) -Config $legacy
        Assert-True ($excludedResult.Status -eq 'failed' -and $excludedResult.ErrorCode -eq 'excluded_id') "Excluded package must be refused at execution, got $($excludedResult.ErrorCode)"
        Assert-True ($global:SUWingetTestMock.UpdateCalls.Count -eq 0) 'Excluded package must not start winget.'

        Initialize-MockState
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Scope App'; DisplayVersion = '2.0'; Scope = 'Machine'; RegistryKey = 'm1' }
        )
        Assert-True ((Get-SUInstalledVersionForPackage -Package $packageMachine -Config $admin) -eq '2.0') 'Admin machine ARP lookup must select machine version.'
        Assert-True ((Get-SUInstalledVersionForPackage -Package $packageUnknown -Config $admin) -eq '2.0') 'Admin unknown ARP lookup must merge scopes.'
    }

    Invoke-TestCase 'Post-update winget list parser handles 3/4/5 columns, msstore and localization' {
        Set-ModuleFunction 'Invoke-SUProcessCapture' $mockCapture
        Set-ModuleFunction 'Get-SUWingetExecutable' $mockExecutable
        $listConfig = Get-SUDefaultConfig
        $listConfig.winget.sources = @('winget', 'msstore')
        $listConfig.winget.excludedSources = @()

        $fiveColumns = @(
            'Name                Id              Version   Available  Source',
            '-----------------------------------------------------------------------',
            'WinRAR 7.30 (64-bit) RARLab.WinRAR   7.30.0    7.31.0     winget',
            'Store App Name      9NBLGGH4R32N    1.2.3.4   1.2.4.5    msstore',
            'Other App           Foo.App.Extra   9.9.9     10.0.0     winget'
        ) -join "`n"
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $fiveColumns)
        $msPackage = [pscustomobject]@{ Id = '9NBLGGH4R32N'; Name = 'Store App Name'; Source = 'msstore' }
        $version = Get-SUWingetListInstalledVersion -Package $msPackage -Config $listConfig
        Assert-True ($version -eq '1.2.3.4') "Five-column msstore row with non-empty Available should parse exact ID, got '$version'."
        $listArgs = $global:SUWingetTestMock.Calls[0].Arguments -join ' '
        Assert-True ($listArgs -match '^list --id 9NBLGGH4R32N --exact --source msstore' -and $listArgs -notmatch '--accept-source-agreements') "msstore list must stay read-only and not accept source agreements: $listArgs"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $fiveColumns)
        $partialPackage = [pscustomobject]@{ Id = 'Foo.App'; Name = 'Other App'; Source = 'winget' }
        $version = Get-SUWingetListInstalledVersion -Package $partialPackage -Config $listConfig
        Assert-True ($null -eq $version) "Partial ID must not match Foo.App.Extra, got '$version'."

        $fourColumns = @(
            'Name       Id       Version  Available',
            '----------------------------------------',
            'Bar.App    Bar.App  2.0      3.0',
            'Bar App    Bar.App  2.1      3.1'
        ) -join "`n"
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $fourColumns)
        $barPackage = [pscustomobject]@{ Id = 'Bar.App'; Name = 'Bar App'; Source = 'winget' }
        $version = Get-SUWingetListInstalledVersion -Package $barPackage -Config $listConfig
        Assert-True ($version -eq '2.1') "Four-column rows with non-empty Available and ID-like names should parse exact ID, got '$version'."

        $cjkHeader = Convert-EscapedText '\u540D\u79F0    ID    \u7248\u672C    \u53EF\u7528    \u6E90'
        $cjkApp = Convert-EscapedText '\u5E94\u7528\u4E00'
        $cjkUnknown = Convert-EscapedText '\u672A\u77E5'
        $localized = @(
            $cjkHeader,
            '--------------------------------------------------------------',
            "$cjkApp    9NCBCSZSJRSB    3.0    4.0    msstore",
            "Other App    9NKSQGP7F2NH    $cjkUnknown    4.0    msstore"
        ) -join "`n"
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $localized)
        $version = Get-SUWingetListInstalledVersion -Package ([pscustomobject]@{ Id = '9NCBCSZSJRSB'; Name = $cjkApp; Source = 'msstore' }) -Config $listConfig
        Assert-True ($version -eq '3.0') "Localized five-column row should parse exact multi-language ID, got '$version'."
        Assert-True ($null -eq (Get-SUWingetListInstalledVersion -Package ([pscustomobject]@{ Id = '9NKSQGP7F2NH'; Name = 'Other App'; Source = 'msstore' }) -Config $listConfig)) 'Localized Unknown version should produce no version.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut "Name     Id              Version`nSingle App    Vendor.Single    1.5")
        $version = Get-SUWingetListInstalledVersion -Package ([pscustomobject]@{ Id = 'Vendor.Single'; Name = 'Single App'; Source = 'winget' }) -Config $listConfig
        Assert-True ($version -eq '1.5') "Three-column row without Available should parse version, got '$version'."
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
            Assert-True ($timedOut.TimedOut -and -not $timedOut.LeakingProcess) 'Slow process should time out and be terminated.'
            Assert-True ($null -eq $timedOut.ExitCode -and $null -eq $timedOut.ProcessId) 'Killed timed-out capture should have no exit code and no leaking ProcessId.'
        }
        finally {
            if ($null -ne $timedOut -and $timedOut.ProcessId -gt 0) {
                Stop-Process -Id ([int]$timedOut.ProcessId) -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Invoke-TestCase 'Progress parser converts unambiguous byte sizes and rejects unsupported units' {
        Set-SUProgressMode -Enabled:$false
        $bar = ([string][char]0x2588) * 8
        $state = New-SUWingetProgressState -PackageId 'Demo.App' -Name 'Demo App' -Index 1 -Total 1
        Update-SUWingetProgressLine -State $state -Line ($bar + ' 23.1 MB / 30.1 MB')
        Assert-True ($state.Phase -eq 'downloading' -and $state.Indeterminate -eq $false -and [int]$state.Percent -eq 76) "Byte progress MB/MB should convert to 76%, got phase=$($state.Phase) indeterminate=$($state.Indeterminate) percent=$($state.Percent)."
        $state = New-SUWingetProgressState -PackageId 'Demo.App' -Name 'Demo App'
        Update-SUWingetProgressLine -State $state -Line ($bar + ' 1024 KB / 2.00 MB')
        Assert-True ($state.Indeterminate -eq $false -and [int]$state.Percent -eq 50) "Byte progress KB->MB should convert using binary units, got percent=$($state.Percent)."
        $state = New-SUWingetProgressState -PackageId 'Demo.App' -Name 'Demo App'
        Update-SUWingetProgressLine -State $state -Line ($bar + ' 0.00 B / 305 MB')
        Assert-True ($state.Indeterminate -eq $false -and [int]$state.Percent -eq 0) 'Zero byte progress should be a valid 0%.'
        $state = New-SUWingetProgressState -PackageId 'Demo.App' -Name 'Demo App'
        Update-SUWingetProgressLine -State $state -Line ($bar + ' 305 MB / 305 MB')
        Assert-True ($state.Indeterminate -eq $false -and [int]$state.Percent -eq 100) 'Completed byte progress should clamp to 100%.'
        foreach ($invalid in @(
            ($bar + ' 23.1 M / 30.1 M'),
            ($bar + ' 23.1 MB / 0 MB'),
            ($bar + ' 0.00 B / 0.00 B'),
            ($bar + ' 1.2 GiB / 2.4 GiB'),
            ($bar + ' 23.1 MB / 30.1 MB trailing')
        )) {
            $state = New-SUWingetProgressState -PackageId 'Demo.App' -Name 'Demo App'
            Update-SUWingetProgressLine -State $state -Line $invalid
            Assert-True ($state.Indeterminate -eq $true -and $null -eq $state.Percent) "Unsupported or ambiguous byte size must stay indeterminate: $invalid -> percent=$($state.Percent)."
        }
        $state = New-SUWingetProgressState -PackageId 'Demo.App' -Name 'Demo App'
        Update-SUWingetProgressLine -State $state -Line 'Downloading Demo App'
        Update-SUWingetProgressLine -State $state -Line 'Successfully verified installer hash'
        Assert-True ($state.Phase -eq 'downloading' -and $state.Indeterminate -eq $true) "Hash verification before install must not report installing, got phase=$($state.Phase)."
        Update-SUWingetProgressLine -State $state -Line 'Starting package install...'
        Assert-True ($state.Phase -eq 'installing' -and $state.Indeterminate -eq $true) "Starting package install should report installing, got phase=$($state.Phase)."
        Update-SUWingetProgressLine -State $state -Line 'Successfully installed'
        Assert-True ($state.Phase -eq 'verifying' -and $state.Indeterminate -eq $true) "Completed install should still report verifying, got phase=$($state.Phase)."
    }

    Invoke-TestCase 'Error summary ignores WinGet license notices and keeps real failures' {
        $noticeOnly = @'
Found ClassIn [EEO.ClassIn] version 6.0.11.3101
This application is licensed to you by its owner.
Microsoft is not responsible for, nor does it grant any licenses to, third-party packages.
Downloading https://download.eeo.cn/client/classin_win_install_6.0.11.3101_x64.exe
Successfully verified installer hash
Successfully installed
'@
        $summary = Get-SUErrorSummary -Text $noticeOnly
        Assert-True ([string]::IsNullOrEmpty($summary)) "License notices alone must not be reported as an error: [$summary]."
        $withError = $noticeOnly + "`r`nInstaller failed with exit code 0x80070005"
        $summary = Get-SUErrorSummary -Text $withError
        Assert-True ($summary -match '0x80070005' -and $summary -notmatch 'licensed to you') "Real installer failure must survive without the notice: [$summary]."
        $localized = (Convert-EscapedText '\u6B64\u5E94\u7528\u7A0B\u5E8F\u7531\u5176\u6240\u6709\u8005\u6388\u6743\u7ED9\u4F60\u3002') + "`r`n" +
            (Convert-EscapedText 'Microsoft \u5BF9\u7B2C\u4E09\u65B9\u7A0B\u5E8F\u5305\u6982\u4E0D\u8D1F\u8D23\uFF0C\u4E5F\u4E0D\u5411\u7B2C\u4E09\u65B9\u7A0B\u5E8F\u5305\u6388\u4E88\u4EFB\u4F55\u8BB8\u53EF\u8BC1\u3002') + "`r`n" +
            (Convert-EscapedText '\u5B89\u88C5\u7A0B\u5E8F\u5931\u8D25\uFF0C\u9519\u8BEF\u4EE3\u7801 0x80070643')
        $summary = Get-SUErrorSummary -Text $localized
        Assert-True ($summary -match '0x80070643' -and $summary -notmatch '\u6388\u6743\u7ED9\u4F60') "Localized notice must be filtered and the real failure kept: [$summary]."
        $realErrors = @(
            @{ Text = 'No installed package found matching input criteria.'; Pattern = 'No installed package found' },
            @{ Text = 'The installer requires interaction and cannot run silently.'; Pattern = 'requires interaction' },
            @{ Text = 'The source agreement was not accepted.'; Pattern = 'agreement was not accepted' },
            @{ Text = 'A network reset occurred while downloading the package.'; Pattern = 'network reset' },
            @{ Text = 'This operation requires administrator privileges.'; Pattern = 'administrator privileges' }
        )
        foreach ($realError in $realErrors) {
            $realSummary = Get-SUErrorSummary -Text ([string]$realError.Text)
            Assert-True (-not [string]::IsNullOrWhiteSpace($realSummary) -and $realSummary -match [regex]::Escape([string]$realError.Pattern)) "Real error pattern must be reported: $($realError.Text) => [$realSummary]"
        }
        Assert-True ([int](Get-SUDefaultConfig).safety.cpu.thresholdPercent -eq 50) 'Default CPU safety threshold should be 50 percent.'
    }

    Invoke-TestCase 'Streaming package update tails CR byte progress before exit and keeps stderr/success' {
        $originalWriteProgress = Get-ModuleFunctionBody 'Write-SUProgressEvent'
        $originalPackageArgs = Get-ModuleFunctionBody 'Get-SUPackageUpdateArguments'
        $originalInstalledVersion = Get-ModuleFunctionBody 'Get-SUInstalledVersionForPackage'
        $originalStartProcess = Get-ModuleFunctionBody 'Start-SUWingetProcess'
        $fixture = Join-Path $tempRoot 'stream-fixture.ps1'
        $stampPath = Join-Path $tempRoot 'stream-exit.txt'
        try {
            if (Test-Path -LiteralPath $stampPath) { Remove-Item -LiteralPath $stampPath -Force }
            $fixtureCode = @'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$out = [Console]::Out
$err = [Console]::Error
$bar = ([string][char]0x2588) * 8
$out.Write("Downloading Demo App`r"); $out.Flush(); Start-Sleep -Milliseconds 250
$out.Write($bar + " 1024 KB / 2.00 MB`r"); $out.Flush(); Start-Sleep -Milliseconds 1200
$err.Write("Installing Demo App`r"); $err.Flush(); Start-Sleep -Milliseconds 250
$out.Write("Successfully installed`r`n"); $out.Flush()
[IO.File]::WriteAllText('__STAMP__', [DateTime]::UtcNow.ToString('o'))
exit 0
'@
            $fixtureCode = $fixtureCode.Replace('__STAMP__', $stampPath.Replace("'", "''"))
            [IO.File]::WriteAllText($fixture, $fixtureCode, (New-Object Text.UTF8Encoding($false)))
            $global:SUProgressTestEvents = New-Object 'System.Collections.Generic.List[object]'
            $global:SUWingetStreamFixture = $fixture
            Set-ModuleFunction 'Write-SUProgressEvent' {
                param([Parameter(Mandatory = $true)][string]$Event, [hashtable]$Data = @{})
                $copy = @{}
                foreach ($key in @($Data.Keys)) { $copy[$key] = $Data[$key] }
                [void]$global:SUProgressTestEvents.Add([pscustomobject]@{ At = [DateTime]::UtcNow; Event = $Event; Data = $copy })
            }
            Set-ModuleFunction 'Get-SUWingetExecutable' { return (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') }
            Set-ModuleFunction 'Get-SUPackageUpdateArguments' {
                param([object]$Package, [object]$Config)
                return @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File', $global:SUWingetStreamFixture)
            }
            Set-ModuleFunction 'Get-SUInstalledVersionForPackage' { param([object]$Package, [object]$Config) return '2.0' }
            Set-ModuleFunction 'Start-SUWingetProcess' {
                param([string]$FilePath, [string]$ArgumentList, [string]$RedirectStandardOutput, [string]$RedirectStandardError)
                return (Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WindowStyle Hidden -PassThru -RedirectStandardOutput $RedirectStandardOutput -RedirectStandardError $RedirectStandardError -ErrorAction Stop)
            }
            Set-SUProgressMode -Enabled
            $config = Get-SUDefaultConfig
            $config.interruption.pollIntervalMilliseconds = 100
            $result = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
                Id = 'Demo.App'; Name = 'Demo App'; Source = 'winget'; Scope = 'User'; FromVersion = '1.0'; ToVersion = '2.0'
            }) -Config $config -Manual
            Set-SUProgressMode -Enabled:$false
            Assert-True ($result.Status -eq 'success' -and $result.ErrorCode -eq $null) "Streaming package update should succeed, got status=$($result.Status) error=$($result.ErrorCode) detail=$($result.ErrorText)."
            $progressEvents = @($global:SUProgressTestEvents | Where-Object { $_.Event -eq 'package_progress' })
            $download = @($progressEvents | Where-Object { $_.Data['phase'] -eq 'downloading' -and $null -ne $_.Data['percent'] })[0]
            $eventSummary = @($global:SUProgressTestEvents | ForEach-Object { $ev = $_; $pairs = @(); if ($null -ne $ev.Data) { $pairs = @($ev.Data.Keys | ForEach-Object { $k = $_; "$k=$($ev.Data[$k])" }) }; $ev.Event + '(' + ($pairs -join ',') + ')' }) -join '; '
            Assert-True ($null -ne $download -and [int]$download.Data['percent'] -eq 50 -and $download.Data['indeterminate'] -eq $false) ("CR byte progress on stdout should emit a 50% downloading event. events=" + $eventSummary)
            $install = @($progressEvents | Where-Object { $_.Data['phase'] -eq 'installing' })[0]
            Assert-True ($null -ne $install -and $install.Data['indeterminate'] -eq $true -and $null -eq $install.Data['percent']) 'CR progress on stderr should emit an indeterminate installing event.'
            $exitAt = [DateTime]::Parse([IO.File]::ReadAllText($stampPath).Trim(), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
            $leadMs = ($exitAt - $download.At).TotalMilliseconds
            Assert-True ($leadMs -gt 300) "Byte progress must be observed before child exit, lead=${leadMs}ms."

            $transcripts = @(Get-ChildItem -LiteralPath (Get-SUTransactionLogDirectory) -Filter '*update-Demo.App.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
            Assert-True ($transcripts.Count -gt 0) 'A finished package update must leave a raw transaction transcript.'
            if ($transcripts.Count -gt 0) {
                $transcript = Get-Content -LiteralPath $transcripts[0].FullName -Raw -Encoding UTF8
                Assert-True ($transcript -match 'command_line=' -and $transcript -match 'exit_code=0') 'Transcript must record the command line and exit code.'
                Assert-True ($transcript -match '=== stdout \(raw\) ===' -and $transcript -match '=== stderr \(raw\) ===') 'Transcript must keep raw stdout and stderr sections.'
                Assert-True ($transcript -match 'Successfully installed' -and $transcript -match 'Installing Demo App') 'Transcript must keep the complete raw child output.'
                Assert-True ($transcript -match 'status=success') 'Transcript must record the final status.'
            }
        }
        finally {
            Set-SUProgressMode -Enabled:$false
            Set-ModuleFunction 'Write-SUProgressEvent' $originalWriteProgress
            Set-ModuleFunction 'Get-SUPackageUpdateArguments' $originalPackageArgs
            Set-ModuleFunction 'Get-SUInstalledVersionForPackage' $originalInstalledVersion
            Set-ModuleFunction 'Start-SUWingetProcess' $originalStartProcess
            Remove-Variable -Name SUProgressTestEvents, SUWingetStreamFixture -Scope Global -ErrorAction SilentlyContinue
        }
    }

    Invoke-TestCase 'Version parsing rejects ambiguous input and orders pre-releases conservatively' {
        Assert-True ((Compare-SUVersionText -Left '1.2.3' -Right '1.2.3') -eq 0) 'Equal versions must compare as 0.'
        Assert-True ((Compare-SUVersionText -Left '1.2.3-beta' -Right '1.2.3') -eq -1) 'Pre-release must sort below the release version.'
        Assert-True ((Compare-SUVersionText -Left '1.2.3' -Right '1.2.3-beta') -eq 1) 'Release version must sort above the pre-release.'
        Assert-True ((Compare-SUVersionText -Left '1.2.3-beta.2' -Right '1.2.3-beta.10') -eq -1) 'Numeric pre-release identifiers must compare numerically.'
        Assert-True ((Compare-SUVersionText -Left '1.2.3-alpha' -Right '1.2.3-beta') -eq -1) 'Alpha pre-release must sort below beta.'
        Assert-True ((Compare-SUVersionText -Left '1.0' -Right '1.0.0') -eq 0) 'Trailing zero segments must compare equal.'
        Assert-True ($null -eq (ConvertTo-SUVersionParts -Text 'Version 1.2.3')) 'Leading text must be rejected instead of guessed.'
        Assert-True ($null -eq (ConvertTo-SUVersionParts -Text '1.2.3+build5')) 'Build metadata must be rejected conservatively.'
        Assert-True ($null -eq (ConvertTo-SUVersionParts -Text '1.2.3 (x64)')) 'Trailing text must be rejected instead of guessed.'
        Assert-True ($null -eq (Compare-SUVersionText -Left 'Version 1.2.3' -Right '1.2.3')) 'Unparseable versions must not compare equal.'
        $longA = '1.2.3.4.5.6.7.8.9'
        $longB = '1.2.3.4.5.6.7.8.10'
        Assert-True ((Compare-SUVersionText -Left $longA -Right $longB) -eq -1) 'Versions longer than 8 segments must not be truncated.'
        Assert-True (Test-SUVersionDowngradeBlocked -FromVersion '2.0' -ToVersion '1.5') 'Target below installed must be treated as downgrade.'
        Assert-True (-not (Test-SUVersionDowngradeBlocked -FromVersion '1.5' -ToVersion '2.0')) 'Upgrade must not be treated as downgrade.'
        Assert-True (-not (Test-SUVersionDowngradeBlocked -FromVersion 'Unknown' -ToVersion '1.5')) 'Unknown baseline cannot prove downgrade.'
        Assert-True (-not (Test-SUVersionDowngradeBlocked -FromVersion 'Version 1.0' -ToVersion '0.9')) 'Unparseable baseline must not be guessed.'
    }

    Invoke-TestCase 'Post-update verification rejects downgrade, unparseable and output-only success' {
        Set-ModuleFunction 'Invoke-SUProcessCapture' $mockCapture
        Set-ModuleFunction 'Get-SUWingetExecutable' $mockExecutable
        Set-ModuleFunction 'Get-SUArpEntries' $mockArp
        Set-ModuleFunction 'Start-SUWingetProcess' $mockStartWingetProcess
        $verifyConfig = Get-SUDefaultConfig

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Downgrade App'; DisplayVersion = '1.5'; Scope = 'User'; RegistryKey = 'u1' }
        )
        $blockedDowngrade = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'Downgrade.App'; Name = 'Downgrade App'; Source = 'winget'; Scope = 'User'
            FromVersion = '2.0'; ToVersion = '1.5'
        }) -Config $verifyConfig
        Assert-True ($blockedDowngrade.Status -eq 'failed' -and $blockedDowngrade.ErrorCode -eq 'downgrade_blocked') "Planned downgrade must be blocked, got status=$($blockedDowngrade.Status) error=$($blockedDowngrade.ErrorCode)"
        Assert-True ($global:SUWingetTestMock.UpdateCalls.Count -eq 0) 'Blocked downgrade must not start winget.'

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Downgrade App'; DisplayVersion = '1.5'; Scope = 'User'; RegistryKey = 'u1' }
        )
        $postDowngrade = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'Downgrade.App'; Name = 'Downgrade App'; Source = 'winget'; Scope = 'User'
            FromVersion = '2.0'; ToVersion = '2.5'
        }) -Config $verifyConfig
        Assert-True ($postDowngrade.Status -eq 'failed' -and $postDowngrade.ErrorCode -eq 'version_downgrade') "Post-state below installed version must report version_downgrade, got status=$($postDowngrade.Status) error=$($postDowngrade.ErrorCode)"

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Unknown Base App'; DisplayVersion = '2.0'; Scope = 'User'; RegistryKey = 'u1' }
        )
        $unknownBaseline = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'Unknown.Base'; Name = 'Unknown Base App'; Source = 'winget'; Scope = 'User'
            FromVersion = 'Unknown'; ToVersion = 'Unknown'
        }) -Config $verifyConfig
        Assert-True ($unknownBaseline.Status -eq 'failed' -and $unknownBaseline.ErrorCode -eq 'version_unverified') "Uncomparable baseline versions must not succeed, got status=$($unknownBaseline.Status) error=$($unknownBaseline.ErrorCode)"

        $originalInstalledForTest = Get-ModuleFunctionBody 'Get-SUInstalledVersionForPackage'
        try {
            Set-ModuleFunction 'Get-SUInstalledVersionForPackage' { param([object]$Package, [object]$Config) return '2.0+build5' }
            Initialize-MockState
            $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
            $global:SUWingetTestMock.UpdateExitCode = 0
            $global:SUWingetTestMock.Arp = @()
            $unparseable = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
                Id = 'Unparseable.App'; Name = 'Unparseable App'; Source = 'winget'; Scope = 'User'
                FromVersion = '1.0'; ToVersion = '2.0'
            }) -Config $verifyConfig
            Assert-True ($unparseable.Status -eq 'failed' -and $unparseable.ErrorCode -eq 'version_unparseable') "Unparseable post-state must fail closed, got status=$($unparseable.Status) error=$($unparseable.ErrorCode)"
        }
        finally {
            Set-ModuleFunction 'Get-SUInstalledVersionForPackage' $originalInstalledForTest
        }

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @()
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut "Name Id Version Available`n-----------------------")
        $outputOnly = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'Output.App'; Name = 'Output App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }) -Config $verifyConfig
        Assert-True ($outputOnly.Status -eq 'failed' -and $outputOnly.ErrorCode -eq 'version_unverified') "Output text alone must not verify success by default, got status=$($outputOnly.Status) error=$($outputOnly.ErrorCode)"

        $optInConfig = Get-SUDefaultConfig
        $optInConfig.winget.allowOutputOnlyVerification = $true
        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @()
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut "Name Id Version Available`n-----------------------")
        $optIn = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'Output.App'; Name = 'Output App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }) -Config $optInConfig
        Assert-True ($optIn.Status -eq 'success' -and $optIn.Verification -eq 'winget_output') "Explicit output-only opt-in should report low-confidence success, got status=$($optIn.Status) error=$($optIn.ErrorCode)"
    }

    Invoke-TestCase 'Upgrade plan blocks downgrade candidates before inspection' {
        Set-ModuleFunction 'Get-SUWingetUpgrades' $mockUpgrades
        Set-ModuleFunction 'Get-SUArpEntries' $mockArp
        Set-ModuleFunction 'Get-SUWingetPackageInfo' $mockPackageInfo
        Initialize-MockState
        $global:SUWingetTestMock.Discovery = [pscustomobject]@{
            Ok = $true; ErrorCode = $null; ErrorText = $null; ExitCode = 0
            Packages = @(
                (New-DiscoveryPackage -Name 'Down App' -Id 'Down.App' -Version '2.0' -Available '1.5'),
                (New-DiscoveryPackage -Name 'Up App' -Id 'Up.App' -Version '1.0' -Available '2.0')
            )
        }
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Down App'; DisplayVersion = '2.0'; Scope = 'User'; RegistryKey = 'u1' },
            [pscustomobject]@{ DisplayName = 'Up App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u2' }
        )
        $plan = Get-SUUpgradePlan -Config (Get-SUDefaultConfig)
        $reasons = @{}
        foreach ($item in @($plan.All)) { $reasons[([string]$item.Id)] = [string]$item.ReasonCode }
        Assert-True ($reasons['Down.App'] -eq 'downgrade_blocked') "Plan must reject downgrade candidates, got '$($reasons['Down.App'])'."
        Assert-True (@($plan.Eligible).Count -eq 1 -and [string]@($plan.Eligible)[0].Id -eq 'Up.App') 'Only non-downgrade candidate should stay eligible.'
    }

    Invoke-TestCase 'Stale ARP evidence, acceptance and running-process hint are recorded' {
        Set-ModuleFunction 'Invoke-SUProcessCapture' $mockCapture
        Set-ModuleFunction 'Get-SUWingetExecutable' $mockExecutable
        Set-ModuleFunction 'Get-SUArpEntries' $mockArp
        Set-ModuleFunction 'Start-SUWingetProcess' $mockStartWingetProcess
        $verifyConfig = Get-SUDefaultConfig

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = "Successfully installed`r`n0 changes to ARP were observed"
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Stale App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' }
        )
        $stalePackage = [pscustomobject]@{
            Id = 'Stale.App'; Name = 'Stale App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }
        $staleResult = Invoke-SUPackageUpdate -Package $stalePackage -Config $verifyConfig
        Assert-True ($staleResult.Status -eq 'failed' -and $staleResult.ErrorCode -eq 'version_unverified_stale_arp') "Stale ARP evidence must map to version_unverified_stale_arp, got status=$($staleResult.Status) error=$($staleResult.ErrorCode)"
        Assert-True ([bool]$staleResult.StaleArpSuspected -and -not [bool]$staleResult.StaleArpAccepted) 'Stale ARP flags mismatch.'
        Assert-True ($staleResult.Verification -eq 'arp' -and $staleResult.VerificationBasis -eq 'arp') "Verification basis must record ARP, got $($staleResult.Verification)/$($staleResult.VerificationBasis)"
        Assert-True (@($staleResult.VerificationEvidence) -contains 'winget_arp_unchanged') 'Stale ARP evidence must include winget ARP notice.'
        Assert-True ($staleResult.VerificationRawArp -match '1\.0') 'Raw ARP verification input must be recorded.'
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$staleResult.ReasonText)) 'Failure result must expose localized reason text.'
        $transcripts = @(Get-ChildItem -LiteralPath (Get-SUTransactionLogDirectory) -Filter '*update-Stale.App.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        Assert-True ($transcripts.Count -gt 0) 'Stale ARP update should write a transaction log.'
        if ($transcripts.Count -gt 0) {
            $transcriptText = Get-Content -LiteralPath $transcripts[0].FullName -Raw -Encoding UTF8
            Assert-True ($transcriptText -match 'verification_basis=arp' -and $transcriptText -match 'verification_raw_arp=.*1\.0' -and $transcriptText -match 'verification_evidence=.*winget_arp_unchanged' -and $transcriptText -match 'stale_arp_suspected=True') 'Transaction log must record verification basis, raw evidence and suspicion flag.'
        }

        $acceptConfig = Get-SUDefaultConfig
        $acceptConfig.winget.acceptStaleArpIds = @('Stale.App')
        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = "Successfully installed`r`n0 changes to ARP were observed"
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Stale App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' }
        )
        $acceptedResult = Invoke-SUPackageUpdate -Package $stalePackage -Config $acceptConfig
        Assert-True ($acceptedResult.Status -eq 'success' -and [bool]$acceptedResult.StaleArpAccepted) "Explicit acceptStaleArpIds should remove stale package from retries, got status=$($acceptedResult.Status) error=$($acceptedResult.ErrorCode)"
        Assert-True ($null -eq $acceptedResult.ErrorCode -and $acceptedResult.AcceptedStaleArpErrorCode -eq 'version_unverified_stale_arp') 'Accepted stale result must record the overridden error code.'
        $acceptedTranscripts = @(Get-ChildItem -LiteralPath (Get-SUTransactionLogDirectory) -Filter '*update-Stale.App.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        if ($acceptedTranscripts.Count -gt 0) {
            $acceptedText = Get-Content -LiteralPath $acceptedTranscripts[0].FullName -Raw -Encoding UTF8
            Assert-True ($acceptedText -match 'stale_arp_accepted=True' -and $acceptedText -match 'accepted_stale_arp_error_code=version_unverified_stale_arp') 'Accepted stale transaction must record explicit acceptance.'
        }

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'Stale App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u1' }
        )
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut "Name Id Version Available`n-----------------------`nStale App Stale.App 2.0 2.0")
        $combinedResult = Invoke-SUPackageUpdate -Package $stalePackage -Config $verifyConfig
        Assert-True ($combinedResult.Status -eq 'success' -and $combinedResult.Verification -eq 'arp+list' -and $combinedResult.VerificationBasis -eq 'arp+list') "ARP plus winget list verification must record arp+list basis, got status=$($combinedResult.Status) verification=$($combinedResult.Verification) error=$($combinedResult.ErrorCode)"
        Assert-True ($combinedResult.VerificationRawList -match 'Stale\.App') 'Raw winget list output must be recorded.'

        $staleDir = Join-Path $tempRoot 'stale-install'
        [void](New-Item -ItemType Directory -Path $staleDir -Force)
        $staleExe = Join-Path $staleDir 'stale.exe'
        [IO.File]::WriteAllText($staleExe, 'stub')
        [IO.File]::SetLastWriteTimeUtc($staleExe, [DateTime]::UtcNow.AddMinutes(1))
        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
        $global:SUWingetTestMock.UpdateExitCode = 0
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'File Stale App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u2'; InstallLocation = $staleDir; DisplayIcon = $staleExe }
        )
        $fileStale = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'File.Stale'; Name = 'File Stale App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }) -Config $verifyConfig
        Assert-True ($fileStale.ErrorCode -eq 'version_unverified_stale_arp' -and (@($fileStale.VerificationEvidence) -contains 'files_modified_during_update')) "Auxiliary file evidence must flag stale ARP, got error=$($fileStale.ErrorCode) evidence=$(@($fileStale.VerificationEvidence) -join ',')"

        Initialize-MockState
        $global:SUWingetTestMock.UpdateStdOut = 'No applicable update found.'
        $global:SUWingetTestMock.UpdateExitCode = 1
        $global:SUWingetTestMock.Arp = @(
            [pscustomobject]@{ DisplayName = 'No Applicable App'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u3' }
        )
        $noApplicable = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
            Id = 'No.Applicable'; Name = 'No Applicable App'; Source = 'winget'; Scope = 'User'
            FromVersion = '1.0'; ToVersion = '2.0'
        }) -Config $verifyConfig
        Assert-True ($noApplicable.Status -eq 'skipped' -and $noApplicable.ErrorCode -eq 'no_applicable_update') "Non-zero no-applicable output must be skipped, got status=$($noApplicable.Status) error=$($noApplicable.ErrorCode)"

        $originalFileVersions = Get-ModuleFunctionBody 'Get-SUPackageInstalledFileVersionStrings'
        try {
            Set-ModuleFunction 'Get-SUPackageInstalledFileVersionStrings' { param([string]$Name, [object[]]$ArpEntries) return @('6.0.11.3100') }
            $staleUpdatedPackage = [pscustomobject]@{ Id = 'EEO.ClassIn'; Name = 'ClassIn'; Source = 'winget'; Version = '6.0.8.2931'; Available = '6.0.11.3101' }
            Assert-True (Test-SUPackageStaleArpAlreadyUpdated -Package $staleUpdatedPackage -ArpEntries @() -Config $verifyConfig) 'A file version covering the target must suppress repeated stale-ARP installs.'
            Set-ModuleFunction 'Get-SUPackageInstalledFileVersionStrings' { param([string]$Name, [object[]]$ArpEntries) return @('6.0.8.2931') }
            Assert-True (-not (Test-SUPackageStaleArpAlreadyUpdated -Package $staleUpdatedPackage -ArpEntries @() -Config $verifyConfig)) 'Unchanged file version must not suppress an install.'
            $acceptStaleConfig = Get-SUDefaultConfig
            $acceptStaleConfig.winget.acceptStaleArpIds = @('EEO.ClassIn')
            Assert-True (-not (Test-SUPackageStaleArpAlreadyUpdated -Package $staleUpdatedPackage -ArpEntries @() -Config $acceptStaleConfig)) 'acceptStaleArpIds must not suppress discovery before files prove the update.'
            $unknownFrom = [pscustomobject]@{ Id = 'EEO.ClassIn'; Name = 'ClassIn'; Source = 'winget'; Version = 'Unknown'; Available = '6.0.11.3101' }
            Set-ModuleFunction 'Get-SUPackageInstalledFileVersionStrings' { param([string]$Name, [object[]]$ArpEntries) return @('6.0.11.3100') }
            Assert-True (Test-SUPackageStaleArpAlreadyUpdated -Package $unknownFrom -ArpEntries @() -Config $verifyConfig) 'Unknown FromVersion must still allow stale-ARP target matching.'
        }
        finally {
            Set-ModuleFunction 'Get-SUPackageInstalledFileVersionStrings' $originalFileVersions
        }

        $originalRunning = Get-ModuleFunctionBody 'Get-SUTargetRunningProcesses'
        try {
            Set-ModuleFunction 'Get-SUTargetRunningProcesses' { param([object]$Package) return @('classin') }
            Initialize-MockState
            $global:SUWingetTestMock.UpdateStdOut = 'Successfully installed'
            $global:SUWingetTestMock.UpdateExitCode = 0
            $global:SUWingetTestMock.Arp = @(
                [pscustomobject]@{ DisplayName = 'ClassIn'; DisplayVersion = '1.0'; Scope = 'User'; RegistryKey = 'u3' }
            )
            $runningResult = Invoke-SUPackageUpdate -Package ([pscustomobject]@{
                Id = 'EEO.ClassIn'; Name = 'ClassIn'; Source = 'winget'; Scope = 'User'
                FromVersion = '1.0'; ToVersion = '2.0'
            }) -Config $verifyConfig
            Assert-True ($runningResult.Status -eq 'failed' -and $runningResult.ErrorCode -eq 'version_not_changed') "Unchanged result must keep version_not_changed, got $($runningResult.ErrorCode)"
            Assert-True (@($runningResult.RunningProcessesBefore) -contains 'classin') 'Running process evidence must be recorded on result.'
            Assert-True ([string]$runningResult.ErrorText -match 'classin' -and [string]$runningResult.ErrorText -match 'running before update') "Failure reason must mention pre-running target process, got [$($runningResult.ErrorText)]"
        }
        finally {
            Set-ModuleFunction 'Get-SUTargetRunningProcesses' $originalRunning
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
    Set-ModuleFunction 'Get-SUHostArchitecture' $originalHostArchitecture
    & $script:Module { Remove-Item -Path 'function:Start-SUWingetProcess' -ErrorAction SilentlyContinue }
    Remove-Variable -Name SUWingetTestMock -Scope Global -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
