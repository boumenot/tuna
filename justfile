set windows-shell := ["pwsh.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-CommandWithArgs"]

# List the commands.
default:
    @just --list

# Check the host toolchain and restore Dart packages [--dry-run | --help].
[unix]
[positional-arguments]
setup *args:
    dart tool/dev.dart setup "$@"

# Check the host toolchain and restore Dart packages [--dry-run | --help].
[windows]
[positional-arguments]
setup *args:
    $ErrorActionPreference = 'Stop'; $forward = @($args | Select-Object -Skip 1); dart tool/dev.dart setup @forward; exit $LASTEXITCODE

# Build artifacts <app|all> without running tests. Run through Tuna.
[unix]
[positional-arguments]
build *args:
    dart tool/dev.dart build "$@"

# Build artifacts <app|all> without running tests. Run through Tuna.
[windows]
[positional-arguments]
build *args:
    $ErrorActionPreference = 'Stop'; $forward = @($args | Select-Object -Skip 1); dart tool/dev.dart build @forward; exit $LASTEXITCODE

# Run application tests <app|all>. Run through Tuna.
[unix]
[positional-arguments]
test *args:
    dart tool/dev.dart test "$@"

# Run application tests <app|all>. Run through Tuna.
[windows]
[positional-arguments]
test *args:
    $ErrorActionPreference = 'Stop'; $forward = @($args | Select-Object -Skip 1); dart tool/dev.dart test @forward; exit $LASTEXITCODE

# Run the fixed language gates (no arguments). Run through Tuna.
[unix]
check:
    dart tool/dev.dart gates

# Run the fixed language gates (no arguments). Run through Tuna.
[windows]
check:
    $ErrorActionPreference = 'Stop'; dart tool/dev.dart gates; exit $LASTEXITCODE

# Report Go behavior coverage for tuna against the floor. Run through Tuna.
[unix]
coverage:
    dart tool/dev.dart coverage tuna

# Report Go behavior coverage for tuna against the floor. Run through Tuna.
[windows]
coverage:
    $ErrorActionPreference = 'Stop'; dart tool/dev.dart coverage tuna; exit $LASTEXITCODE

# Format sources, with handwritten Swift on macOS [--dry-run], or only named Swift files [--swift <file...>].
[unix]
[positional-arguments]
fmt *args:
    dart tool/dev.dart fmt "$@"

# Format sources, with handwritten Swift on macOS [--dry-run], or only named Swift files [--swift <file...>].
[windows]
[positional-arguments]
fmt *args:
    $ErrorActionPreference = 'Stop'; $forward = @($args | Select-Object -Skip 1); dart tool/dev.dart fmt @forward; exit $LASTEXITCODE

# Build, test and exercise applications <app|all>. Run through Tuna.
[unix]
[positional-arguments]
verify *args:
    dart tool/dev.dart check "$@"

# Build, test and exercise applications <app|all>. Run through Tuna.
[windows]
[positional-arguments]
verify *args:
    $ErrorActionPreference = 'Stop'; $forward = @($args | Select-Object -Skip 1); dart tool/dev.dart check @forward; exit $LASTEXITCODE

# Regenerate contract bindings [--check] on macOS or Windows. Run through Tuna.
[macos]
[positional-arguments]
generate *args:
    bash tool/generate.sh "$@"

# Regenerate contract bindings [--check] on macOS or Windows. Run through Tuna.
[windows]
[positional-arguments]
generate *args:
    $ErrorActionPreference = 'Stop'; $forward = @($args | Select-Object -Skip 1); powershell.exe -NoProfile -File ./tool/generate.ps1 @forward; exit $LASTEXITCODE
