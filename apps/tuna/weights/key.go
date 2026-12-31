package weights

import (
	"regexp"
	"strings"
	"unicode/utf8"
)

// maxCommandKey bounds the command part of a stored key, in bytes.
const maxCommandKey = 200

type token struct {
	text string
	// op is an unquoted shell control operator such as ; && || | &.
	op bool
}

// split tokenizes POSIX shell words. Unbalanced quotes end at the input's
// end rather than failing, so every command has a key.
func split(s string) []token {
	var tokens []token
	var b strings.Builder
	inWord := false
	flush := func() {
		if inWord {
			tokens = append(tokens, token{text: b.String()})
			b.Reset()
			inWord = false
		}
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c == '\'':
			inWord = true
			end := strings.IndexByte(s[i+1:], '\'')
			if end < 0 {
				b.WriteString(s[i+1:])
				i = len(s)
			} else {
				b.WriteString(s[i+1 : i+1+end])
				i += end + 1
			}
		case c == '"':
			inWord = true
			for i++; i < len(s) && s[i] != '"'; i++ {
				if s[i] == '\\' && i+1 < len(s) && strings.IndexByte("\"\\$`", s[i+1]) >= 0 {
					i++
				}
				b.WriteByte(s[i])
			}
		case c == '\\' && i+1 < len(s):
			inWord = true
			i++
			b.WriteByte(s[i])
		case c == ' ' || c == '\t':
			flush()
		case c == '\n' || c == ';' || c == '|' || c == '&' && !strings.HasSuffix(b.String(), ">"):
			if c == '&' && i+1 < len(s) && s[i+1] == '>' {
				inWord = true
				b.WriteByte(c)
				continue
			}
			flush()
			op := string(c)
			if i+1 < len(s) && (c == '|' || c == '&') && s[i+1] == c {
				op += string(c)
				i++
			}
			tokens = append(tokens, token{text: op, op: true})
		default:
			inWord = true
			b.WriteByte(c)
		}
	}
	flush()
	return tokens
}

var (
	assignment  = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*=`)
	uuidPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	hexID       = regexp.MustCompile(`^[0-9a-f]{7,64}$`)
	longNumber  = regexp.MustCompile(`^[0-9]{4,}$`)
	redirect    = regexp.MustCompile(`^[0-9&]*(>>?|<)`)
	drive       = regexp.MustCompile(`^[A-Za-z]:`)
	interpreter = regexp.MustCompile(`^(python[0-9.]*|node|ruby|perl|php|deno|bun|dart|Rscript)$`)
	shells      = map[string]bool{"bash": true, "sh": true, "zsh": true, "dash": true, "ksh": true}
	// Steps of a shell script that set up or filter rather than do the work.
	trivial = map[string]bool{
		"cd": true, "pushd": true, "popd": true, "set": true, "export": true, "unset": true,
		"source": true, ".": true, "echo": true, "printf": true, ":": true, "test": true,
		"[": true, "[[": true, "tail": true, "head": true, "tee": true, "grep": true, "wc": true,
		"sort": true, "cat": true, "sleep": true, "mkdir": true, "rm": true, "local": true,
		"trap": true, "exit": true, "return": true, "wait": true, "shopt": true, "ulimit": true,
		"umask": true, "for": true, "while": true, "until": true, "case": true, "esac": true,
		"fi": true, "done": true, "}": true, ")": true,
	}
	keywords = map[string]bool{"do": true, "then": true, "else": true, "if": true, "elif": true, "!": true, "{": true, "(": true}
)

// stripWrappers removes leading launchers that do not change the work.
func stripWrappers(words []string) []string {
	for len(words) > 0 {
		first := programName(words[0])
		switch {
		case assignment.MatchString(words[0]):
			words = words[1:]
		case first == "env":
			words = words[1:]
			for len(words) > 0 && (strings.HasPrefix(words[0], "-") || assignment.MatchString(words[0])) {
				if words[0] == "-u" || words[0] == "-C" {
					words = words[1:]
				}
				if len(words) > 0 {
					words = words[1:]
				}
			}
		case first == "time" || first == "nohup" || first == "exec" || first == "command" || first == "builtin":
			words = words[1:]
		case first == "nice" || first == "caffeinate" || first == "timeout" || first == "stdbuf":
			takesValue := map[string]bool{"-n": first == "nice", "-t": first == "caffeinate", "-w": first == "caffeinate",
				"-s": first == "timeout", "-k": first == "timeout"}
			words = words[1:]
			for len(words) > 0 && strings.HasPrefix(words[0], "-") {
				if takesValue[words[0]] && len(words) > 1 {
					words = words[1:]
				}
				words = words[1:]
			}
			if first == "timeout" && len(words) > 0 {
				words = words[1:]
			}
		case first == "nix" && len(words) > 1 && (words[1] == "develop" || words[1] == "shell"):
			rest := -1
			for i := 2; i < len(words); i++ {
				if words[i] == "-c" || words[i] == "--command" {
					rest = i + 1
					break
				}
			}
			if rest < 0 {
				return words
			}
			words = words[rest:]
		case first == "direnv" && len(words) > 2 && words[1] == "exec":
			words = words[3:]
		default:
			return words
		}
	}
	return words
}

func isPath(word string) bool {
	return strings.ContainsAny(word, `/\`) || strings.HasPrefix(word, "~") || drive.MatchString(word)
}

// base is a POSIX or Windows path's last element.
func base(word string) string {
	trimmed := strings.TrimRight(word, `/\`)
	if trimmed == "" {
		return word
	}
	return trimmed[strings.LastIndexAny(trimmed, `/\`)+1:]
}

// programName is the program's base name without a Windows .exe suffix.
func programName(word string) string {
	name := base(word)
	if len(name) > 4 && strings.EqualFold(name[len(name)-4:], ".exe") {
		name = name[:len(name)-4]
	}
	return name
}

func isID(word string) bool {
	return uuidPattern.MatchString(word) || longNumber.MatchString(word) ||
		hexID.MatchString(word) && strings.ContainsAny(word, "0123456789") && strings.ContainsAny(word, "abcdef")
}

// normalize reduces one simple command's words to its key.
func normalize(words []string, depth int) string {
	words = stripWrappers(words)
	if len(words) == 0 {
		return ""
	}
	program := programName(words[0])
	args := words[1:]
	if shells[program] && depth < 4 {
		for i, arg := range args {
			if !strings.HasPrefix(arg, "-") {
				break
			}
			if strings.Contains(arg, "c") && !strings.HasPrefix(arg, "--") && i+1 < len(args) {
				return script(args[i+1], depth+1)
			}
		}
	}
	out := []string{program}
	positional := false
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch {
		case redirect.MatchString(arg):
			if strings.HasSuffix(arg, ">") || strings.HasSuffix(arg, "<") {
				i++
			}
			continue
		case strings.HasPrefix(arg, "-") && strings.Contains(arg, "="):
			name, value, _ := strings.Cut(arg, "=")
			if isPath(value) || isID(value) {
				arg = name + "="
			}
		case isPath(arg):
			if !positional && (interpreter.MatchString(program) || shells[program]) {
				arg = base(arg)
			} else {
				arg = ""
			}
		case isID(arg):
			arg = ""
		}
		if !strings.HasPrefix(arg, "-") {
			positional = true
		}
		if arg != "" {
			out = append(out, arg)
		}
	}
	return strings.Join(out, " ")
}

// script keys a shell script by the steps that do the work, in order.
func script(source string, depth int) string {
	var steps [][]string
	var current []string
	for _, t := range split(source) {
		if t.op {
			steps = append(steps, current)
			current = nil
			continue
		}
		current = append(current, t.text)
	}
	steps = append(steps, current)
	fallback := ""
	var work []string
	for _, step := range steps {
		for len(step) > 0 && keywords[step[0]] {
			step = step[1:]
		}
		step = stripWrappers(step)
		if len(step) == 0 {
			continue
		}
		key := normalize(step, depth)
		if fallback == "" {
			fallback = key
		}
		program := programName(step[0])
		if !trivial[program] && !strings.Contains(step[0], "(") && program != "true" && program != "false" {
			work = append(work, key)
		}
	}
	if len(work) == 0 {
		return fallback
	}
	return strings.Join(work, "; ")
}

// CommandKey is the command part of a match key: wrappers, paths and
// identifiers removed.
func CommandKey(command string) string {
	var words []string
	for _, t := range split(command) {
		words = append(words, t.text)
	}
	key := normalize(words, 0)
	if key == "" {
		key = strings.TrimSpace(command)
	}
	if len(key) > maxCommandKey {
		cut := maxCommandKey
		for cut > 0 && !utf8.RuneStart(key[cut]) {
			cut--
		}
		key = key[:cut]
	}
	return key
}

// MatchKey identifies runs of the same work: repository, the worklog when
// recorded, and the command key.
func MatchKey(repository, worklog *string, command string) string {
	var prefix string
	switch {
	case repository != nil && worklog != nil && strings.HasPrefix(*worklog, *repository+"#"):
		prefix = *worklog
	case repository != nil && worklog != nil:
		prefix = *repository + " " + *worklog
	case repository != nil:
		prefix = *repository
	case worklog != nil:
		prefix = *worklog
	default:
		prefix = "(no repository)"
	}
	return prefix + ": " + CommandKey(command)
}
