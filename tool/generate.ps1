$ErrorActionPreference = 'Stop'

if ($args.Count -gt 1 -or ($args.Count -eq 1 -and $args[0] -ne '--check')) {
    [Console]::Error.WriteLine('Usage: tool/generate.ps1 [--check]')
    exit 64
}
$check = $args.Count -eq 1
$root = Split-Path -Parent $PSScriptRoot
$dotnetProject = Join-Path $root 'packages\tuna-contract-dotnet\src\Tuna.Contract\Tuna.Contract.csproj'

function Read-Binding([string] $path) {
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    return $utf8.GetString([IO.File]::ReadAllBytes($path)).Replace("`r`n", "`n")
}

foreach ($name in @('protoc', 'protoc-gen-go', 'protoc-gen-go-grpc', 'dotnet')) {
    if (-not (Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine("$name not found; configure the pinned Windows toolchain.")
        exit 69
    }
}

$temporary = Join-Path ([IO.Path]::GetTempPath()) ('tuna-generate-' + [guid]::NewGuid().ToString('N'))
Push-Location -LiteralPath $root
try {
    [IO.Directory]::CreateDirectory((Join-Path $temporary 'go')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $temporary 'csharp')) | Out-Null

    # The C# gRPC plugin comes from the Grpc.Tools package pinned in
    # Directory.Packages.props and packages.lock.json; global.json in the
    # repository root selects the pinned .NET SDK.
    $dotnet = Get-Command -Name dotnet -CommandType Application | Select-Object -First 1
    $restore = & $dotnet.Source restore $dotnetProject --locked-mode --verbosity quiet 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet restore failed with exit $LASTEXITCODE`n$restore"
    }
    $grpcTools = (& $dotnet.Source msbuild $dotnetProject '-getProperty:PkgGrpc_Tools' | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $grpcTools) {
        throw 'Cannot locate the restored Grpc.Tools package.'
    }
    $csharpPlugin = Join-Path $grpcTools 'tools\windows_x64\grpc_csharp_plugin.exe'
    if (-not (Test-Path -LiteralPath $csharpPlugin -PathType Leaf)) {
        throw "grpc_csharp_plugin not found at $csharpPlugin"
    }

    $protoc = Get-Command -Name protoc -CommandType Application | Select-Object -First 1
    & $protoc.Source "-I=$(Join-Path $root 'docs')" `
        "--go_out=$(Join-Path $temporary 'go')" '--go_opt=paths=source_relative' `
        "--go-grpc_out=$(Join-Path $temporary 'go')" '--go-grpc_opt=paths=source_relative' `
        "--csharp_out=$(Join-Path $temporary 'csharp')" `
        "--plugin=protoc-gen-grpc=$csharpPlugin" `
        "--grpc_out=$(Join-Path $temporary 'csharp')" '--grpc_opt=no_server' `
        'tuna.proto'
    if ($LASTEXITCODE -ne 0) {
        throw "protoc failed with exit $LASTEXITCODE"
    }

    $targets = [ordered]@{
        'go\tuna.pb.go' = 'apps\tuna\gen\tunapb\tuna.pb.go'
        'go\tuna_grpc.pb.go' = 'apps\tuna\gen\tunapb\tuna_grpc.pb.go'
        'csharp\Tuna.cs' = 'packages\tuna-contract-dotnet\src\Tuna.Contract\Tuna.cs'
        'csharp\TunaGrpc.cs' = 'packages\tuna-contract-dotnet\src\Tuna.Contract\TunaGrpc.cs'
    }
    foreach ($name in $targets.Keys) {
        if (-not (Test-Path -LiteralPath (Join-Path $temporary $name) -PathType Leaf)) {
            throw "protoc did not produce $name"
        }
    }

    $stale = $false
    foreach ($name in $targets.Keys) {
        $generated = Join-Path $temporary $name
        $relative = $targets[$name]
        $target = Join-Path $root $relative
        if ($check) {
            $same = (Test-Path -LiteralPath $target -PathType Leaf) -and (
                (Read-Binding $generated) -ceq (Read-Binding $target)
            )
            if (-not $same) {
                [Console]::Error.WriteLine("Stale: $relative")
                $stale = $true
            }
        } else {
            [IO.Directory]::CreateDirectory((Split-Path -Parent $target)) | Out-Null
            Copy-Item -LiteralPath $generated -Destination $target -Force
            Write-Output "Generated: $relative"
        }
    }
    if ($stale) {
        [Console]::Error.WriteLine('Bindings are out of date; run tool/generate.ps1.')
        exit 1
    }
    if ($check) {
        Write-Output 'Go and C# bindings are up to date.'
    }
} catch {
    [Console]::Error.WriteLine("Binding generation failed: $($_.Exception.Message)")
    exit 1
} finally {
    Pop-Location
    if (Test-Path -LiteralPath $temporary) {
        [IO.Directory]::Delete($temporary, $true)
    }
}
