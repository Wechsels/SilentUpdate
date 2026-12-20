[CmdletBinding()]
param(
    [string]$RemoteUrl = 'https://github.com/Wechsels/SilentUpdate.git',
    [string]$Repository = 'Wechsels/SilentUpdate',
    [string]$Tag = 'v1.1.0',
    [ValidateSet('public', 'private')]
    [string]$Visibility = 'public',
    [switch]$SkipTests,
    [switch]$ValidateOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
$version = (Get-Content -LiteralPath (Join-Path $projectRoot 'VERSION') -Raw -Encoding UTF8).Trim()
if ([string]::IsNullOrWhiteSpace($Tag)) { $Tag = "v$version" }

function Invoke-Git {
    param([string[]]$Arguments)
    & git -C $projectRoot @Arguments
    if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') failed with exit code $LASTEXITCODE" }
}

$status = & git -C $projectRoot status --porcelain
if ($LASTEXITCODE -ne 0) { throw 'Not a Git repository.' }
$dirty = @($status | Where-Object { $_ -and $_ -notmatch '^\?\? dist/' }).Count -gt 0
$remotes = @(& git -C $projectRoot remote)
$origin = if ($remotes -contains 'origin') { (& git -C $projectRoot remote get-url origin).Trim() } else { $null }
$gh = Get-Command gh.exe -ErrorAction SilentlyContinue
$authOk = $false
if ($null -ne $gh) {
    & gh auth status *> $null
    $authOk = ($LASTEXITCODE -eq 0)
}

if ($ValidateOnly) {
    [pscustomobject]@{
        ProjectRoot = $projectRoot
        Version = $version
        Tag = $Tag
        Repository = $Repository
        Origin = $origin
        WorktreeClean = (-not $dirty)
        GhInstalled = ($null -ne $gh)
        GhAuthenticated = $authOk
        ReleaseExeExists = (Test-Path -LiteralPath (Join-Path $projectRoot 'dist\SilentUpdate.exe'))
        ReleaseArchiveExists = (Test-Path -LiteralPath (Join-Path $projectRoot "dist\SilentUpdate-v$version-win.zip"))
    } | Format-List
    if ($dirty) { Write-Host 'Validation warning: commit changes before publishing.' }
    if (-not $authOk) { Write-Host 'Validation warning: run "gh auth login" before publishing.' }
    exit 0
}

if ($dirty) { throw 'The Git worktree is dirty. Commit or stash changes before publishing.' }
if ($null -eq $gh) { throw 'GitHub CLI (gh.exe) is not installed.' }
if (-not $authOk) {
    throw 'GitHub CLI is not authenticated. Run "gh auth login" in an interactive terminal, then rerun this script.'
}

if ($null -eq $origin) {
    Invoke-Git -Arguments @('remote', 'add', 'origin', $RemoteUrl)
}
elseif ($origin.TrimEnd('/') -ne $RemoteUrl.TrimEnd('/')) {
    throw "origin is $origin, expected $RemoteUrl. Update the remote explicitly before publishing."
}

$repoExists = $false
& gh repo view $Repository *> $null
if ($LASTEXITCODE -eq 0) {
    $repoExists = $true
}
if (-not $repoExists) {
    Write-Host "Creating GitHub repository $Repository ($Visibility)..."
    & gh repo create $Repository "--$Visibility" --source $projectRoot --remote origin --description 'Silent, idle-aware Windows software maintenance with tray settings UI'
    if ($LASTEXITCODE -ne 0) { throw "gh repo create failed with exit code $LASTEXITCODE" }
}

if (-not $SkipTests) {
    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'tests\Run-Release-Tests.ps1')
    if ($LASTEXITCODE -ne 0) { throw 'Release test suite failed.' }
}
else {
    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'build\Build-Release.ps1')
    if ($LASTEXITCODE -ne 0) { throw 'Release build failed.' }
}

Invoke-Git -Arguments @('push', '-u', 'origin', 'main')
$existingTag = & git -C $projectRoot tag --list $Tag
if ([string]::IsNullOrWhiteSpace(($existingTag -join ''))) {
    Invoke-Git -Arguments @('tag', '-a', $Tag, '-m', "SilentUpdate $Tag")
}
Invoke-Git -Arguments @('push', 'origin', $Tag)

& gh release view $Tag --repo $Repository *> $null
$releaseExists = ($LASTEXITCODE -eq 0)
$assets = @(
    (Join-Path $projectRoot "dist\SilentUpdate.exe"),
    (Join-Path $projectRoot "dist\SilentUpdate-v$version-win.zip"),
    (Join-Path $projectRoot 'dist\SHA256SUMS.txt')
)
if ($releaseExists) {
    & gh release upload $Tag @assets --repo $Repository --clobber
}
else {
    & gh release create $Tag @assets --repo $Repository --verify-tag --title "SilentUpdate $Tag" --notes-file (Join-Path $projectRoot "docs\RELEASE_NOTES_v$version.md")
}
if ($LASTEXITCODE -ne 0) { throw "GitHub Release publishing failed with exit code $LASTEXITCODE" }
Write-Host "Published https://github.com/$Repository/releases/tag/$Tag"
