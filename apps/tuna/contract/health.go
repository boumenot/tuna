package contract

import (
	"errors"
	"fmt"
	"runtime/debug"
	"strings"

	tunapb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

const (
	ServiceIdentity = "tuna"
	// ProtocolVersion is the wire protocol this build speaks.
	ProtocolVersion uint32 = 1
	// MinProtocolVersion is the oldest client protocol this broker serves.
	MinProtocolVersion uint32 = 1
)

// ServiceVersion is informational; compatibility uses the protocol range.
// Release builds replace the development default at link time.
var ServiceVersion = "0.0.0-dev"

// Nix supplies the revision explicitly because its Go build has no .git.
var buildRevision string

func init() {
	if strings.Contains(ServiceVersion, "+") {
		return
	}
	revision, dirty := buildRevision, false
	if revision == "" {
		if info, ok := debug.ReadBuildInfo(); ok {
			for _, setting := range info.Settings {
				switch setting.Key {
				case "vcs.revision":
					revision = setting.Value
				case "vcs.modified":
					dirty = setting.Value == "true"
				}
			}
		}
	}
	// Nix dirtyRev ends in "-dirty".
	dirty = dirty || strings.HasSuffix(revision, "-dirty")
	if len(revision) >= 12 {
		revision = revision[:12]
	} else {
		revision = "unknown"
	}
	ServiceVersion += "+" + revision
	if dirty {
		ServiceVersion += ".dirty"
	}
}

// ErrIncompatible reports a broker that does not serve this client's
// protocol. Retrying does not help.
var ErrIncompatible = errors.New("incompatible broker")

// CheckService accepts a live Tuna broker whose protocol range includes the
// client's protocol. Service versions are informational.
func CheckService(health *tunapb.Health, clientProtocol uint32) error {
	if health == nil {
		return errors.New("broker returned no health response")
	}
	if health.ServiceIdentity != ServiceIdentity {
		return fmt.Errorf("%w: broker service identity does not match tuna", ErrIncompatible)
	}
	low, high := health.MinProtocolVersion, health.ProtocolVersion
	if low == 0 || high == 0 || low > high || clientProtocol < low || clientProtocol > high {
		return fmt.Errorf("%w: broker %q serves protocols %d-%d, client speaks %d",
			ErrIncompatible, health.ServiceVersion, low, high, clientProtocol)
	}
	if !health.Live {
		return errors.New("broker is not live")
	}
	return nil
}
