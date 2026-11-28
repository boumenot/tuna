$ErrorActionPreference = 'Stop'

try {
    if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() -ne 'X64') {
        throw 'The Windows toolchain supports x64 hosts only.'
    }

    $manifest = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'windows-toolchain.json') | ConvertFrom-Json
    $pins = $manifest.versions
    $checks = @(
        @{
            Name = 'Dart'
            Executable = 'dart'
            Arguments = @('--version')
            Version = $pins.dart
            Pattern = '^Dart SDK version: ' + [regex]::Escape($pins.dart) + '\s.* on "windows_x64"$'
        },
        @{
            Name = '.NET SDK'
            Executable = 'dotnet'
            Arguments = @('--version')
            Version = $pins.dotnet
            Pattern = '^' + [regex]::Escape($pins.dotnet) + '$'
        },
        @{
            Name = 'Go'
            Executable = 'go'
            Arguments = @('version')
            Version = $pins.go
            Pattern = '^go version go' + [regex]::Escape($pins.go) + ' windows/amd64$'
        },
        @{
            Name = 'protoc'
            Executable = 'protoc'
            Arguments = @('--version')
            Version = $pins.protoc
            Pattern = '^libprotoc ' + [regex]::Escape($pins.protoc) + '$'
        },
        @{
            Name = 'protoc-gen-go'
            Executable = 'protoc-gen-go'
            Arguments = @('--version')
            Version = $pins.'protoc-gen-go'
            Pattern = '^protoc-gen-go(?:\.exe)? v' + [regex]::Escape($pins.'protoc-gen-go') + '$'
        },
        @{
            Name = 'protoc-gen-go-grpc'
            Executable = 'protoc-gen-go-grpc'
            Arguments = @('--version')
            Version = $pins.'protoc-gen-go-grpc'
            Pattern = '^protoc-gen-go-grpc(?:\.exe)? v?' + [regex]::Escape($pins.'protoc-gen-go-grpc') + '$'
        }
    )

    foreach ($check in $checks) {
        $command = Get-Command -Name $check.Executable -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $arguments = $check.Arguments
        $ErrorActionPreference = 'Continue'
        $output = (& $command.Source @arguments 2>&1 | Out-String).Trim()
        $code = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        if ($code -ne 0 -or $output -notmatch $check.Pattern) {
            throw "$($check.Name) version mismatch; expected $($check.Version), got: $output"
        }
        Write-Output "$($check.Name): $($check.Version)"
    }
    Write-Output 'Windows x64 core toolchain matches the version mirror; Nix checks the mirror against nixpkgs.'
} catch {
    [Console]::Error.WriteLine("Windows toolchain check failed: $($_.Exception.Message)")
    exit 1
}
