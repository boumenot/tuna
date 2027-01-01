package weights

import (
	"strings"
	"testing"
	"unicode/utf8"
)

func TestCommandKeyRemovesWrappersPathsAndIDs(t *testing.T) {
	for _, tc := range []struct{ command, want string }{
		{"cargo test --release --workspace --locked -- --ignored", "cargo test --release --workspace --locked -- --ignored"},
		{"bash -c 'cargo test -q -p grobid-layout --features hayro --lib 2>&1 | tail -15'", "cargo test -q -p grobid-layout --features hayro --lib"},
		{"nix develop -c bash -c 'cargo fmt --all --check && cargo clippy'", "cargo fmt --all --check; cargo clippy"},
		{"nix develop --command python3 tools/compare/compare.py --reference /Users/me/dev/grobid", "python3 compare.py --reference"},
		{"nix develop '.#ci' -c swift test --package-path apps/tuna-monitor-macos", "swift test --package-path"},
		{"nix shell --inputs-from . 'nixpkgs#tlaplus18' -c tlc -workers 2 Model.tla", "tlc -workers 2 Model.tla"},
		{"/usr/bin/env 'PATH=/run/current-system/sw/bin:/usr/bin' bash -c 'cd /tmp/x && cargo test --release -p hayro-interpret 2>&1 | tail -15'", "cargo test --release -p hayro-interpret"},
		{"env NETPROBE_HOST_SCRIPT=probe.sh bash /Users/me/.copilot/session-state/b5dddd7d-66cb-448c-ad7a-0123456789ab/files/run.sh", "bash run.sh"},
		{"/nix/store/igbn577l0ylqad4ks9asxlprkjavfvg0-python3-3.13.16/bin/python3 -m unittest discover -s infra/azure-runner", "python3 -m unittest discover -s"},
		{"python3 /Users/me/.copilot/session-state/b5dddd7d-66cb-448c-ad7a-0123456789ab/files/analyze.py 2f1c9e3a7b", "python3 analyze.py"},
		{"/usr/bin/caffeinate -s nix develop -c python3 docs/model/benchmark.py --workers 6 --out /private/tmp/out", "python3 benchmark.py --workers 6 --out"},
		{"direnv exec . bash -c 'INSTA_UPDATE=new cargo test -q --release'", "cargo test -q --release"},
		{"time nice -n 5 timeout 30m cargo build --release", "cargo build --release"},
		{"sh -c 'set -e; export X=1; just test'", "just test"},
		{"python3 tool/run.py --job 6f1c2a9e-3b7d-4c8e-9a41-2d5f0b7e8c13 --port 49783 --out=/tmp/x", "python3 run.py --job --port --out="},
		{"python3 -", "python3 -"},
		{"bash -c 'true'", "true"},
		{`'C:\wt-A\venv\Scripts\python.exe' 'C:\wt-A\tools\build.py' --out 'D:\tmp\x'`, "python build.py --out"},
		{`'C:\Program Files\Go\bin\go.EXE' test ./...`, "go test"},
	} {
		if got := CommandKey(tc.command); got != tc.want {
			t.Errorf("CommandKey(%q) = %q, want %q", tc.command, got, tc.want)
		}
	}
}

func TestCommandKeyToleratesUnbalancedQuotes(t *testing.T) {
	if got := CommandKey("bash -c 'cargo build"); got != "cargo build" {
		t.Fatalf("got %q", got)
	}
}

func TestMatchKeyCombinesRepositoryWorklogAndCommand(t *testing.T) {
	repo, worklog := "boumenot/grobid-rs", "boumenot/grobid-rs#24"
	other := "boumenot/other#3"
	short := "#7"
	for _, tc := range []struct {
		repository, worklog *string
		want                string
	}{
		{&repo, nil, "boumenot/grobid-rs: cargo test"},
		{&repo, &worklog, "boumenot/grobid-rs#24: cargo test"},
		{&repo, &other, "boumenot/grobid-rs boumenot/other#3: cargo test"},
		{&repo, &short, "boumenot/grobid-rs #7: cargo test"},
		{nil, &short, "#7: cargo test"},
		{nil, nil, "(no repository): cargo test"},
	} {
		if got := MatchKey(tc.repository, tc.worklog, "cargo test"); got != tc.want {
			t.Errorf("MatchKey = %q, want %q", got, tc.want)
		}
	}
}

func TestCommandKeyTruncatesAtRuneBoundary(t *testing.T) {
	ascii := "cargo " + strings.Repeat("a", 300)
	if got := CommandKey(ascii); got != ascii[:maxCommandKey] {
		t.Fatalf("ASCII key = %q, want the first %d bytes", got, maxCommandKey)
	}
	prefix := "cargo " + strings.Repeat("a", maxCommandKey-7)
	got := CommandKey(prefix + "é" + strings.Repeat("b", 50))
	if got != prefix || !utf8.ValidString(got) {
		t.Fatalf("multi-byte key = %q (%d bytes), want %d bytes ending before é", got, len(got), len(prefix))
	}
}
