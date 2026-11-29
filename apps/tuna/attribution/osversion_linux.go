package attribution

import "os"

// OSVersion is the distribution's os-release VERSION_ID, e.g. "26.04", or ""
// when unavailable.
func OSVersion() string {
	for _, path := range []string{"/etc/os-release", "/usr/lib/os-release"} {
		content, err := os.ReadFile(path)
		if err == nil {
			return ParseOSReleaseVersion(string(content))
		}
	}
	return ""
}
