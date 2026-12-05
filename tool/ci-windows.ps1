$ErrorActionPreference = 'Stop'

# This bootstrap exception belongs only to a disposable hosted job, not a
# developer machine or a persistent self-hosted runner.
if ($env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:RUNNER_OS -ne 'Windows' -or $env:RUNNER_ARCH -ne 'X64' -or
    -not $env:RUNNER_TEMP) {
    throw 'CI bootstrap requires a disposable GitHub-hosted Windows x64 job.'
}

function Invoke-Checked([string] $Executable, [string[]] $Arguments) {
    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Executable $($Arguments -join ' ') failed (exit $LASTEXITCODE)."
    }
}

$root = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $root
$sdk = Join-Path $env:RUNNER_TEMP 'tuna-toolchain'
Invoke-Checked 'powershell.exe' @(
    '-NoProfile', '-NonInteractive', '-File',
    (Join-Path $PSScriptRoot 'setup-windows-toolchain.ps1'),
    '-Destination', $sdk
)
$env:GOROOT = Join-Path $sdk 'go'
$env:GOTOOLCHAIN = 'local'
$env:GOENV = 'off'
$env:GOTELEMETRY = 'off'
$env:GOPATH = Join-Path $sdk 'go-work'
$env:GOCACHE = Join-Path $sdk 'go-build-cache'
$env:PUB_CACHE = Join-Path $sdk 'pub-cache'
$env:TLA2TOOLS_JAR = Join-Path $sdk 'tla2tools.jar'
$env:DOTNET_ROOT = Join-Path $sdk 'dotnet'
$env:DOTNET_CLI_HOME = Join-Path $sdk 'dotnet-home'
$env:NUGET_PACKAGES = Join-Path $sdk 'nuget-packages'
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
$env:DOTNET_NOLOGO = '1'
$env:Path = (@(
    (Join-Path $sdk 'dart-sdk\bin')
    (Join-Path $sdk 'dotnet')
    (Join-Path $sdk 'go\bin')
    (Join-Path $sdk 'protoc\bin')
    (Join-Path $sdk 'plugins')
) + $env:Path) -join ';'
Invoke-Checked 'powershell.exe' @(
    '-NoProfile', '-NonInteractive', '-File',
    (Join-Path $PSScriptRoot 'check-windows-toolchain.ps1')
)
Invoke-Checked 'dart' @('pub', 'get', '--enforce-lockfile')
Invoke-Checked 'dart' @('analyze')
Invoke-Checked 'dart' @('format', '--output=none', '--set-exit-if-changed', 'tool')
$unformatted = & gofmt -l apps\tuna
if ($LASTEXITCODE -ne 0) {
    throw "gofmt failed (exit $LASTEXITCODE)."
}
if ($unformatted) {
    throw "Go files need formatting:`n$($unformatted -join "`n")"
}
Invoke-Checked 'go' @('-C', 'apps\tuna', 'vet', './...')

# Build one same-checkout broker outside the gate's output directory, so
# check all can replace its own artifacts without replacing a running exe.
$ci = Join-Path $env:RUNNER_TEMP 'tuna-ci'
New-Item -ItemType Directory -Path $ci -ErrorAction Stop | Out-Null
$tuna = Join-Path $ci 'tuna.exe'
Invoke-Checked 'go' @(
    '-C', 'apps\tuna', 'build', '-trimpath', '-o', $tuna, '.'
)
# Hosted images may reserve 49783 in an excluded port range, which refuses
# the bind. This broker is job-local, so fall back to an OS-assigned port.
function Test-LoopbackPort([int]$Port) {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
    try {
        $listener.Start()
        return $listener.LocalEndpoint.Port
    } catch [System.Net.Sockets.SocketException] {
        return 0
    } finally {
        $listener.Stop()
    }
}
$port = Test-LoopbackPort 49783
if ($port -eq 0) {
    & netsh.exe int ipv4 show excludedportrange protocol=tcp
    $port = Test-LoopbackPort 0
    if ($port -eq 0) {
        throw 'No loopback port is available for the CI broker.'
    }
}
$port = "$port"
Write-Host "CI broker port: $port"
$broker = $null
try {
    $broker = Start-Process -FilePath $tuna -ArgumentList @(
        'service', '--port', $port, '--data-dir', 'state'
    ) -WorkingDirectory $ci -PassThru `
        -RedirectStandardOutput (Join-Path $ci 'broker.stdout.log') `
        -RedirectStandardError (Join-Path $ci 'broker.stderr.log')
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    $ready = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($broker.HasExited) {
            throw "CI broker exited before readiness (exit $($broker.ExitCode))."
        }
        $response = & curl.exe --fail --silent --show-error --max-time 2 "http://127.0.0.1:$port/health"
        if ($LASTEXITCODE -eq 0) {
            $health = ($response -join "`n") | ConvertFrom-Json
            if ($health.live -and $health.ready -and $health.serviceIdentity -eq 'tuna') {
                $ready = $true
                break
            }
        }
        Start-Sleep -Milliseconds 250
    }
    if (-not $ready) {
        throw "CI broker did not become ready on port $port within 60 seconds."
    }
    Invoke-Checked $tuna @('status', '--port', $port, '--json')
    Invoke-Checked $tuna @(
        '--port', $port, '--', 'powershell.exe',
        '-NoProfile', '-NonInteractive', '-File',
        (Join-Path $PSScriptRoot 'generate.ps1'), '--check'
    )
    Invoke-Checked $tuna @('--port', $port, '--', 'dart', 'test', 'tool\test')
    Invoke-Checked $tuna @(
        '--port', $port, '--', 'python', 'tool\test\model_command_test.py'
    )
    Invoke-Checked $tuna @('--port', $port, '--', 'dart', 'tool\dev.dart', 'check', 'all')
    # Paired fixture screenshots for human review (docs/design/monitor); the
    # workflow uploads them with the macOS job's.
    $screens = Join-Path $env:RUNNER_TEMP 'monitor-fixtures\windows'
    Add-Type -AssemblyName PresentationCore
    New-Item -ItemType Directory -Path $screens -Force -ErrorAction Stop | Out-Null
    $monitor = Join-Path $root 'build\monitor-windows\TunaMonitor.exe'
    foreach ($fixture in Get-ChildItem -Path (Join-Path $root 'docs\design\monitor\fixtures') -Filter '*.json') {
        $png = Join-Path $screens "$($fixture.BaseName).png"
        $errors = Join-Path $ci "render-$($fixture.BaseName).stderr.log"
        $render = Start-Process -FilePath $monitor -ArgumentList @(
            '--render-fixture', "`"$($fixture.FullName)`"", '--output', "`"$png`""
        ) -NoNewWindow -Wait -PassThru -RedirectStandardError $errors
        if ($render.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $png)) {
            Get-Content -LiteralPath $errors -ErrorAction SilentlyContinue
            throw "Rendering $($fixture.Name) failed (exit $($render.ExitCode))."
        }
        # Opaque, so the screenshot reads on any viewer background.
        $stream = [System.IO.File]::OpenRead($png)
        try {
            $format = [System.Windows.Media.Imaging.BitmapDecoder]::Create(
                $stream, [System.Windows.Media.Imaging.BitmapCreateOptions]::None,
                [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad).Frames[0].Format
        } finally {
            $stream.Dispose()
        }
        if ("$format" -match '^P?(Bgra|Rgba)') {
            throw "Screenshot for $($fixture.Name) has an alpha channel ($format)."
        }
    }
    # Release assets from exactly the artifacts check all validated.
    Invoke-Checked $tuna @('--port', $port, '--', 'dart', 'tool\dev.dart', 'package', 'release')
} finally {
    # No service registration or restart: retire this job's broker only.
    if ($null -ne $broker -and -not $broker.HasExited) {
        Stop-Process -Id $broker.Id -ErrorAction Stop
        $broker.WaitForExit()
    }
    foreach ($name in @('broker.stdout.log', 'broker.stderr.log')) {
        $log = Join-Path $ci $name
        if (Test-Path -LiteralPath $log) {
            Write-Output "=== $name ==="
            Get-Content -LiteralPath $log
        }
    }
}
