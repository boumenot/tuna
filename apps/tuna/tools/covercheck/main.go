package main

import (
	"bufio"
	"flag"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"math"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

func main() {
	profile := flag.String("profile", "", "coverage profile from go test -coverprofile")
	floor := flag.Float64("min", 90, "minimum behavior coverage percentage")
	dir := flag.String("module", ".", "directory containing the module's go.mod")
	reportOnly := flag.Bool("report", false, "report coverage below the floor without failing")
	flag.Parse()
	if *profile == "" || flag.NArg() != 0 {
		fmt.Fprintln(os.Stderr, "usage: covercheck -profile FILE [-min PERCENT] [-module DIR] [-report]")
		os.Exit(2)
	}
	code, err := run(*profile, *dir, *floor, !*reportOnly, os.Stdout)
	if err != nil {
		fmt.Fprintln(os.Stderr, "covercheck:", err)
		os.Exit(2)
	}
	os.Exit(code)
}

func run(profile, moduleDir string, floor float64, enforce bool, out io.Writer) (int, error) {
	module, err := modulePath(filepath.Join(moduleDir, "go.mod"))
	if err != nil {
		return 0, err
	}
	blocks, err := readProfile(profile)
	if err != nil {
		return 0, err
	}
	report, err := measure(blocks, module, moduleDir)
	if err != nil {
		return 0, err
	}
	if report.total.total == 0 {
		return 0, fmt.Errorf("%s: no behavior statements measured", profile)
	}
	report.write(out, floor, enforce)
	if enforce && report.total.percent() < floor {
		return 1, nil
	}
	return 0, nil
}

type position struct{ line, col int }

func (p position) before(q position) bool {
	return p.line < q.line || p.line == q.line && p.col < q.col
}

type block struct {
	file       string
	start, end position
	statements int
	covered    bool
}

type blockKey struct {
	file       string
	start, end position
}

var profileLine = regexp.MustCompile(`^(.+):(\d+)\.(\d+),(\d+)\.(\d+) (\d+) (\d+)$`)

// readProfile merges duplicate blocks, which -coverpkg writes once per test
// binary; a block is covered if any binary ran it.
func readProfile(name string) ([]block, error) {
	file, err := os.Open(name)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	merged := map[blockKey]*block{}
	var order []blockKey
	scanner := bufio.NewScanner(file)
	sawMode := false
	for number := 1; scanner.Scan(); number++ {
		text := scanner.Text()
		if !sawMode {
			if !strings.HasPrefix(text, "mode: ") {
				return nil, fmt.Errorf("%s: missing mode line", name)
			}
			sawMode = true
			continue
		}
		if text == "" {
			continue
		}
		m := profileLine.FindStringSubmatch(text)
		if m == nil {
			return nil, fmt.Errorf("%s:%d: malformed line %q", name, number, text)
		}
		n := make([]int, 6)
		for i := range n {
			n[i], _ = strconv.Atoi(m[i+2])
		}
		key := blockKey{m[1], position{n[0], n[1]}, position{n[2], n[3]}}
		if existing, ok := merged[key]; ok {
			if existing.statements != n[4] {
				return nil, fmt.Errorf("%s:%d: block %s has %d statements, earlier %d", name, number, m[1], n[4], existing.statements)
			}
			existing.covered = existing.covered || n[5] > 0
			continue
		}
		merged[key] = &block{key.file, key.start, key.end, n[4], n[5] > 0}
		order = append(order, key)
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	if !sawMode {
		return nil, fmt.Errorf("%s: empty profile", name)
	}
	blocks := make([]block, len(order))
	for i, key := range order {
		blocks[i] = *merged[key]
	}
	return blocks, nil
}

func modulePath(goMod string) (string, error) {
	data, err := os.ReadFile(goMod)
	if err != nil {
		return "", err
	}
	for _, line := range strings.Split(string(data), "\n") {
		if rest, ok := strings.CutPrefix(strings.TrimSpace(line), "module "); ok {
			return strings.Trim(strings.TrimSpace(rest), `"`), nil
		}
	}
	return "", fmt.Errorf("%s: no module line", goMod)
}

type tally struct{ covered, total int }

func (t *tally) add(b block) {
	t.total += b.statements
	if b.covered {
		t.covered += b.statements
	}
}

func (t tally) percent() float64 {
	if t.total == 0 {
		return 100
	}
	return 100 * float64(t.covered) / float64(t.total)
}

type report struct {
	packages   map[string]*tally
	total      tally
	generated  tally
	forwarding tally
}

func measure(blocks []block, module, moduleDir string) (*report, error) {
	r := &report{packages: map[string]*tally{}}
	files := map[string]*sourceFile{}
	for _, b := range blocks {
		relative, ok := strings.CutPrefix(b.file, module+"/")
		if !ok {
			return nil, fmt.Errorf("profile file %s is outside module %s", b.file, module)
		}
		source, ok := files[b.file]
		if !ok {
			var err error
			source, err = parseSource(filepath.Join(moduleDir, filepath.FromSlash(relative)))
			if err != nil {
				return nil, err
			}
			files[b.file] = source
		}
		switch {
		case source.generated:
			r.generated.add(b)
		case source.forwards(b):
			r.forwarding.add(b)
		default:
			pkg := path.Dir(relative)
			if r.packages[pkg] == nil {
				r.packages[pkg] = &tally{}
			}
			r.packages[pkg].add(b)
			r.total.add(b)
		}
	}
	return r, nil
}

func (r *report) write(out io.Writer, floor float64, enforce bool) {
	names := make([]string, 0, len(r.packages))
	for name := range r.packages {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		t := r.packages[name]
		fmt.Fprintf(out, "%-24s %6.1f%%  %5d/%d\n", name, t.percent(), t.covered, t.total)
	}
	fmt.Fprintf(out, "excluded: generated %d statements, error forwarding %d statements (%d covered)\n",
		r.generated.total, r.forwarding.total, r.forwarding.covered)
	verdict := "ok"
	if r.total.percent() < floor {
		verdict = "below floor, not enforced"
		if enforce {
			verdict = "FAIL"
		}
	}
	fmt.Fprintf(out, "behavior coverage %.2f%% (%d/%d statements), floor %.1f%%: %s\n",
		math.Floor(r.total.percent()*100)/100, r.total.covered, r.total.total, floor, verdict)
}

type span struct{ start, end position }

type sourceFile struct {
	generated  bool
	forwarding []span
}

// Go's convention for generated files: https://go.dev/s/generatedcode.
var generatedComment = regexp.MustCompile(`^// Code generated .* DO NOT EDIT\.$`)

func parseSource(name string) (*sourceFile, error) {
	fset := token.NewFileSet()
	file, err := parser.ParseFile(fset, name, nil, parser.ParseComments)
	if err != nil {
		return nil, err
	}
	source := &sourceFile{}
	for _, group := range file.Comments {
		if group.Pos() > file.Package {
			break
		}
		for _, comment := range group.List {
			if generatedComment.MatchString(comment.Text) {
				source.generated = true
				return source, nil
			}
		}
	}
	at := func(pos token.Pos) position {
		p := fset.Position(pos)
		return position{p.Line, p.Column}
	}
	ast.Inspect(file, func(node ast.Node) bool {
		if stmt, ok := node.(*ast.IfStmt); ok && isForwarding(stmt) {
			source.forwarding = append(source.forwarding, span{at(stmt.Body.Lbrace), at(stmt.Body.End())})
		}
		return true
	})
	return source, nil
}

func (s *sourceFile) forwards(b block) bool {
	for _, body := range s.forwarding {
		if !b.start.before(body.start) && !body.end.before(b.end) {
			return true
		}
	}
	return false
}

func isForwarding(stmt *ast.IfStmt) bool {
	if stmt.Else != nil || len(stmt.Body.List) != 1 {
		return false
	}
	cond, ok := stmt.Cond.(*ast.BinaryExpr)
	if !ok || cond.Op != token.NEQ || !isNil(cond.Y) {
		return false
	}
	ret, ok := stmt.Body.List[0].(*ast.ReturnStmt)
	if !ok {
		return false
	}
	for _, result := range ret.Results {
		if passes(result, cond.X) {
			return true
		}
	}
	return false
}

func isNil(expr ast.Expr) bool {
	ident, ok := expr.(*ast.Ident)
	return ok && ident.Name == "nil"
}

func passes(expr, value ast.Expr) bool {
	expr = ast.Unparen(expr)
	if same(expr, value) {
		return true
	}
	if concat, ok := expr.(*ast.BinaryExpr); ok && concat.Op == token.ADD {
		return passes(concat.X, value) || passes(concat.Y, value)
	}
	call, ok := expr.(*ast.CallExpr)
	if !ok {
		return false
	}
	if sel, ok := call.Fun.(*ast.SelectorExpr); ok && sel.Sel.Name == "Error" && len(call.Args) == 0 && same(sel.X, value) {
		return true
	}
	for _, arg := range call.Args {
		if passes(arg, value) {
			return true
		}
	}
	return false
}

func same(a, b ast.Expr) bool {
	a, b = ast.Unparen(a), ast.Unparen(b)
	switch x := a.(type) {
	case *ast.Ident:
		y, ok := b.(*ast.Ident)
		return ok && x.Name == y.Name
	case *ast.SelectorExpr:
		y, ok := b.(*ast.SelectorExpr)
		return ok && x.Sel.Name == y.Sel.Name && same(x.X, y.X)
	}
	return false
}
