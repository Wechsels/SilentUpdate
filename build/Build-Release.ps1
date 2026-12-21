[CmdletBinding()]
param(
    [string]$OutputDirectory,
    [string]$SigningPfxPath = $env:SILENTUPDATE_SIGN_PFX,
    [string]$SigningPfxPassword = $env:SILENTUPDATE_SIGN_PFX_PASSWORD,
    [string]$SigningCertThumbprint = $env:SILENTUPDATE_SIGN_CERT_THUMBPRINT,
    [string]$TimestampUrl = $(if ($env:SILENTUPDATE_TIMESTAMP_URL) { $env:SILENTUPDATE_TIMESTAMP_URL } else { 'http://timestamp.digicert.com' }),
    [switch]$RequireSignature
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Build-Common.ps1')
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path $projectRoot 'dist'
}
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
$version = (Get-Content -LiteralPath (Join-Path $projectRoot 'VERSION') -Raw -Encoding UTF8).Trim()
$assemblyInfo = Get-Content -LiteralPath (Join-Path $projectRoot 'app\SilentUpdate.Tray\AssemblyInfo.cs') -Raw -Encoding UTF8
if ($assemblyInfo -notmatch ('AssemblyVersion\("' + [regex]::Escape($version) + '\.0"\)')) {
    throw "VERSION ($version) does not match AssemblyInfo.cs."
}
$psd1 = Get-Content -LiteralPath (Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1') -Raw -Encoding UTF8
if ($psd1 -notmatch ("ModuleVersion\s*=\s*'" + [regex]::Escape($version) + "'")) {
    throw "VERSION ($version) does not match SilentUpdate.psd1."
}
$manifest = Get-Content -LiteralPath (Join-Path $projectRoot 'app\SilentUpdate.Tray\app.manifest') -Raw -Encoding UTF8
if ($manifest -notmatch ('<assemblyIdentity\b[^>]*\bversion="' + [regex]::Escape($version) + '\.0"')) {
    throw "VERSION ($version) does not match app.manifest."
}
$releaseFiles = @('README.md', 'README.zh-CN.md', 'LICENSE', 'VERSION')
foreach ($file in $releaseFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $projectRoot $file) -PathType Leaf)) {
        throw "Required release file was not found: $file"
    }
}

$csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) {
    throw "64-bit .NET Framework C# compiler was not found: $csc"
}
$frameworkDir = Split-Path -Parent $csc
$work = Join-Path $projectRoot 'build\.stage'
$payloadRoot = Join-Path $work 'payload'
$releaseRoot = Join-Path $work 'release'
$payloadZip = Join-Path $work 'SilentUpdate.Payload.zip'
$iconPath = Join-Path $work 'SilentUpdate.ico'
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
[void](New-Item -ItemType Directory -Path $OutputDirectory -Force)
[void](New-Item -ItemType Directory -Path $payloadRoot -Force)
[void](New-Item -ItemType Directory -Path $releaseRoot -Force)

foreach ($file in @('install.ps1', 'uninstall.ps1', 'VERSION')) {
    Copy-Item -LiteralPath (Join-Path $projectRoot $file) -Destination (Join-Path $payloadRoot $file) -Force
}
foreach ($dir in @('src', 'scripts', 'resources')) {
    Copy-Item -LiteralPath (Join-Path $projectRoot $dir) -Destination (Join-Path $payloadRoot $dir) -Recurse -Force
}
# Release-only tooling stays in the repository and is never shipped in the user payload.
foreach ($excluded in @('scripts\Publish-GitHub.ps1')) {
    $excludedPath = Join-Path $payloadRoot $excluded
    if (Test-Path -LiteralPath $excludedPath) {
        Remove-Item -LiteralPath $excludedPath -Force
    }
    if (Test-Path -LiteralPath $excludedPath) {
        throw "Failed to exclude release-only file from payload: $excluded"
    }
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::CreateFromDirectory($payloadRoot, $payloadZip, [IO.Compression.CompressionLevel]::Optimal, $false)

Add-Type -AssemblyName System.Drawing
if (-not ('SilentUpdateTray.Brand' -as [type])) {
    Add-Type -Path (Join-Path $projectRoot 'app\SilentUpdate.Tray\Brand.cs') -ReferencedAssemblies System.Drawing
}
# ICO with a native-size PNG for each Windows shell scale.
$sizes = @(16, 20, 24, 32, 40, 48, 64, 128, 256)
$writer = [IO.BinaryWriter]::new([IO.File]::Create($iconPath))
try {
    $writer.Write([uint16]0)
    $writer.Write([uint16]1)
    $writer.Write([uint16]$sizes.Count)
    $offset = 6 + 16 * $sizes.Count
    $images = foreach ($size in $sizes) {
        $bitmap = [Drawing.Bitmap]::new($size, $size)
        $graphics = [Drawing.Graphics]::FromImage($bitmap)
        $stream = [IO.MemoryStream]::new()
        try {
            [SilentUpdateTray.Brand]::Draw($graphics, 0, 0, $size)
            $bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
            $writer.Write([byte]($size % 256))
            $writer.Write([byte]($size % 256))
            $writer.Write([uint16]0)
            $writer.Write([uint16]1)
            $writer.Write([uint16]32)
            $writer.Write([int]$stream.Length)
            $writer.Write([int]$offset)
            $offset += $stream.Length
            ,$stream.ToArray()
        }
        finally { $stream.Dispose(); $graphics.Dispose(); $bitmap.Dispose() }
    }
    foreach ($image in $images) { $writer.Write([byte[]]$image) }
}
finally { $writer.Dispose() }

$sourceFiles = @(Get-ChildItem -LiteralPath (Join-Path $projectRoot 'app\SilentUpdate.Tray') -Filter '*.cs' -File | Sort-Object Name | ForEach-Object { $_.FullName })
$exePath = Join-Path $OutputDirectory 'SilentUpdate.exe'
$compilerArgs = New-Object 'System.Collections.Generic.List[string]'
foreach ($arg in @(
    '/nologo', '/codepage:65001', '/target:winexe', '/platform:anycpu', '/optimize+', '/debug-', '/checked-',
    "/win32icon:$iconPath",
    "/win32manifest:$(Join-Path $projectRoot 'app\SilentUpdate.Tray\app.manifest')",
    "/resource:$payloadZip,SilentUpdate.Payload.zip",
    "/out:$exePath"
)) { $compilerArgs.Add($arg) }
foreach ($ref in @('mscorlib.dll', 'System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.Web.Extensions.dll', 'System.IO.Compression.dll', 'System.IO.Compression.FileSystem.dll')) {
    $compilerArgs.Add("/reference:$(Join-Path $frameworkDir $ref)")
}
foreach ($source in $sourceFiles) { $compilerArgs.Add($source) }
& $csc @compilerArgs
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exePath)) {
    throw "C# compilation failed with exit code $LASTEXITCODE."
}

$signatureStatus = 'NotSigned'
$signed = $false
$signerSubject = ''
if (-not [string]::IsNullOrWhiteSpace($SigningPfxPath) -or -not [string]::IsNullOrWhiteSpace($SigningCertThumbprint)) {
    if (-not [string]::IsNullOrWhiteSpace($SigningPfxPath) -and -not [string]::IsNullOrWhiteSpace($SigningCertThumbprint)) {
        throw 'Specify either SigningPfxPath or SigningCertThumbprint, not both.'
    }
    $certificate = $null
    try {
        if (-not [string]::IsNullOrWhiteSpace($SigningPfxPath)) {
            if (-not (Test-Path -LiteralPath $SigningPfxPath -PathType Leaf)) {
                throw "Signing PFX was not found: $SigningPfxPath"
            }
            if ([string]::IsNullOrEmpty($SigningPfxPassword)) {
                throw 'SILENTUPDATE_SIGN_PFX_PASSWORD / SigningPfxPassword is required for PFX signing.'
            }
            $certificate = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($SigningPfxPath, $SigningPfxPassword)
        }
        else {
            $thumb = ($SigningCertThumbprint -replace '\s', '').ToUpperInvariant()
            $certificate = Get-ChildItem -Path Cert:\CurrentUser\My | Where-Object { $_.Thumbprint -eq $thumb } | Select-Object -First 1
            if ($null -eq $certificate) {
                throw "Code-signing certificate was not found in Cert:\CurrentUser\My: $thumb"
            }
        }
        if (-not $certificate.HasPrivateKey) {
            throw 'The selected signing certificate does not have an accessible private key.'
        }
        $signature = Set-AuthenticodeSignature -LiteralPath $exePath -Certificate $certificate -HashAlgorithm SHA256 -TimestampServer $TimestampUrl -ErrorAction Stop
        if ($signature.Status -ne 'Valid') {
            throw "Authenticode signing failed: $($signature.Status) $($signature.StatusMessage)"
        }
        $signatureStatus = [string]$signature.Status
        $signed = $true
        $signerSubject = [string]$certificate.Subject
    }
    finally {
        if ($null -ne $certificate) { $certificate.Dispose() }
    }
}
elseif ($RequireSignature) {
    throw 'RequireSignature was set, but no signing certificate was configured via SILENTUPDATE_SIGN_PFX or SILENTUPDATE_SIGN_CERT_THUMBPRINT.'
}

$exeMotw = Remove-TrustedMotw -Path $exePath -AllowedRoot $OutputDirectory
# Compilation inherits the integrity label of the workspace; deliverable binaries must
# run at Medium or higher so the bootstrap can write its per-user temp/log locations.
Set-FileIntegrityAtLeastMedium -Path $exePath

Copy-Item -LiteralPath $exePath -Destination (Join-Path $releaseRoot 'SilentUpdate.exe') -Force
Set-FileIntegrityAtLeastMedium -Path (Join-Path $releaseRoot 'SilentUpdate.exe')
foreach ($file in $releaseFiles) {
    Copy-Item -LiteralPath (Join-Path $projectRoot $file) -Destination (Join-Path $releaseRoot $file) -Force
}
$releaseDocs = Join-Path $releaseRoot 'docs'
[void](New-Item -ItemType Directory -Path $releaseDocs)
foreach ($item in @('images', 'ARCHITECTURE.md', 'TEST_REPORT.md')) {
    Copy-Item -LiteralPath (Join-Path $projectRoot "docs\$item") -Destination $releaseDocs -Recurse
}
$archivePath = Join-Path $OutputDirectory "SilentUpdate-v$version-win.zip"
if (Test-Path -LiteralPath $archivePath) { Remove-Item -LiteralPath $archivePath -Force }
[IO.Compression.ZipFile]::CreateFromDirectory($releaseRoot, $archivePath, [IO.Compression.CompressionLevel]::Optimal, $false)
$archiveMotw = Remove-TrustedMotw -Path $archivePath -AllowedRoot $OutputDirectory
Set-FileIntegrityAtLeastMedium -Path $archivePath

$verifyRoot = Join-Path $work 'verify-extract'
[void](New-Item -ItemType Directory -Path $verifyRoot -Force)
# Staging lives under the possibly Low-labelled workspace; model a normal Medium folder
# before extracting so the archived EXE is verified the way users receive it.
Set-FileIntegrityAtLeastMedium -Path $verifyRoot -Directory
[IO.Compression.ZipFile]::ExtractToDirectory($archivePath, $verifyRoot)
$verifiedExe = Join-Path $verifyRoot 'SilentUpdate.exe'
if (-not (Test-Path -LiteralPath $verifiedExe)) { throw 'Release archive verification failed: SilentUpdate.exe is missing.' }
$exeIntegrityRid = Get-FileIntegrityRid -Path $exePath
$archiveIntegrityRid = Get-FileIntegrityRid -Path $archivePath
$verifiedIntegrityRid = Get-FileIntegrityRid -Path $verifiedExe
if ($exeIntegrityRid -gt 0 -and $exeIntegrityRid -lt 8192) { throw "Release integrity verification failed: dist EXE is below Medium (rid=$exeIntegrityRid)." }
if ($archiveIntegrityRid -gt 0 -and $archiveIntegrityRid -lt 8192) { throw "Release integrity verification failed: archive is below Medium (rid=$archiveIntegrityRid)." }
if ($verifiedIntegrityRid -gt 0 -and $verifiedIntegrityRid -lt 8192) { throw "Release integrity verification failed: extracted EXE is below Medium (rid=$verifiedIntegrityRid)." }
foreach ($requiredFile in ($releaseFiles + @('docs\images\01-overview.png', 'docs\images\mark.png'))) {
    if (-not (Test-Path -LiteralPath (Join-Path $verifyRoot $requiredFile) -PathType Leaf)) {
        throw "Release archive verification failed: $requiredFile is missing."
    }
}
if ((Get-FileHash -LiteralPath $verifiedExe -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $exePath -Algorithm SHA256).Hash) {
    throw 'Release archive verification failed: extracted EXE hash differs from dist EXE.'
}
if (Test-FileHasMotw -Path $verifiedExe) {
    throw 'Release archive verification failed: extracted EXE unexpectedly has Zone.Identifier.'
}

$hashLines = New-Object 'System.Collections.Generic.List[string]'
foreach ($file in @($exePath, $archivePath)) {
    $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
    $hashLines.Add("$hash  $(Split-Path -Leaf $file)")
}
[IO.File]::WriteAllLines((Join-Path $OutputDirectory 'SHA256SUMS.txt'), $hashLines, (New-Object Text.UTF8Encoding($false)))
$info = [pscustomobject]@{
    product = 'SilentUpdate'
    version = $version
    builtAtUtc = [DateTime]::UtcNow.ToString('o')
    executable = (Split-Path -Leaf $exePath)
    executableBytes = (Get-Item -LiteralPath $exePath).Length
    payloadBytes = (Get-Item -LiteralPath $payloadZip).Length
    archive = (Split-Path -Leaf $archivePath)
    archiveBytes = (Get-Item -LiteralPath $archivePath).Length
    sha256 = $hashLines.ToArray()
    motw = [pscustomobject]@{
        exeUnblocked = $true
        archiveUnblocked = $true
        exeWasMarkedBeforeBuildCleanup = $exeMotw.WasMarked
        archiveWasMarkedBeforeBuildCleanup = $archiveMotw.WasMarked
        extractedExeHasMotw = $false
    }
    signature = [pscustomobject]@{
        status = $signatureStatus
        signed = $signed
        signerSubject = $signerSubject
        credentialConfigured = (-not [string]::IsNullOrWhiteSpace($SigningPfxPath) -or -not [string]::IsNullOrWhiteSpace($SigningCertThumbprint))
    }
    integrity = [pscustomobject]@{
        exe = (Get-FileIntegrityLevelName -Path $exePath)
        exeRid = $exeIntegrityRid
        archive = (Get-FileIntegrityLevelName -Path $archivePath)
        archiveRid = $archiveIntegrityRid
        extractedExe = (Get-FileIntegrityLevelName -Path $verifiedExe)
        extractedExeRid = $verifiedIntegrityRid
    }
}
$info | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $OutputDirectory 'build-info.json') -Encoding UTF8
Remove-Item -LiteralPath $work -Recurse -Force
Write-Host ("Built SilentUpdate {0}: {1} bytes, archive {2} bytes" -f $version, $info.executableBytes, $info.archiveBytes)
Write-Host ("MOTW: EXE/archive unblocked; extracted EXE verified clean. Authenticode: {0}" -f $signatureStatus)
if (-not $signed) {
    Write-Host 'Signature note: this is an unsigned development build. A file downloaded from the internet receives a new MOTW and Windows may still show an unknown-publisher warning; configure SILENTUPDATE_SIGN_PFX or SILENTUPDATE_SIGN_CERT_THUMBPRINT for official releases.'
}
