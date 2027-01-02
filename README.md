# Tuna

[![CI](https://github.com/boumenot/tuna/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/boumenot/tuna/actions/workflows/ci.yml?query=branch%3Amaster)

Building an app or running a full test suite can use a lot of your computer's
processor and memory. When several of these jobs start together, they compete
for the same resources. That can happen in different terminals, in different
projects, or because AI coding assistants are working side by side. Everything
slows down, tests may time out, and your computer can feel sluggish.

Tuna gives those commands one shared waiting line. Put `tuna` in front of a
command, or let your AI assistant do it for you. Tuna holds the command until
there is room. Then it runs the command in your terminal as usual and returns
its output and exit code. Big jobs take turns instead of piling up, which
reduces slowdowns while the work gets done.

Tuna only manages commands that you run through it. After a command starts,
Tuna does not limit how much processor or memory it uses.

## Try it

With a compatible Tuna broker running, put `tuna` before a command:

```bash
tuna --port 49783 -- npm test
```

Replace `npm test` with your project's test command. To omit `--port`, set
`TUNA_PORT=49783` in your environment; an explicit `--port` still wins. If
the command has to wait, Tuna reports its place in the queue, for example:

```text
tuna: waiting for admission: position 2 of 3
```

## How it works

- **The broker** keeps one shared queue for your operating-system user. It
  decides when submitted work can start.
- **The runner** is the `tuna` command in front of your build or test. It
  waits for the broker's approval, then runs the command and returns its
  output and exit code.
- **The monitor** is an optional app that shows the queue and lets you control it.

The broker uses capacity and resource-sharing checks when deciding whether to
admit work.

## What Tuna does and doesn't do

Tuna coordinates only commands run through the `tuna` runner, for one
operating-system user. It does not limit a command's processor or memory use
after it starts. Its local API is unauthenticated: other local processes can
read job details and control the queue. See the
[security details](docs/usage.md#security-and-local-access).

## Platform availability

- **macOS:** Apple Silicon, macOS 26 or later.
- **Windows:** x64 builds target Windows 10/11, but have not yet been
  validated on real Windows 10 or 11 hardware. See the
  [release notes](docs/releases.md#known-issue-windows) for the default-port
  caveat.
- **Linux:** Ubuntu 26.04 LTS x64, runner and broker only (no monitor),
  from the first release after `v1.0.0-rc.1`. Validation is hosted CI and a
  disposable-account install of the archive; native-hardware gaps are
  tracked in [#114](https://github.com/boumenot/tuna/issues/114).

## Getting started

Prereleases are on
[GitHub Releases](https://github.com/boumenot/tuna/releases); there is no
stable release yet. Normally, install or upgrade Tuna from the archive for
your platform attached to a published GitHub release, not from a draft
release or a CI artifact. Verify a download before installing it, either with
`ghr download boumenot/tuna@v<V>` (it must print `verified sha256`,
`verified sigstore` and `verified github attestation` for Tuna's release
workflow; on Windows add `--skip-authenticode`, as the guide explains) or
with the `gh attestation verify` scripts in the
[verification guide](docs/releases.md). For development, or to deliberately
install `master` locally to test a deployment on your machine, build Tuna from
this checkout: follow the [build guide](docs/development.md#build), then the
[installation and supervision guide](docs/supervision.md#install), which
explains how to start the broker. Tuna does not start it automatically when
you run a command.

## Using Tuna with AI assistants

AI is optional: Tuna works with commands you start yourself, too. If you use
an AI coding assistant, you can install the [Tuna skill](docs/skills.md) so it
knows how to send heavy commands through Tuna.

## Documentation

- [Using Tuna](docs/usage.md) — command options, queue controls, API, events,
  history, security and troubleshooting.
- [Monitor apps](docs/monitors.md) — macOS and Windows monitor details.
- [Supervision and installation](docs/supervision.md) — broker startup,
  upgrades, uninstall and safety.
- [Skills](docs/skills.md) — installing the Tuna skill and other skill assets.
- [Releases](docs/releases.md) — packages, verification and release process.
- [Development](docs/development.md) — repository layout, build and toolchain details.
- [Design](docs/design.md), [scheduler](docs/scheduler.md),
  [storage](docs/storage.md) and
  [technical decisions](docs/technical-decisions.md) — design and
  implementation reference.
- [Windows job resource controls](docs/windows-job-resource-controls.md) —
  research and measurements for possible per-job CPU and memory controls;
  not current behavior.

## Contributing

Run `just` to list the development commands. On macOS or Linux, start in
`nix develop`; on Windows x64, install `just` with
`winget install --id Casey.Just --exact` and prepare the
[native toolchain](docs/development.md#windows-x64-development).

Use `just setup` to check the toolchain and restore Dart packages.
Run `just build <app|all>`, `just test <app|all>`, `just check`,
`just verify <app|all>`, `just coverage` and `just generate [--check]`
through the installed Tuna runner. For example, on macOS or Linux:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- just check
"$HOME/.local/bin/tuna" --port 49783 -- just verify all
```

`just check` runs the language gates. `just verify all` builds and tests the
host's applications through the existing `dart tool/dev.dart check all`.
`just coverage` reports
[Go behavior coverage](docs/development-lifecycle.md#coverage) against its
floor.
Hosted CI remains the merge gate.

See [AGENTS.md](AGENTS.md), the
[development lifecycle](docs/development-lifecycle.md) and
[technical decisions](docs/technical-decisions.md).

## License

[MIT](LICENSE).
