package attribution

import "strings"

// ParseOSReleaseVersion returns VERSION_ID from os-release(5) content, e.g.
// "26.04", or "" when it is absent or not a short single token.
func ParseOSReleaseVersion(content string) string {
	for _, line := range strings.Split(content, "\n") {
		value, ok := strings.CutPrefix(strings.TrimSpace(line), "VERSION_ID=")
		if !ok {
			continue
		}
		if len(value) >= 2 && (value[0] == '"' || value[0] == '\'') && value[len(value)-1] == value[0] {
			value = value[1 : len(value)-1]
		}
		if value == "" || len(value) > 64 || strings.ContainsAny(value, " \t\r\"'\\$`") {
			return ""
		}
		return value
	}
	return ""
}
