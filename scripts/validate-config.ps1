[CmdletBinding()]
param(
    [string]$CandidatePath = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$utf8 = New-Object System.Text.UTF8Encoding($false)
try { [Console]::OutputEncoding = $utf8 } catch { }
try { [Console]::InputEncoding = $utf8 } catch { }
$OutputEncoding = $utf8

function Write-SUValidationFailure {
    param([string]$Message)
    try {
        [Console]::Error.WriteLine('CONFIG_VALIDATION_FAILED: ' + $Message)
    }
    catch { }
}

try {
    if ([string]::IsNullOrWhiteSpace($CandidatePath)) {
        Write-SUValidationFailure 'candidate path is required'
        exit 1
    }

    $root = Split-Path -Parent $PSScriptRoot
    $moduleCandidates = @(
        (Join-Path (Join-Path $root 'modules') 'SilentUpdate\SilentUpdate.psd1'),
        (Join-Path (Join-Path $root 'src') 'SilentUpdate\SilentUpdate.psd1')
    )
    $modulePath = $null
    foreach ($candidateModule in $moduleCandidates) {
        if (Test-Path -LiteralPath $candidateModule -PathType Leaf) {
            $modulePath = $candidateModule
            break
        }
    }
    if ($null -eq $modulePath) {
        Write-SUValidationFailure 'SilentUpdate module was not found'
        exit 1
    }

    Import-Module -Name $modulePath -Force -ErrorAction Stop
    Initialize-SUEnvironment -RootPath $root

    if (-not (Test-Path -LiteralPath $CandidatePath -PathType Leaf)) {
        Write-SUValidationFailure 'candidate configuration file was not found'
        exit 1
    }

    try {
        $actual = Read-SUJsonFile -Path $CandidatePath
    }
    catch {
        $rawMessage = ''
        try { $rawMessage = [string]$_.Exception.Message } catch { }
        if ($rawMessage -like 'JSON file is empty:*') {
            Write-SUValidationFailure 'candidate configuration file is empty'
        }
        elseif ($rawMessage -like 'JSON file not found:*') {
            Write-SUValidationFailure 'candidate configuration file was not found'
        }
        else {
            Write-SUValidationFailure 'candidate file is not valid JSON'
        }
        exit 1
    }

    if ($null -eq $actual -or $actual.GetType().FullName -ne 'System.Management.Automation.PSCustomObject') {
        Write-SUValidationFailure 'configuration root must be a JSON object'
        exit 1
    }

    $defaults = Get-SUDefaultConfig
    $merged = Merge-SUObjectDefaults -Defaults $defaults -Actual $actual
    try {
        Test-SUConfig -Config $merged
    }
    catch {
        $detail = ''
        try { $detail = [string]$_.Exception.Message } catch { }
        if ($detail -match '^Invalid configuration: [\x20-\x7E]+$') {
            Write-SUValidationFailure $detail
        }
        else {
            Write-SUValidationFailure 'configuration contains an invalid value or data type'
        }
        exit 1
    }

    [Console]::Out.WriteLine('OK: configuration is valid')
    exit 0
}
catch {
    $detail = ''
    try { $detail = [string]$_.Exception.Message } catch { $detail = '' }
    if ([string]::IsNullOrWhiteSpace($detail)) { $detail = 'unexpected validation error' }
    $detail = ($detail -replace '[\r\n]+', ' ').Trim()
    Write-SUValidationFailure $detail
    exit 1
}
