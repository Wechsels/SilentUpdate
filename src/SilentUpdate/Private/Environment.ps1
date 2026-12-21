function Get-SUDefaultRoot {
    return (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'SilentUpdate')
}

function Initialize-SUEnvironment {
    param(
        [Parameter(Mandatory = $true)][string]$RootPath,
        [string]$MessagesPath
    )

    $script:SURoot = [IO.Path]::GetFullPath($RootPath).TrimEnd('\')
    if ([string]::IsNullOrWhiteSpace($MessagesPath)) {
        $candidate = Join-Path $script:SURoot 'resources\messages.json'
        if (Test-Path -LiteralPath $candidate) {
            $MessagesPath = $candidate
        }
        else {
            $projectCandidate = Join-Path (Split-Path -Parent (Split-Path -Parent $script:SUModuleDir)) 'resources\messages.json'
            $MessagesPath = $projectCandidate
        }
    }
    $script:SUMessagesPath = [IO.Path]::GetFullPath($MessagesPath)
    $script:SUMessages = $null
}

function Get-SURootPath {
    if ([string]::IsNullOrWhiteSpace($script:SURoot)) {
        $fallback = Join-Path (Split-Path -Parent (Split-Path -Parent $script:SUModuleDir)) ''
        if (Test-Path -LiteralPath (Join-Path $fallback 'resources\messages.json')) {
            Initialize-SUEnvironment -RootPath $fallback
        }
        else {
            Initialize-SUEnvironment -RootPath (Get-SUDefaultRoot)
        }
    }
    return $script:SURoot
}

function Get-SUPath {
    param([Parameter(Mandatory = $true)][string]$Name)

    $root = Get-SURootPath
    switch ($Name.ToLowerInvariant()) {
        'root'       { return $root }
        'config'     { return (Join-Path $root 'config.json') }
        'state'      { return (Join-Path $root 'state.json') }
        'control'    { return (Join-Path $root 'control.json') }
        'history'    { return (Join-Path $root 'history.json') }
        'logs'       { return (Join-Path $root 'logs') }
        'logfile'    { return (Join-Path (Join-Path $root 'logs') 'silentupdate.log') }
        'modules'    { return (Join-Path $root 'modules') }
        'scripts'    { return (Join-Path $root 'scripts') }
        'resources'  { return (Join-Path $root 'resources') }
        'messages'   { return (Join-Path (Join-Path $root 'resources') 'messages.json') }
        'install'    { return (Join-Path $root 'install.json') }
        'temp'       { return (Join-Path $root 'tmp') }
    }
    throw "Unknown SilentUpdate path name: $Name"
}

function Test-SUMonitorSuspended {
    return [IO.File]::Exists((Join-Path (Get-SURootPath) 'monitor.suspended'))
}

function Initialize-SUDirectories {
    $root = Get-SURootPath
    foreach ($dir in @($root, (Get-SUPath 'logs'), (Get-SUPath 'temp'))) {
        if (-not (Test-Path -LiteralPath $dir)) {
            [void](New-Item -ItemType Directory -Path $dir -Force)
        }
    }
}

function Import-SUMessages {
    if ($null -ne $script:SUMessages) {
        return $script:SUMessages
    }

    $path = $script:SUMessagesPath
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) {
        $script:SUMessages = [pscustomobject]@{}
        return $script:SUMessages
    }

    $text = [IO.File]::ReadAllText($path, (New-Object Text.UTF8Encoding($false)))
    $script:SUMessages = $text | ConvertFrom-Json
    return $script:SUMessages
}

function Get-SUText {
    param(
        [Parameter(Mandatory = $true)][string]$Key,
        [object[]]$Arguments
    )

    $messages = Import-SUMessages
    $value = $null
    if ($null -ne $messages) {
        $prop = $messages.PSObject.Properties[$Key]
        if ($null -ne $prop) {
            $value = [string]$prop.Value
        }
    }
    if ($null -eq $value) {
        $value = $Key
    }
    if ($null -ne $Arguments -and $Arguments.Count -gt 0) {
        try {
            return ($value -f $Arguments)
        }
        catch {
            return $value
        }
    }
    return $value
}

function Get-SUNowUtcString {
    return [DateTime]::UtcNow.ToString('o')
}

function ConvertTo-SUUtcDate {
    param([object]$Value)
    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        return $null
    }
    try {
        if ($Value -is [DateTime]) {
            return ([DateTime]$Value).ToUniversalTime()
        }
        return [DateTimeOffset]::Parse([string]$Value).UtcDateTime
    }
    catch {
        return $null
    }
}

function Get-SULocalDateText {
    param([DateTime]$Time = (Get-Date))
    return $Time.ToLocalTime().ToString('yyyy-MM-dd')
}

function Format-SUDateText {
    param([object]$Value)
    $date = ConvertTo-SUUtcDate -Value $Value
    if ($null -eq $date) {
        return (Get-SUText 'common.none')
    }
    return $date.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
}

function Format-SUDurationText {
    param([int]$Seconds)
    if ($Seconds -lt 60) {
        return (Get-SUText 'common.seconds' @($Seconds))
    }
    if ($Seconds -lt 3600) {
        return (Get-SUText 'common.minutes_seconds' @([int]($Seconds / 60), ($Seconds % 60)))
    }
    return (Get-SUText 'common.hours_minutes' @([int]($Seconds / 3600), [int](($Seconds % 3600) / 60)))
}

function Test-SUNonFiniteNumber {
    param([object]$Value)
    if ($Value -is [double] -or $Value -is [single]) {
        $number = [double]$Value
        return ([double]::IsNaN($number) -or [double]::IsInfinity($number))
    }
    return $false
}

function Get-SUJsonNonFinitePaths {
    param(
        [object]$Value,
        [string]$Path = '',
        [System.Collections.Generic.List[string]]$Results = $null
    )
    if ($null -eq $Results) {
        $Results = New-Object 'System.Collections.Generic.List[string]'
    }
    if ($null -eq $Value) { return $Results }
    if (Test-SUNonFiniteNumber -Value $Value) {
        $label = if ([string]::IsNullOrEmpty($Path)) { '<root>' } else { $Path }
        $Results.Add($label)
        return $Results
    }
    if ($Value -is [string] -or $Value -is [bool] -or $Value -is [DateTime]) { return $Results }
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in @($Value.Keys)) {
            $childPath = if ([string]::IsNullOrEmpty($Path)) { [string]$key } else { "$Path.${key}" }
            [void](Get-SUJsonNonFinitePaths -Value $Value[$key] -Path $childPath -Results $Results)
        }
        return $Results
    }
    if ($Value -is [System.Collections.IList]) {
        for ($index = 0; $index -lt $Value.Count; $index++) {
            [void](Get-SUJsonNonFinitePaths -Value $Value[$index] -Path "$Path[$index]" -Results $Results)
        }
        return $Results
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $Value.PSObject.Properties) {
            $childPath = if ([string]::IsNullOrEmpty($Path)) { $property.Name } else { "$Path.$($property.Name)" }
            [void](Get-SUJsonNonFinitePaths -Value $property.Value -Path $childPath -Results $Results)
        }
    }
    return $Results
}

function Read-SUJsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$AllowMissing
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        if ($AllowMissing) {
            return $null
        }
        throw "JSON file not found: $Path"
    }
    $text = $null
    $attempt = 0
    while ($true) {
        $stream = $null
        $reader = $null
        try {
            $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
            $strictUtf8 = New-Object Text.UTF8Encoding($false, $true)
            $reader = New-Object IO.StreamReader($stream, $strictUtf8, $true)
            $text = $reader.ReadToEnd()
            break
        }
        catch [Text.DecoderFallbackException] {
            throw "JSON file is not valid UTF-8: $Path"
        }
        catch [IO.IOException] {
            $attempt++
            if ($attempt -ge 5) { throw }
            Start-Sleep -Milliseconds 30
        }
        finally {
            if ($null -ne $reader) { $reader.Dispose() }
            elseif ($null -ne $stream) { $stream.Dispose() }
        }
    }
    if ([string]::IsNullOrWhiteSpace($text)) {
        throw "JSON file is empty: $Path"
    }
    $parsed = $text | ConvertFrom-Json
    $nonFinite = @(Get-SUJsonNonFinitePaths -Value $parsed)
    if ($nonFinite.Count -gt 0) {
        throw ("JSON contains a non-finite number (NaN or Infinity) at: " + ($nonFinite -join ', '))
    }
    return $parsed
}

function Write-SUJsonAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$Object,
        [int]$Depth = 12
    )

    $nonFinite = @(Get-SUJsonNonFinitePaths -Value $Object)
    if ($nonFinite.Count -gt 0) {
        throw ("Cannot write JSON with a non-finite number (NaN or Infinity) at: " + ($nonFinite -join ', '))
    }
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }
    $json = $Object | ConvertTo-Json -Depth $Depth
    $encoding = New-Object Text.UTF8Encoding($false)
    $temp = "$Path.tmp.$PID.$([Guid]::NewGuid().ToString('N'))"
    $attempt = 0
    try {
        [IO.File]::WriteAllText($temp, $json, $encoding)
        while ($true) {
            try {
                if (Test-Path -LiteralPath $Path) {
                    [IO.File]::Replace($temp, $Path, [NullString]::Value)
                }
                else {
                    [IO.File]::Move($temp, $Path)
                }
                break
            }
            catch [IO.IOException] {
                $attempt++
                if ($attempt -ge 12) { throw }
                Start-Sleep -Milliseconds 30
            }
        }
    }
    finally {
        if (Test-Path -LiteralPath $temp) {
            Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-SUStringHash {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text.ToLowerInvariant())
        $hash = $sha.ComputeHash($bytes)
        return (-join ($hash[0..5] | ForEach-Object { $_.ToString('x2') }))
    }
    finally {
        $sha.Dispose()
    }
}

function Get-SUReparsePointTag {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not ('SilentUpdate.ReparsePointReader' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
namespace SilentUpdate
{
    public static class ReparsePointReader
    {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern SafeFileHandle CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool DeviceIoControl(SafeFileHandle hDevice, uint dwIoControlCode, IntPtr lpInBuffer, uint nInBufferSize, byte[] lpOutBuffer, uint nOutBufferSize, out uint lpBytesReturned, IntPtr lpOverlapped);

        private static byte[] ReadReparseBuffer(string path, out uint tag, out int returnedLength)
        {
            tag = 0;
            returnedLength = 0;
            using (SafeFileHandle handle = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero))
            {
                if (handle.IsInvalid) return null;
                byte[] buffer = new byte[16384];
                uint returned;
                if (!DeviceIoControl(handle, 0x000900A8, IntPtr.Zero, 0, buffer, (uint)buffer.Length, out returned, IntPtr.Zero)) return null;
                if (returned < 8) return null;
                tag = BitConverter.ToUInt32(buffer, 0);
                returnedLength = (int)returned;
                return buffer;
            }
        }

        public static uint GetTag(string path)
        {
            uint tag;
            int returned;
            if (ReadReparseBuffer(path, out tag, out returned) == null) return 0;
            return tag;
        }

        public static string GetDataText(string path)
        {
            uint tag;
            int returned;
            byte[] buffer = ReadReparseBuffer(path, out tag, out returned);
            if (buffer == null || returned <= 8) return string.Empty;
            return Encoding.Unicode.GetString(buffer, 8, returned - 8);
        }
    }
}
'@
    }
    try {
        return [SilentUpdate.ReparsePointReader]::GetTag($Path)
    }
    catch {
        return [uint32]0
    }
}

function Get-SUReparsePointDataText {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        return [SilentUpdate.ReparsePointReader]::GetDataText($Path)
    }
    catch {
        return ''
    }
}

function Get-SUWingetTrustConfig {
    param([object]$Config)
    $allowUntrusted = $false
    $trustedPaths = @()
    if ($null -eq $Config) {
        try { $Config = Read-SUConfig } catch { $Config = $null }
    }
    if ($null -ne $Config -and $Config -is [System.Management.Automation.PSCustomObject]) {
        $wingetProp = $Config.PSObject.Properties['winget']
        if ($null -ne $wingetProp -and $wingetProp.Value -is [System.Management.Automation.PSCustomObject]) {
            $winget = $wingetProp.Value
            $allowProp = $winget.PSObject.Properties['allowUntrustedPath']
            if ($null -ne $allowProp -and $allowProp.Value -is [bool]) { $allowUntrusted = [bool]$allowProp.Value }
            $pathsProp = $winget.PSObject.Properties['trustedPaths']
            if ($null -ne $pathsProp -and $null -ne $pathsProp.Value -and
                ($pathsProp.Value -is [System.Collections.IList]) -and -not ($pathsProp.Value -is [string])) {
                foreach ($item in $pathsProp.Value) {
                    if ($item -is [string] -and -not [string]::IsNullOrWhiteSpace($item)) {
                        $trustedPaths += [string]$item
                    }
                }
            }
        }
    }
    return [pscustomobject]@{
        AllowUntrustedPath = [bool]$allowUntrusted
        TrustedPaths       = @($trustedPaths)
    }
}

function Test-SUWingetTrustedPathMatch {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [object[]]$TrustedPaths = @()
    )
    foreach ($trusted in @($TrustedPaths)) {
        if ($null -eq $trusted -or -not ($trusted -is [string])) { continue }
        $text = ([string]$trusted).Trim()
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        if (-not [IO.Path]::IsPathRooted($text)) { continue }
        try {
            $trustedFull = [IO.Path]::GetFullPath($text)
            if ($trustedFull.Equals($Path, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        catch { }
    }
    return $false
}

function Get-SUWingetExecutableTrustDecision {
    param(
        [Parameter(Mandatory = $true)][string]$CandidatePath,
        [object]$Config
    )
    $result = [pscustomobject]@{ Trusted = $false; Kind = ''; Reason = '' }
    $fullPath = $null
    try { $fullPath = [IO.Path]::GetFullPath($CandidatePath) }
    catch {
        $result.Reason = 'path is not a valid absolute file path'
        return $result
    }
    if (-not [IO.Path]::IsPathRooted($fullPath)) {
        $result.Reason = 'path is not absolute'
        return $result
    }
    $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) {
        $result.Reason = 'file does not exist'
        return $result
    }
    if ($item.PSIsContainer) {
        $result.Reason = 'path is not a regular file'
        return $result
    }
    $isReparse = (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)

    $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
    if ([string]::IsNullOrWhiteSpace($localAppData)) { $localAppData = [string]$env:LOCALAPPDATA }
    $canonicalPath = $null
    if (-not [string]::IsNullOrWhiteSpace($localAppData)) {
        try { $canonicalPath = [IO.Path]::GetFullPath((Join-Path $localAppData 'Microsoft\WindowsApps\winget.exe')) }
        catch { $canonicalPath = $null }
    }
    if ($null -ne $canonicalPath -and $fullPath.Equals($canonicalPath, [StringComparison]::OrdinalIgnoreCase)) {
        if (-not $isReparse) {
            $result.Reason = 'WindowsApps winget.exe is not an AppExecutionAlias reparse point'
            return $result
        }
        $tagValue = [int64](Get-SUReparsePointTag -Path $fullPath)
        if ($tagValue -lt 0) { $tagValue += 4294967296 }
        if ($tagValue -ne 2147483675) {
            $result.Reason = ("unexpected reparse point tag 0x{0:X8}" -f $tagValue)
            return $result
        }
        $targetText = Get-SUReparsePointDataText -Path $fullPath
        if ([string]::IsNullOrEmpty($targetText) -or
            $targetText.IndexOf('Microsoft.DesktopAppInstaller_', [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            $result.Reason = 'AppExecutionAlias does not target Microsoft Desktop App Installer'
            return $result
        }
        $result.Trusted = $true
        $result.Kind = 'app_execution_alias'
        return $result
    }

    if ($isReparse) {
        $result.Reason = 'reparse point or symbolic link is not allowed'
        return $result
    }

    $trust = Get-SUWingetTrustConfig -Config $Config
    if ($trust.AllowUntrustedPath -and (Test-SUWingetTrustedPathMatch -Path $fullPath -TrustedPaths $trust.TrustedPaths)) {
        $result.Trusted = $true
        $result.Kind = 'configured_whitelist'
        return $result
    }

    $systemRoot = [string]$env:SystemRoot
    if (-not [string]::IsNullOrWhiteSpace($systemRoot)) {
        try { $systemFull = [IO.Path]::GetFullPath($systemRoot).TrimEnd('\') }
        catch { $systemFull = '' }
        if (-not [string]::IsNullOrWhiteSpace($systemFull)) {
            $inSystem32 = $fullPath.StartsWith(($systemFull + '\System32\'), [StringComparison]::OrdinalIgnoreCase)
            $inSysWow64 = $fullPath.StartsWith(($systemFull + '\SysWOW64\'), [StringComparison]::OrdinalIgnoreCase)
            if ($inSystem32 -or $inSysWow64) {
                $signature = $null
                try { $signature = Get-AuthenticodeSignature -LiteralPath $fullPath -ErrorAction SilentlyContinue } catch { $signature = $null }
                $validMicrosoft = ($null -ne $signature -and $signature.Status -eq 'Valid' -and
                    $null -ne $signature.SignerCertificate -and $signature.SignerCertificate.Subject -match 'Microsoft')
                if ($validMicrosoft) {
                    $result.Trusted = $true
                    $result.Kind = 'signed_system'
                    return $result
                }
                $statusText = if ($null -ne $signature) { [string]$signature.Status } else { 'Unknown' }
                $result.Reason = "Authenticode signature is not a valid Microsoft signature (status: $statusText)"
                return $result
            }
        }
    }

    $signatureStatus = ''
    try {
        $sig = Get-AuthenticodeSignature -LiteralPath $fullPath -ErrorAction SilentlyContinue
        if ($null -ne $sig) { $signatureStatus = [string]$sig.Status }
    }
    catch { }
    if ([string]::IsNullOrWhiteSpace($signatureStatus)) {
        $result.Reason = 'path is outside the trusted WindowsApps location and is not listed in winget.trustedPaths'
    }
    else {
        $result.Reason = "path is outside the trusted WindowsApps location and is not listed in winget.trustedPaths (Authenticode status: $signatureStatus)"
    }
    return $result
}

function Resolve-SUWingetExecutablePath {
    $candidate = $null
    $command = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
    if ($null -ne $command -and -not [string]::IsNullOrWhiteSpace([string]$command.Source)) {
        $candidate = [string]$command.Source
    }
    else {
        $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
        if ([string]::IsNullOrWhiteSpace($localAppData)) { $localAppData = [string]$env:LOCALAPPDATA }
        if (-not [string]::IsNullOrWhiteSpace($localAppData)) {
            $canonicalPath = Join-Path $localAppData 'Microsoft\WindowsApps\winget.exe'
            if (Test-Path -LiteralPath $canonicalPath) { $candidate = $canonicalPath }
        }
    }
    if ([string]::IsNullOrWhiteSpace($candidate)) {
        throw (Get-SUText 'error.winget_missing')
    }
    $config = $null
    try { $config = Read-SUConfig } catch { $config = $null }
    $decision = Get-SUWingetExecutableTrustDecision -CandidatePath $candidate -Config $config
    if (-not $decision.Trusted) {
        $message = Get-SUText 'error.winget_untrusted_path' @($candidate, $decision.Reason)
        if ($message -eq 'error.winget_untrusted_path') {
            $message = "Refusing to run untrusted winget.exe at '$candidate': $($decision.Reason)"
        }
        throw $message
    }
    return ([IO.Path]::GetFullPath($candidate))
}

function Get-SUScopedResourceName {
    param(
        [Parameter(Mandatory = $true)][string]$Kind,
        [string]$RootPath
    )
    $root = if ($RootPath) { [IO.Path]::GetFullPath($RootPath).TrimEnd('\') } else { Get-SURootPath }
    $defaultRoot = [IO.Path]::GetFullPath((Get-SUDefaultRoot)).TrimEnd('\')
    if ($root.Equals($defaultRoot, [StringComparison]::OrdinalIgnoreCase)) {
        return "Local\SilentUpdate.$Kind"
    }
    $suffix = Get-SUStringHash -Text $root
    return "Local\SilentUpdate.$Kind.$suffix"
}
