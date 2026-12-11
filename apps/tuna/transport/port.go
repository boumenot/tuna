package transport

import (
	"fmt"
	"os"
	"strconv"
)

// PortEnv names the environment variable a client reads for the broker
// port when no --port is given. The broker itself never reads it.
const PortEnv = "TUNA_PORT"

// EnvPort reads PortEnv. An unset or empty variable reports set=false; a
// value outside 1-65535 is an error.
func EnvPort() (port int, set bool, err error) {
	value := os.Getenv(PortEnv)
	if value == "" {
		return 0, false, nil
	}
	port, err = strconv.Atoi(value)
	if err != nil || port < 1 || port > 65535 {
		return 0, true, fmt.Errorf("%s must be between 1 and 65535", PortEnv)
	}
	return port, true, nil
}
