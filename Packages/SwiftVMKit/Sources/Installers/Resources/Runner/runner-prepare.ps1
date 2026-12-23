# Unpacks GitHub's runner in a Windows copy, as the account that it runs as.
#
# Usage: runner-prepare.ps1 <file name of the runner's package>
param([Parameter(Mandatory = $true)][string]$Package)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

New-Item -ItemType Directory -Path runner | Out-Null
# Windows' own tar unpacks a zip file many times faster than Expand-Archive.
tar.exe -xf $Package -C runner
if ($LASTEXITCODE -ne 0) { throw "tar.exe ended with status $LASTEXITCODE" }
Remove-Item -LiteralPath $Package
