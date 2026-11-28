param(
    [Parameter(Mandatory = $true)]
    [string] $Destination
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$created = $false

function Get-Sha256([string] $path) {
    $algorithm = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($path)
    try {
        return [BitConverter]::ToString($algorithm.ComputeHash($stream)).Replace('-', '').ToLowerInvariant()
    } finally {
        $stream.Dispose()
        $algorithm.Dispose()
    }
}

try {
    if (-not [Runtime.InteropServices.RuntimeInformation]::IsOSPlatform(
            [Runtime.InteropServices.OSPlatform]::Windows) -or
        [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() -ne 'X64') {
        throw 'The Windows toolchain supports x64 hosts only.'
    }
    if (-not [IO.Path]::IsPathRooted($Destination) -or $Destination -match '^[A-Za-z]:[^\\/]') {
        throw 'Destination must be an absolute path.'
    }
    $Destination = [IO.Path]::GetFullPath($Destination)
    if (Test-Path -LiteralPath $Destination) {
        throw "Destination already exists: $Destination"
    }
    $manifest = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'windows-toolchain.json') | ConvertFrom-Json
    $versions = $manifest.versions
    $hashes = $manifest.sha256
    foreach ($name in @('dart', 'dotnet', 'go', 'protoc', 'protoc-gen-go', 'protoc-gen-go-grpc', 'tlaplus')) {
        if (-not $versions.$name -or $hashes.$name -notmatch '^[0-9a-f]{64}$') {
            throw "Missing or invalid Windows toolchain pin: $name"
        }
    }
    $tar = Get-Command -Name tar.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Directory]::CreateDirectory($Destination) | Out-Null
    $created = $true
    $downloads = Join-Path $Destination 'downloads'
    [IO.Directory]::CreateDirectory($downloads) | Out-Null

    $assets = @(
        @{
            Name = 'dart.zip'
            Url = "https://storage.googleapis.com/dart-archive/channels/stable/release/$($versions.dart)/sdk/dartsdk-windows-x64-release.zip"
            Hash = $hashes.dart
        },
        @{
            Name = 'dotnet.zip'
            Url = "https://builds.dotnet.microsoft.com/dotnet/Sdk/$($versions.dotnet)/dotnet-sdk-$($versions.dotnet)-win-x64.zip"
            Hash = $hashes.dotnet
        },
        @{
            Name = 'go.zip'
            Url = "https://go.dev/dl/go$($versions.go).windows-amd64.zip"
            Hash = $hashes.go
        },
        @{
            Name = 'protoc.zip'
            Url = "https://github.com/protocolbuffers/protobuf/releases/download/v$($versions.protoc)/protoc-$($versions.protoc)-win64.zip"
            Hash = $hashes.protoc
        },
        @{
            Name = 'protoc-gen-go.zip'
            Url = "https://github.com/protocolbuffers/protobuf-go/releases/download/v$($versions.'protoc-gen-go')/protoc-gen-go.v$($versions.'protoc-gen-go').windows.amd64.zip"
            Hash = $hashes.'protoc-gen-go'
        },
        @{
            Name = 'protoc-gen-go-grpc.tar.gz'
            Url = "https://github.com/grpc/grpc-go/releases/download/cmd/protoc-gen-go-grpc/v$($versions.'protoc-gen-go-grpc')/protoc-gen-go-grpc.v$($versions.'protoc-gen-go-grpc').windows.amd64.tar.gz"
            Hash = $hashes.'protoc-gen-go-grpc'
        },
        @{
            Name = 'tla2tools.jar'
            Url = "https://github.com/tlaplus/tlaplus/releases/download/v$($versions.tlaplus)/tla2tools.jar"
            Hash = $hashes.tlaplus
        }
    )
    foreach ($asset in $assets) {
        $path = Join-Path $downloads $asset.Name
        Write-Output "Downloading $($asset.Name)"
        Invoke-WebRequest -UseBasicParsing -Uri $asset.Url -OutFile $path
        $actual = Get-Sha256 $path
        if ($actual -ne $asset.Hash) {
            throw "SHA-256 mismatch for $($asset.Name): expected $($asset.Hash), got $actual"
        }
    }

    [IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $downloads 'dart.zip'), $Destination)
    [IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $downloads 'dotnet.zip'), (Join-Path $Destination 'dotnet'))
    [IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $downloads 'go.zip'), $Destination)
    [IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $downloads 'protoc.zip'), (Join-Path $Destination 'protoc'))
    $plugins = Join-Path $Destination 'plugins'
    [IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $downloads 'protoc-gen-go.zip'), $plugins)
    & $tar.Source -xzf (Join-Path $downloads 'protoc-gen-go-grpc.tar.gz') -C $plugins
    if ($LASTEXITCODE -ne 0) {
        throw "Cannot extract protoc-gen-go-grpc (exit $LASTEXITCODE)."
    }
    [IO.File]::Move((Join-Path $downloads 'tla2tools.jar'), (Join-Path $Destination 'tla2tools.jar'))
    foreach ($asset in $assets) {
        [IO.File]::Delete((Join-Path $downloads $asset.Name))
    }
    [IO.Directory]::Delete($downloads)
    Write-Output "Installed pinned Windows toolchain in $Destination. No PATH or machine settings were changed."
} catch {
    [Console]::Error.WriteLine("Windows toolchain setup failed: $($_.Exception.Message)")
    if ($created) {
        [Console]::Error.WriteLine("Partial files remain at $Destination; inspect them before retrying.")
    }
    exit 1
}
