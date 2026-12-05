package contract

import (
	"errors"
	"fmt"

	tunapb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

const (
	ServiceIdentity = "tuna"
	// ServiceVersion is informational; compatibility uses the protocol range.
	ServiceVersion = "3.0.0-dev.4"
	// ProtocolVersion is the wire protocol this build speaks.
	ProtocolVersion uint32 = 2
	// MinProtocolVersion is the oldest client protocol this broker serves.
	// Protocol 1 runners do not carry boot identity, so this incompatible
	// upgrade requires a full drain rather than accepting them as compatible.
	MinProtocolVersion uint32 = 2
)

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
