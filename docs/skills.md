# Skills for AI coding assistants

Tuna can be used without AI. These instructions are for people who want an
assistant to route heavy commands through Tuna.

## Tuna skill

The portable consumer skill is [skills/tuna/SKILL.md](../skills/tuna/SKILL.md).
It uses the installed runner by absolute path: `~/.local/bin/tuna` on macOS
or `%LOCALAPPDATA%\Tuna\bin\tuna.exe` on Windows. Install a compatible broker
and runner first ([supervision](supervision.md#install)).
Then, on macOS, choose **one** of:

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

To install a released asset, back up any existing `~/.copilot/skills/tuna`,
then extract it into your skills directory:

```bash
mkdir -p "$HOME/.copilot/skills"
tar -xf tuna-skill-<version>.tar -C "$HOME/.copilot/skills"
```

On Windows, extract it into `%USERPROFILE%\.copilot\skills` with the built-in
`tar.exe`. This creates `~/.copilot/skills/tuna/SKILL.md`. The skill runs
`$HOME/.local/bin/tuna` on macOS and `%LOCALAPPDATA%\Tuna\bin\tuna.exe` on
Windows, where the release installer puts the runner. Then reload Copilot and invoke `/tuna`.

[skills/list-worklogs](../skills/list-worklogs/) is an optional portable
read-only queue skill; install it the same way into
`~/.copilot/skills/list-worklogs`. It needs `gh` and `jq`.
The repository's `.github/skills/` contains adapted worklog, implementation,
verification, TDD and debugging guidance; repository skills load only here.
