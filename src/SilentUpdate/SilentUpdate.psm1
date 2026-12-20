$script:SUModuleDir = $PSScriptRoot
$script:SURoot = $null
$script:SUMessagesPath = $null
$script:SUMessages = $null

Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Private') -Filter '*.ps1' -File |
    Sort-Object -Property Name |
    ForEach-Object { . $_.FullName }

Export-ModuleMember -Function '*'
