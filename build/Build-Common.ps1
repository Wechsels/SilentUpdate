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
