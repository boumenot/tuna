package attribution

import (
	"fmt"

	"golang.org/x/sys/windows"
)

// RtlGetVersion is not affected by application compatibility manifests.
func OSVersion() string {
	version := windows.RtlGetVersion()
	return fmt.Sprintf("%d.%d.%d", version.MajorVersion, version.MinorVersion, version.BuildNumber)
}
