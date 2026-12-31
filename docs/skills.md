# Skills for AI coding assistants

Tuna can be used without AI. These instructions are for people who want an
assistant to route heavy commands through Tuna.

## Tuna skill

The portable consumer skill is [skills/tuna/SKILL.md](../skills/tuna/SKILL.md).
It uses the installed runner by absolute path: `~/.local/bin/tuna` on macOS
and Linux or `%LOCALAPPDATA%\Tuna\bin\tuna.exe` on Windows. Install a compatible broker
and runner first ([supervision](supervision.md#install)).
Then, on macOS or Linux, choose **one** of:

```bash
# Copy (repeat after upgrades):
mkdir -p "$HOME/.copilot/skills/tuna"
cp skills/tuna/SKILL.md "$HOME/.copilot/skills/tuna/SKILL.md"

# Or symlink (only if the destination does not already exist):
mkdir -p "$HOME/.copilot/skills"
ln -s "$PWD/skills/tuna" "$HOME/.copilot/skills/tuna"
```

On Windows, from this checkout, a first-time copy can be made with:

```powershell
$Skill = Join-Path $env:USERPROFILE '.copilot\skills\tuna'
if (Test-Path -LiteralPath $Skill) {
  throw "Skill destination already exists: $Skill"
}
New-Item -ItemType Directory -Path $Skill | Out-Null
Copy-Item -LiteralPath .\skills\tuna\SKILL.md -Destination $Skill
```

Back up an existing personal skill before replacing it. If you previously
installed `heavy-work`, remove or disable that old skill after installing
`tuna` so both are not loaded. Do not use `ln -sf` over an existing directory.
A symlink needs this checkout to remain at a stable absolute path.
Restart/reload Copilot and invoke `/tuna` to confirm discovery. Other agent
products have different skill directories.

### Skill release asset

`dart tool/dev.dart package skill` writes `build/release/tuna-skill.tar`
from `skills/tuna/SKILL.md`, the maintained source. The uncompressed POSIX
tar holds only `tuna/` and `tuna/SKILL.md` with fixed modes, root ownership
and a zero timestamp, so the same skill always yields identical bytes.
`package release` writes the same bytes as `tuna-skill-<version>.tar`, the
versioned [release](releases.md) asset. Repository `.github/skills/` and other
skills are not included.

Download and [verify](releases.md) the release first. Replace `<V>` below
with its version. Back up or move any existing personal `tuna` skill before
installing; the commands refuse an existing destination instead of
overwriting it. On macOS or Linux:

```bash
mkdir -p "$HOME/.copilot/skills"
mkdir "$HOME/.copilot/skills/tuna" || {
  echo 'Skill destination already exists or could not be created' >&2
  exit 1
}
tar -xf "tuna-skill-<V>.tar" -C "$HOME/.copilot/skills"
```

On Windows PowerShell, use the built-in `tar.exe`:

```powershell
$Skills = Join-Path $env:USERPROFILE '.copilot\skills'
$Target = Join-Path $Skills 'tuna'
$Archive = Join-Path (Get-Location) 'tuna-skill-<V>.tar'
New-Item -ItemType Directory -Path $Skills -Force | Out-Null
New-Item -ItemType Directory -Path $Target -ErrorAction Stop | Out-Null
& tar.exe -xf $Archive -C $Skills
if ($LASTEXITCODE -ne 0) { throw "Skill extraction failed: $Archive" }
```

If extraction fails, inspect the partially created destination before
retrying. The skill runs `$HOME/.local/bin/tuna` on macOS and
Linux and `%LOCALAPPDATA%\Tuna\bin\tuna.exe` on Windows, where the release installer
puts the runner. Reload Copilot and invoke `/tuna` to confirm discovery.

[skills/list-worklogs](../skills/list-worklogs/) is an optional portable
read-only queue skill; install it the same way into
`~/.copilot/skills/list-worklogs`. It needs `gh` and `jq`.

Tuna's only repository-local skill is
[`tuna-modeling`](../.github/skills/tuna-modeling/SKILL.md).
Worklog, shipping and review, verification, test-driven development, and
debugging procedures use
[Echobase's shared user-level skills](https://github.com/boumenot/echobase/blob/master/skills/README.md).
That link requires access to Echobase.
Tuna's [repository facts](../AGENTS.md#repository-facts) describe the checks,
constraints and risks those skills use here.
