$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force

$script:Module = Get-Module SilentUpdate
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateWingetSourcesTests-" + [Guid]::NewGuid().ToString('N'))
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
function Initialize-MockState {
    $global:SUWingetSourcesMock = @{
        Calls = New-Object 'System.Collections.Generic.List[object]'
        Responses = New-Object 'System.Collections.Generic.Queue[object]'
    }
}
function Add-MockResponse {
    param([object]$Response)
    $global:SUWingetSourcesMock.Responses.Enqueue($Response)
}
function New-CaptureResult {
    param(
        [object]$ExitCode = 0,
        [string]$StdOut = '',
        [string]$StdErr = '',
        [bool]$TimedOut = $false,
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
        Error = ''
    }
}

$originalCapture = Get-ModuleFunctionBody 'Invoke-SUProcessCapture'
$originalExecutable = Get-ModuleFunctionBody 'Get-SUWingetExecutable'

$mockCapture = {
    param([string]$FilePath, [string[]]$Arguments, [int]$TimeoutSeconds)
    $state = $global:SUWingetSourcesMock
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

try {
    Set-ModuleFunction 'Invoke-SUProcessCapture' $mockCapture
    Set-ModuleFunction 'Get-SUWingetExecutable' $mockExecutable

    Invoke-TestCase 'Parser keeps msstore IDs, version-like names and optional source columns' {
        $msstoreText = @(
            'Name                         Id              Version      Available    Source',
            '--------------------------------------------------------------------------------',
            'Spotify Music                9NCBCSZSJRSB    1.2.3.4      1.2.4.5      msstore',
            'WhatsApp                     9NKSQGP7F2NH    2.2400.1.0   2.2401.0.0   msstore',
            '2 upgrades available.'
        ) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $msstoreText)
        Assert-True ($parsed.Count -eq 2) "Expected 2 msstore packages, got $($parsed.Count)."
        Assert-True ($parsed[0].Id -eq '9NCBCSZSJRSB' -and $parsed[0].Source -eq 'msstore') 'First msstore row parsed incorrectly.'
        Assert-True ($parsed[1].Id -eq '9NKSQGP7F2NH' -and $parsed[1].Version -eq '2.2400.1.0') 'Second msstore row parsed incorrectly.'

        $fourColumn = @(
            'Name                 Id                  Version   Available',
            '--------------------------------------------------------------------',
            'lolPing 0.5.1        darrenprx.lolPing   0.5.1     0.6.1',
            'Store App 9X         9WZDNCRFJ3PZ        1.0       2.0',
            '1 upgrade available.'
        ) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $fourColumn)
        Assert-True ($parsed.Count -eq 2) "Expected 2 four-column packages, got $($parsed.Count)."
        Assert-True ($parsed[0].Id -eq 'darrenprx.lolPing' -and $parsed[0].Name -eq 'lolPing 0.5.1' -and $parsed[0].Available -eq '0.6.1') 'Version-like display name was split into the ID column.'
        Assert-True ($parsed[0].Source -eq $null) 'Four-column row should not have a source value.'
        Assert-True ($parsed[1].Id -eq '9WZDNCRFJ3PZ' -and $parsed[1].Name -eq 'Store App 9X') 'Store ID without a dot was not parsed.'

        $cjkName = Convert-EscapedText '\u5FAE\u4FE1'
        $cjkHeader = Convert-EscapedText '\u540D\u79F0    ID    \u7248\u672C    \u53EF\u7528    \u6E90'
        $cjkSummary = Convert-EscapedText '2 \u4E2A\u5347\u7EA7\u53EF\u7528\u3002'
        $cjkText = @(
            $cjkHeader,
            '----------------------------------------------',
            "$cjkName    Tencent.WeChat    3.9.0    4.0.0    winget",
            $cjkSummary
        ) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $cjkText)
        Assert-True ($parsed.Count -eq 1 -and $parsed[0].Id -eq 'Tencent.WeChat' -and $parsed[0].Name -eq $cjkName) 'Localized source-column table was not parsed.'
    }

    Invoke-TestCase 'Default config keeps only winget while explicit msstore config enables msstore' {
        $defaultConfig = Get-SUDefaultConfig
        Assert-True ((@($defaultConfig.winget.sources) -join ',') -eq 'winget') 'Default config should query only winget.'
        Assert-True (@($defaultConfig.winget.excludedSources).Count -eq 0) 'Default excludedSources should be empty so explicit sources are honored.'

        $config = Get-SUDefaultConfig
        $config.winget.sources = @('winget', 'msstore')
        $header = "Name Id Version Available Source`n---- -- ------- --------- ------`nGit Git.Git 2.41.0 2.42.0 winget`n"
        $msHeader = "Name Id Version Available Source`n---- -- ------- --------- ------`nSpotify 9NCBCSZSJRSB 1.2.3.4 1.2.4.5 msstore`n"
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $header)
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $msHeader)
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 2) 'Both enabled sources should be merged.'
        Assert-True ($global:SUWingetSourcesMock.Calls.Count -eq 2) 'Both enabled sources should be queried.'
        $wingetArgs = ($global:SUWingetSourcesMock.Calls[0].Arguments -join ' ')
        $msstoreArgs = ($global:SUWingetSourcesMock.Calls[1].Arguments -join ' ')
        Assert-True ($wingetArgs -match '--accept-source-agreements') 'Legacy winget discovery args should be preserved.'
        Assert-True ($msstoreArgs -notmatch '--accept-source-agreements') 'msstore discovery must not accept extra source agreements without consent.'
        $sources = @($result.Packages | ForEach-Object { $_.Source })
        Assert-True (($sources -contains 'winget') -and ($sources -contains 'msstore')) 'Package sources should stay isolated per source.'
    }

    Invoke-TestCase 'Legacy sources-only config enables msstore while exclusion still wins' {
        $legacyConfig = [pscustomobject]@{
            winget = [pscustomobject]@{
                sources = @('msstore')
            }
        }
        $msHeader = "Name Id Version Available`n---- -- ------- ---------`nSpotify 9NCBCSZSJRSB 1.2.3.4 1.2.4.5`n"
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $msHeader)
        $result = Get-SUWingetUpgrades -Config $legacyConfig
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 1 -and @($result.Packages)[0].Source -eq 'msstore') 'Explicit msstore source should work without excludedSources.'
        Assert-True (($global:SUWingetSourcesMock.Calls[0].Arguments -join ' ') -notmatch '--accept-source-agreements') 'Legacy msstore call must not auto-accept agreements.'

        $excludedConfig = [pscustomobject]@{
            winget = [pscustomobject]@{
                sources = @('WINGET', 'msstore')
                excludedSources = @(' Winget ')
            }
        }
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $msHeader)
        $result = Get-SUWingetUpgrades -Config $excludedConfig
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 1) 'Unexcluded msstore source should run.'
        Assert-True ($global:SUWingetSourcesMock.Calls.Count -eq 1) 'Excluded source matching should be trimmed and case-insensitive.'

        $renamedConfig = [pscustomobject]@{
            winget = [pscustomobject]@{
                sources = @('winget', 'winget')
                excludedSources = @('winget')
            }
        }
        Initialize-MockState
        $result = Get-SUWingetUpgrades -Config $renamedConfig
        Assert-True (-not [bool]$result.Ok -and $result.ErrorCode -eq 'no_enabled_sources') 'No source should run when all configured sources are excluded.'
        Assert-True ($global:SUWingetSourcesMock.Calls.Count -eq 0) 'Excluded sources must never be queried.'
    }

    Invoke-TestCase 'Source failures and timeouts are isolated per source' {
        $config = Get-SUDefaultConfig
        $config.winget.sources = @('winget', 'msstore')
        $msHeader = "Name Id Version Available Source`n---- -- ------- --------- ------`nSpotify 9NCBCSZSJRSB 1.2.3.4 1.2.4.5 msstore`n"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode $null -TimedOut $true -ProcessId 4321)
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $msHeader)
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 1) 'A timed-out source should not discard another source result.'
        Assert-True ([string]$result.ErrorText -match 'winget:timeout') "Timeout should stay visible: $($result.ErrorText)"
        Assert-True ($result.ProcessId -eq 4321) 'Partial timeout should retain the leaking process id.'
        Assert-True ($global:SUWingetSourcesMock.Calls.Count -eq 2) 'Discovery should continue to the next source after timeout.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 1 -StdErr 'first source failed')
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'No installed package found matching input criteria.')
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 0) 'A clean no-update source should still be reported as partial success.'
        Assert-True ([string]$result.ErrorText -match 'winget:1') 'Partial failure details should remain in ErrorText.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode $null -TimedOut $true -ProcessId 2222)
        Add-MockResponse (New-CaptureResult -ExitCode $null -TimedOut $true -ProcessId 3333)
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True (-not [bool]$result.Ok -and $result.ErrorCode -eq 'winget_discovery_timeout') 'All timed-out sources should fail with timeout code.'
        Assert-True ($result.ProcessId -eq 2222) 'Timeout result should expose the first leaking process id.'
        Assert-True ($global:SUWingetSourcesMock.Calls.Count -eq 2) 'Both timed-out sources should be attempted.'

        Initialize-MockState
        Add-MockResponse { throw 'launch exploded' }
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $msHeader)
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 1) 'A thrown launch error for one source should not abort the next source.'
        Assert-True ([string]$result.ErrorText -match 'winget:exception:launch exploded') 'Source exception should be reported.'
    }

    Invoke-TestCase 'Table notes, spaced versions and strict IDs avoid bogus packages' {
        $noteText = @(
            'Name Id Version Available Source',
            '---- -- ------- --------- ------',
            'Git Git.Git 2.41.0 2.42.0 winget',
            '1 package has a version number that cannot be determined.',
            '1 upgrade available.'
        ) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $noteText)
        Assert-True ($parsed.Count -eq 1 -and $parsed[0].Id -eq 'Git.Git') 'Table footer note must not be parsed as a package.'

        $noteOnly = @(
            'Name Id Version Available Source',
            '---- -- ------- --------- ------',
            '1 package has a version number that cannot be determined.'
        ) -join "`n"
        Assert-True (@(ConvertFrom-SUWingetUpgradeOutput -Text $noteOnly).Count -eq 0) 'Footer-only output must not yield a package.'
        Assert-True (-not (Test-SUWingetNoUpdatesOutput -Text '1 package has a version number that cannot be determined.')) 'Unknown-version footer must not be treated as no updates.'

        $config = Get-SUDefaultConfig
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $noteOnly)
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True (-not [bool]$result.Ok -and $result.ErrorCode -eq 'winget_discovery_failed' -and [string]$result.ErrorText -match 'winget:unrecognized_output') 'Footer-only exit-0 output must fail as unrecognized, not succeed as zero updates.'

        $alignedHeader = 'Name'.PadRight(30) + 'Id'.PadRight(22) + 'Version'.PadRight(13) + 'Available'.PadRight(12) + 'Source'
        $alignedRow = 'Example App'.PadRight(30) + 'Vendor.Example'.PadRight(22) + '< 1.2'.PadRight(13) + '2.0'.PadRight(12) + 'winget'
        $alignedText = @($alignedHeader, ('-' * 90), $alignedRow) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $alignedText)
        Assert-True ($parsed.Count -eq 1) "Aligned table with spaced version should parse 1 row, got $($parsed.Count)."
        Assert-True ($parsed[0].Id -eq 'Vendor.Example' -and $parsed[0].Version -eq '< 1.2' -and $parsed[0].Available -eq '2.0' -and $parsed[0].Source -eq 'winget') 'Aligned table did not preserve spaced version/columns.'

        $compactText = @(
            'Name Id Version Available Source',
            '---- -- ------- --------- ------',
            'Example App Vendor.Example < 1.2 2.0 winget',
            'Other App Vendor.Other 1.0 < 2.0 winget'
        ) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $compactText)
        Assert-True ($parsed.Count -eq 2) "Compact rows with spaced versions should parse 2 rows, got $($parsed.Count)."
        Assert-True ($parsed[0].Id -eq 'Vendor.Example' -and $parsed[0].Version -eq '< 1.2' -and $parsed[0].Available -eq '2.0') 'Compact row with spaced Version parsed incorrectly.'
        Assert-True ($parsed[1].Id -eq 'Vendor.Other' -and $parsed[1].Version -eq '1.0' -and $parsed[1].Available -eq '< 2.0') 'Compact row with spaced Available parsed incorrectly.'

        $compactNoSource = @(
            'Name Id Version Available',
            '---- -- ------- ---------',
            'Example App Vendor.Example < 1.2 2.0'
        ) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $compactNoSource)
        Assert-True ($parsed.Count -eq 1 -and $parsed[0].Version -eq '< 1.2' -and $parsed[0].Source -eq $null) 'No-source row with spaced version parsed incorrectly.'

        $storeText = @(
            'Name Id Version Available Source',
            '---- -- ------- --------- ------',
            'Store App 9WZDNCRFJ3PZ 1.0 2.0 msstore',
            'Upper Store ABCDEFGHJKLM 1.0 2.0 msstore',
            'Mixed Store 9abcdefghjkl 1.0 2.0 msstore'
        ) -join "`n"
        $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $storeText)
        Assert-True ($parsed.Count -eq 3) "Valid store IDs should parse 3 rows, got $($parsed.Count)."
        Assert-True ($parsed[0].Id -eq '9WZDNCRFJ3PZ' -and $parsed[1].Id -eq 'ABCDEFGHJKLM' -and $parsed[2].Id -eq '9abcdefghjkl') 'Store IDs were dropped or altered.'
        Assert-True (Test-SUWingetPackageId -Value '9WZDNCRFJ3PZ') 'Standard 12-char store ID should be accepted.'
        Assert-True (-not (Test-SUWingetPackageId -Value 'cannot')) 'Plain footer word must not be accepted as an ID.'
        Assert-True (-not (Test-SUWingetPackageId -Value 'applications')) 'Lowercase 12-letter word must not be accepted as a store ID.'
        Assert-True (-not (Test-SUWingetPackageId -Value '1.2.3')) 'Version-like numeric token must not be accepted as an ID.'
    }

    Invoke-TestCase 'Agreement-required source fails without auto-accepting and does not block other sources' {
        $config = Get-SUDefaultConfig
        $config.winget.sources = @('msstore', 'winget')
        $wingetHeader = "Name Id Version Available Source`n---- -- ------- --------- ------`nGit Git.Git 2.41.0 2.42.0 winget`n"

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 1 -StdErr 'The source requires you to view and accept the agreement before using it.')
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut $wingetHeader)
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 1) 'Agreement failure on msstore should not block winget results.'
        Assert-True ([string]$result.ErrorText -match 'msstore:agreement_required') "Agreement error missing: $($result.ErrorText)"
        Assert-True (($global:SUWingetSourcesMock.Calls[0].Arguments -join ' ') -notmatch '--accept-source-agreements') 'msstore must remain unaccepted on the caller behalf.'
        Assert-True (($global:SUWingetSourcesMock.Calls[1].Arguments -join ' ') -match '--accept-source-agreements') 'Default winget source keeps legacy arguments.'

        $onlyStore = Get-SUDefaultConfig
        $onlyStore.winget.sources = @('msstore')
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 1 -StdErr '0x8A150046 : The source agreements have not been accepted.')
        $result = Get-SUWingetUpgrades -Config $onlyStore
        Assert-True (-not [bool]$result.Ok -and [string]$result.ErrorText -match 'msstore:agreement_required') '0x8A150046 should be classified as agreement_required.'
        Assert-True (($global:SUWingetSourcesMock.Calls[0].Arguments -join ' ') -notmatch '--accept-source-agreements') 'Agreement failure must not trigger auto-accept retry.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 1 -StdErr '0x8A15000B : The configured source information is corrupt')
        $result = Get-SUWingetUpgrades -Config $onlyStore
        Assert-True (-not [bool]$result.Ok -and [string]$result.ErrorText -notmatch 'agreement_required') '0x8A15000B is a corrupt-source error, not an agreement error.'
        Assert-True (Test-SUWingetSourceAgreementRequired -Text '0x8A150046') '0x8A150046 must be recognized as agreement required.'
        Assert-True (-not (Test-SUWingetSourceAgreementRequired -Text '0x8A15000B')) '0x8A15000B must not be recognized as agreement required.'

        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'No installed package found matching input criteria.')
        $result = Get-SUWingetUpgrades -Config $onlyStore
        Assert-True ([bool]$result.Ok -and @($result.Packages).Count -eq 0) 'Explicit msstore with accepted agreement and no matches should succeed.'
    }

    Invoke-TestCase 'Unrecognized output and no-update wording stay fail-safe' {
        $config = Get-SUDefaultConfig
        Initialize-MockState
        Add-MockResponse (New-CaptureResult -ExitCode 0 -StdOut 'unexpected garbage output')
        $result = Get-SUWingetUpgrades -Config $config
        Assert-True (-not [bool]$result.Ok -and [string]$result.ErrorText -match 'winget:unrecognized_output') 'Unparseable exit-0 output must fail safely.'

        Assert-True (Test-SUWingetNoUpdatesOutput -Text 'No newer package versions are available from the configured sources.') 'Newer winget no-update wording was not recognized.'
        Assert-True (-not (Test-SUWingetNoUpdatesOutput -Text '0x8A15000F : Unexpected failure')) 'Error text must not be treated as no updates.'
    }

    Write-Host ("All Winget source tests passed: " + $script:Passed)
}
finally {
    Set-ModuleFunction 'Invoke-SUProcessCapture' $originalCapture
    Set-ModuleFunction 'Get-SUWingetExecutable' $originalExecutable
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
