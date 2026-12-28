# Assemble the flat runtime expected by the installed scripts.
[CmdletBinding()]
param([string]$Destination = (Join-Path ([IO.Path]::GetTempPath()) ('HEVC-' + [guid]::NewGuid())))
$ErrorActionPreference = 'Stop'
$target = New-Item -ItemType Directory -Path $Destination
$folders = @(
    'launchers'
    'queue'
    'policies'
    'notifications'
    'cleanup'
    'encoding'
)
foreach ($folder in $folders) {
    $source = Join-Path $PSScriptRoot $folder
    foreach ($file in Get-ChildItem -LiteralPath $source -File -Force) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked input $file" }
        [IO.File]::Copy($file.FullName, (Join-Path $target.FullName $file.Name))
    }
}
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'tests') -Destination $target.FullName -Recurse
$target.FullName
