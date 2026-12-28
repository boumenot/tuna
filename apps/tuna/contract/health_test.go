package contract

import (
	"errors"
	"testing"

	tunapb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

func TestCheckServiceIdentityAndProtocol(t *testing.T) {
	tests := []struct {
		name         string
		client       uint32
		low, high    uint32
		identity     string
		live, want   bool
		incompatible bool
	}{
		{"current", 1, 1, 1, ServiceIdentity, true, true, false},
		{"previous protocol kept", 1, 1, 2, ServiceIdentity, true, true, false},
		{"current client rejects release candidate broker", ProtocolVersion, 2, 2, ServiceIdentity, true, false, true},
		{"release candidate client rejects current broker", 2, MinProtocolVersion, ProtocolVersion, ServiceIdentity, true, false, true},
		{"previous protocol dropped", 1, 2, 2, ServiceIdentity, true, false, true},
		{"newer client", 3, 1, 2, ServiceIdentity, true, false, true},
		{"missing range", 1, 0, 0, ServiceIdentity, true, false, true},
		{"missing minimum", 1, 0, 1, ServiceIdentity, true, false, true},
		{"inverted range", 1, 2, 1, ServiceIdentity, true, false, true},
		{"wrong identity", 1, 1, 1, "other", true, false, true},
		{"not live", 1, 1, 1, ServiceIdentity, false, false, false},
	}
	if err := CheckService(nil, ProtocolVersion); err == nil {
		t.Fatal("missing health was accepted")
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			health := &tunapb.Health{Live: tt.live, ServiceIdentity: tt.identity, ServiceVersion: "4.0.0-rc.1+0123456789ab.dirty",
				MinProtocolVersion: tt.low, ProtocolVersion: tt.high}
			err := CheckService(health, tt.client)
			if (err == nil) != tt.want || errors.Is(err, ErrIncompatible) != tt.incompatible {
				t.Fatalf("compatibility = %v, want %t (incompatible %t)", err, tt.want, tt.incompatible)
			}
		})
	}
}
