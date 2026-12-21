[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ModulePath,
    [Parameter(Mandatory = $true)][string]$RootPath,
    [Parameter(Mandatory = $true)][string]$ReadyFile,
    [Parameter(Mandatory = $true)][string]$ReleaseFile,
    [ValidateSet('Monitor', 'Maintenance')][string]$Kind = 'Monitor',
    [int]$MaxSeconds = 20
)

$ErrorActionPreference = 'Stop'
Import-Module -Name $ModulePath -Force
Initialize-SUEnvironment -RootPath $RootPath
$lock = Enter-SUResourceLock -Kind $Kind -RootPath $RootPath -TimeoutMilliseconds 0
if ($null -eq $lock) {
    exit 2
}
try {
    [IO.File]::WriteAllText($ReadyFile, [string]$PID)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $ReleaseFile) -and $watch.Elapsed.TotalSeconds -lt $MaxSeconds) {
        Start-Sleep -Milliseconds 100
    }
}
finally {
    Exit-SUResourceLock -Lock $lock
}
exit 0
