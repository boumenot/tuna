$ErrorActionPreference = 'Stop'

if ($args.Count -gt 1 -or ($args.Count -eq 1 -and $args[0] -ne '--check')) {
    [Console]::Error.WriteLine('Usage: tool/generate.ps1 [--check]')
    exit 64
}
$check = $args.Count -eq 1
$root = Split-Path -Parent $PSScriptRoot

function Read-Binding([string] $path) {
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    return $utf8.GetString([IO.File]::ReadAllBytes($path)).Replace("`r`n", "`n")
}

foreach ($name in @('protoc', 'protoc-gen-go', 'protoc-gen-go-grpc')) {
    if (-not (Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine("$name not found; configure the pinned Windows toolchain.")
        exit 69
    }
}

$temporary = Join-Path ([IO.Path]::GetTempPath()) ('tuna-generate-' + [guid]::NewGuid().ToString('N'))
try {
    [IO.Directory]::CreateDirectory($temporary) | Out-Null
    $protoc = Get-Command -Name protoc -CommandType Application | Select-Object -First 1
    & $protoc.Source "-I=$(Join-Path $root 'docs')" `
        "--go_out=$temporary" '--go_opt=paths=source_relative' `
        "--go-grpc_out=$temporary" '--go-grpc_opt=paths=source_relative' `
        'tuna.proto'
    if ($LASTEXITCODE -ne 0) {
        throw "protoc failed with exit $LASTEXITCODE"
    }

    $names = @('tuna.pb.go', 'tuna_grpc.pb.go')
    foreach ($name in $names) {
        if (-not (Test-Path -LiteralPath (Join-Path $temporary $name) -PathType Leaf)) {
            throw "protoc did not produce $name"
        }
    }

    $stale = $false
    foreach ($name in $names) {
        $generated = Join-Path $temporary $name
        $relative = Join-Path 'apps\tuna\gen\tunapb' $name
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
        Write-Output 'Go bindings are up to date.'
    }
} catch {
    [Console]::Error.WriteLine("Binding generation failed: $($_.Exception.Message)")
    exit 1
} finally {
    if (Test-Path -LiteralPath $temporary) {
        [IO.Directory]::Delete($temporary, $true)
    }
}
