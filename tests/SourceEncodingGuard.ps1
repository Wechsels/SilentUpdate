function Get-SUSourceEncodingViolations {
    param(
        [Parameter(Mandatory = $true)][string]$RootPath
    )

    $root = [IO.Path]::GetFullPath($RootPath).TrimEnd('\')
    $extensions = @('.ps1', '.psd1', '.psm1', '.vbs', '.cs')
    $skipPattern = '^(\.git|dist|tmp|logs|bin|obj|tests\\artifacts|build\\\.stage|\.tmp-[^\\]*)(\\|$)'
    $violations = New-Object 'System.Collections.Generic.List[string]'
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($root)

    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        foreach ($subdirectory in [IO.Directory]::GetDirectories($directory)) {
            $relative = $subdirectory.Substring($root.Length).TrimStart('\')
            if ($relative -match $skipPattern) { continue }
            $pending.Push($subdirectory)
        }
        foreach ($file in [IO.Directory]::GetFiles($directory)) {
            if ($extensions -notcontains [IO.Path]::GetExtension($file).ToLowerInvariant()) { continue }
            $bytes = [IO.File]::ReadAllBytes($file)
            $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
            if ($hasBom) { continue }
            $hasNonAscii = $false
            foreach ($value in $bytes) {
                if ($value -gt 127) { $hasNonAscii = $true; break }
            }
            if ($hasNonAscii) {
                $violations.Add($file.Substring($root.Length).TrimStart('\'))
            }
        }
    }

    return @($violations | Sort-Object)
}
