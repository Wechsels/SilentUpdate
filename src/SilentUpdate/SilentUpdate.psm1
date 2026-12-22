$script:SUModuleDir = $PSScriptRoot
$script:SURoot = $null
$script:SUMessagesPath = $null
$script:SUMessages = $null

# Explicit allow-list of private scripts. Loading is never driven by a wildcard so that a
# user-writable runtime directory cannot inject an extra .ps1 into every module import.
# Keep this list in alphabetical order and add new private scripts here explicitly.
$script:SUPrivateScriptAllowList = @(
    'Cli.ps1'
    'Config.ps1'
    'Elevation.ps1'
    'Environment.ps1'
    'History.ps1'
    'Install.ps1'
    'Logging.ps1'
    'Maintenance.ps1'
    'Monitor.ps1'
    'Probes.ps1'
    'Scheduler.ps1'
    'State.ps1'
    'Winget.ps1'
)

$privateDir = Join-Path $PSScriptRoot 'Private'
$privateDirItem = Get-Item -LiteralPath $privateDir -Force -ErrorAction Stop
if ($privateDirItem.PSIsContainer -ne $true) {
    throw "SilentUpdate private module directory is not a directory: $privateDir"
}
if (($privateDirItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "SilentUpdate private module directory must not be a reparse point: $privateDir"
}

$trustedOwnerSids = @(
    'S-1-5-18',
    'S-1-5-32-544',
    'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
)
$machineRoots = New-Object 'System.Collections.Generic.List[string]'
foreach ($rootCandidate in @(
        [Environment]::GetFolderPath('CommonApplicationData'),
        $env:ProgramFiles,
        $env:SystemRoot)) {
    if (-not [string]::IsNullOrWhiteSpace($rootCandidate)) {
        try {
            $fullCandidate = [IO.Path]::GetFullPath($rootCandidate).TrimEnd('\')
            if (-not $machineRoots.Contains($fullCandidate)) { $machineRoots.Add($fullCandidate) }
        }
        catch { }
    }
}
$privateDirFull = [IO.Path]::GetFullPath($privateDir).TrimEnd('\')
$isMachineWide = $false
foreach ($machineRoot in $machineRoots) {
    if ($privateDirFull.StartsWith(($machineRoot + '\'), [StringComparison]::OrdinalIgnoreCase)) {
        $isMachineWide = $true
        break
    }
}
$writeRightsMask = [Security.AccessControl.FileSystemRights]::WriteData -bor
    [Security.AccessControl.FileSystemRights]::AppendData -bor
    [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
    [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
    [Security.AccessControl.FileSystemRights]::Delete -bor
    [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
    [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
    [Security.AccessControl.FileSystemRights]::TakeOwnership
if ($isMachineWide) {
    $moduleRootFull = [IO.Path]::GetFullPath($PSScriptRoot)
    $aclTargets = @($moduleRootFull)
    foreach ($moduleEntry in @('SilentUpdate.psd1', 'SilentUpdate.psm1')) {
        $moduleEntryPath = Join-Path $moduleRootFull $moduleEntry
        if (Test-Path -LiteralPath $moduleEntryPath) { $aclTargets += $moduleEntryPath }
    }
    $aclTargets += $privateDirFull
    foreach ($entryName in $script:SUPrivateScriptAllowList) {
        $aclTargets += (Join-Path $privateDirFull $entryName)
    }
    foreach ($aclTarget in $aclTargets) {
        if (-not (Test-Path -LiteralPath $aclTarget)) { continue }
        $aclItem = Get-Item -LiteralPath $aclTarget -Force -ErrorAction Stop
        $isDirectoryTarget = [bool]$aclItem.PSIsContainer
        try {
            if ($isDirectoryTarget) { $acl = (New-Object IO.DirectoryInfo($aclTarget)).GetAccessControl() }
            else { $acl = (New-Object IO.FileInfo($aclTarget)).GetAccessControl() }
        }
        catch {
            throw "Unable to inspect SilentUpdate module ACL: $aclTarget"
        }
        $ownerSid = $acl.GetOwner([Security.Principal.SecurityIdentifier])
        if ($null -eq $ownerSid -or -not ($trustedOwnerSids -contains $ownerSid.Value)) {
            $ownerText = if ($null -ne $ownerSid) { $ownerSid.Value } else { 'unknown' }
            throw "Refusing to load SilentUpdate module from a machine-wide location with an untrusted owner (${ownerText}): $aclTarget"
        }
        foreach ($rule in @($acl.Access)) {
            if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
            if (($rule.FileSystemRights -band $writeRightsMask) -eq 0) { continue }
            if ($isDirectoryTarget -and (($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0)) { continue }
            $ruleSid = $null
            try {
                $ruleSid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier])
            }
            catch { $ruleSid = $null }
            if ($null -eq $ruleSid -or -not ($trustedOwnerSids -contains $ruleSid.Value)) {
                $identityText = [string]$rule.IdentityReference
                throw "Refusing to load SilentUpdate module from a machine-wide location writable by an untrusted principal (${identityText}): $aclTarget"
            }
        }
    }
}

$allowedNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($entryName in $script:SUPrivateScriptAllowList) { [void]$allowedNames.Add($entryName) }

$unexpectedScripts = New-Object 'System.Collections.Generic.List[string]'
$existingScripts = @()
try {
    $existingScripts = @(Get-ChildItem -LiteralPath $privateDir -Filter '*.ps1' -File -ErrorAction SilentlyContinue)
}
catch { $existingScripts = @() }
foreach ($existing in $existingScripts) {
    if (-not $allowedNames.Contains($existing.Name)) {
        $unexpectedScripts.Add($existing.Name)
    }
}

foreach ($entryName in $script:SUPrivateScriptAllowList) {
    $entryPath = Join-Path $privateDir $entryName
    $entryItem = Get-Item -LiteralPath $entryPath -Force -ErrorAction SilentlyContinue
    if ($null -eq $entryItem -or $entryItem.PSIsContainer) {
        throw "SilentUpdate private script is missing: $entryName"
    }
    if (($entryItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "SilentUpdate private script must not be a reparse point: $entryName"
    }
    . $entryPath
}

if ($unexpectedScripts.Count -gt 0) {
    $unexpectedList = @($unexpectedScripts | Sort-Object)
    $warningText = 'SilentUpdate ignored unexpected private script(s) not present in the module allow-list: ' + ($unexpectedList -join ', ')
    Write-Warning $warningText
    try {
        if (Get-Command -Name 'Write-SULog' -ErrorAction SilentlyContinue) {
            $candidateRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
            if (-not [string]::IsNullOrWhiteSpace($candidateRoot) -and
                (Test-Path -LiteralPath (Join-Path $candidateRoot 'resources\messages.json'))) {
                if ([string]::IsNullOrWhiteSpace($script:SURoot)) {
                    Initialize-SUEnvironment -RootPath $candidateRoot
                }
                Write-SULog -Event 'module_unexpected_scripts' -Level 'WARN' -Message $warningText -Data @{ files = ($unexpectedList -join ',') }
            }
        }
    }
    catch { }
}

Export-ModuleMember -Function '*'
