param(
    [Parameter(Mandatory = $true)]
    [string] $Path
)

$ErrorActionPreference = 'Stop'
$file = Get-Item -LiteralPath $Path
$version = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($file.FullName).ProductVersion
if ([string]::IsNullOrEmpty($version)) {
    throw "No product version in $Path"
}
$version
