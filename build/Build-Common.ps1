function Test-FileHasMotw {
    param([Parameter(Mandatory = $true)][string]$Path)
    $streams = @(Get-Item -LiteralPath $Path -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue)
    return ($streams.Count -gt 0)
}

function Get-FileMotwText {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-FileHasMotw -Path $Path)) { return '' }
    return ((Get-Content -LiteralPath ($Path + ':Zone.Identifier') -ErrorAction Stop) -join "`n")
}

function Remove-TrustedMotw {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$AllowedRoot
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "MOTW target does not exist: $Path"
    }
    $fullPath = [IO.Path]::GetFullPath($Path)
    $fullRoot = [IO.Path]::GetFullPath($AllowedRoot).TrimEnd('\') + '\'
    if (-not $fullPath.StartsWith($fullRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to unblock a file outside the explicit output root. Path=$fullPath Root=$fullRoot"
    }

    $wasMarked = Test-FileHasMotw -Path $fullPath
    if ($wasMarked) {
        Unblock-File -LiteralPath $fullPath -ErrorAction Stop
    }
    if (Test-FileHasMotw -Path $fullPath) {
        throw "Zone.Identifier is still present after Unblock-File: $fullPath"
    }
    return [pscustomobject]@{
        Path        = $fullPath
        WasMarked   = $wasMarked
        NowUnblocked = $true
    }
}

if (-not ('SilentUpdateIntegrityNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class SilentUpdateIntegrityNative {
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    private static extern uint GetNamedSecurityInfo(string objectName, int objectType, uint securityInfo,
        out IntPtr owner, out IntPtr group, out IntPtr dacl, out IntPtr sacl, out IntPtr securityDescriptor);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    private static extern bool ConvertSidToStringSid(IntPtr sid, out IntPtr stringSid);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr handle);

    private const uint LABEL_SECURITY_INFORMATION = 0x00000010;
    private const int SE_FILE_OBJECT = 1;
    private const byte SYSTEM_MANDATORY_LABEL_ACE_TYPE = 0x11;

    public static int GetIntegrityRid(string path) {
        IntPtr owner, group, dacl, sacl, descriptor;
        uint error = GetNamedSecurityInfo(path, SE_FILE_OBJECT, LABEL_SECURITY_INFORMATION,
            out owner, out group, out dacl, out sacl, out descriptor);
        if (error != 0 || descriptor == IntPtr.Zero) return -1;
        try {
            if (sacl == IntPtr.Zero) return 0;
            int aclSize = Marshal.ReadInt16(sacl, 2) & 0xFFFF;
            if (aclSize < 8) return 0;
            IntPtr ace = new IntPtr(sacl.ToInt64() + 8);
            byte aceType = Marshal.ReadByte(ace, 0);
            if (aceType != SYSTEM_MANDATORY_LABEL_ACE_TYPE) return 0;
            IntPtr sid = new IntPtr(ace.ToInt64() + 8);
            IntPtr sidText;
            if (!ConvertSidToStringSid(sid, out sidText)) return -1;
            try {
                string text = Marshal.PtrToStringUni(sidText) ?? "";
                int index = text.LastIndexOf('-');
                int rid;
                if (!string.IsNullOrEmpty(text) && index >= 0 && int.TryParse(text.Substring(index + 1), out rid)) return rid;
                return -1;
            } finally {
                if (sidText != IntPtr.Zero) LocalFree(sidText);
            }
        } catch {
            return -1;
        } finally {
            LocalFree(descriptor);
        }
    }
}
'@
}

function Get-FileIntegrityRid {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return -1 }
    return [SilentUpdateIntegrityNative]::GetIntegrityRid([IO.Path]::GetFullPath($Path))
}

function Get-FileIntegrityLevelName {
    param([Parameter(Mandatory = $true)][string]$Path)
    $rid = Get-FileIntegrityRid -Path $Path
    if ($rid -lt 0) { return 'Unknown' }
    if ($rid -eq 0) { return 'DefaultMedium' }
    if ($rid -lt 4096) { return 'Untrusted' }
    if ($rid -lt 8192) { return 'Low' }
    if ($rid -lt 8448) { return 'Medium' }
    if ($rid -lt 12288) { return 'MediumPlus' }
    return 'High'
}

function Set-FileIntegrityAtLeastMedium {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$Directory
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Integrity target does not exist: $Path"
    }
    $currentRid = Get-FileIntegrityRid -Path $Path
    # Rid 0 means no explicit label: the process inherits its caller's level.
    # Only raise files explicitly marked below Medium (for example Low-labelled workspaces).
    if ($currentRid -le 0 -or $currentRid -ge 8192) { return }
    $spec = if ($Directory) { '(OI)(CI)Medium' } else { 'Medium' }
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    $result = & $icacls $Path /setintegritylevel $spec 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to set Medium integrity on ${Path}: $($result -join ' ')"
    }
    $after = Get-FileIntegrityRid -Path $Path
    if ($after -lt 8192) {
        throw "Integrity level is still below Medium after update: $Path (rid=$after)"
    }
}
