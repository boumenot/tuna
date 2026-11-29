//go:build linux

package service

import "github.com/boumenot/tuna/apps/tuna/runner"

func init() { runner.DisableContainmentForTesting() }
