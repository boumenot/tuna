package contract

import (
	"fmt"
	"strings"

	tunapb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

// Outcome is a finished job's broad result, as the monitors' outcome tabs
// show it.
type Outcome string

const (
	OutcomeSuccess   Outcome = "success"
	OutcomeFailed    Outcome = "failed"
	OutcomeCancelled Outcome = "cancelled"
	OutcomeUnknown   Outcome = "unknown"
)

// ClassifyOutcome returns a finished job's broad result.
func ClassifyOutcome(job *tunapb.Job) Outcome {
	outcome := job.GetOutcome()
	if outcome == nil {
		return OutcomeUnknown
	}
	switch outcome.GetKind() {
	case tunapb.OutcomeKind_OUTCOME_KIND_EXITED:
		if outcome.ExitCode == nil {
			return OutcomeUnknown
		}
		if outcome.GetExitCode() == 0 {
			return OutcomeSuccess
		}
		return OutcomeFailed
	case tunapb.OutcomeKind_OUTCOME_KIND_SIGNALED:
		if job.GetCancelRequestedAt() != nil {
			return OutcomeCancelled
		}
		return OutcomeFailed
	case tunapb.OutcomeKind_OUTCOME_KIND_CANCELLED_BEFORE_START:
		return OutcomeCancelled
	case tunapb.OutcomeKind_OUTCOME_KIND_REMOVED_DISCONNECTED, tunapb.OutcomeKind_OUTCOME_KIND_LAUNCH_FAILED:
		return OutcomeFailed
	default:
		return OutcomeUnknown
	}
}

// FailureReason is the plain-language reason a finished job did not
// succeed: a short Reason and an optional Detail. The rules are the monitor
// UI contract's choice C19 (docs/design/monitor/README.md), and
// docs/design/monitor/failure-reasons.json holds the cases every
// implementation must reproduce.
type FailureReason struct {
	Reason string
	Detail string
}

// Text joins the reason and its detail for one-line output.
func (r FailureReason) Text() string {
	if r.Detail == "" {
		return r.Reason
	}
	return r.Reason + " · " + r.Detail
}

const (
	reasonTerminated  = "Terminated"
	reasonInterrupted = "Interrupted"
)

// ntStatusReasons are Windows NTSTATUS exit codes with a meaning that does
// not depend on the tool. They cannot collide with POSIX exit codes (0-255).
var ntStatusReasons = map[int64]string{
	0xC0000005: "Access violation",
	0xC0000017: "Out of memory",
	0xC000001D: "Illegal instruction",
	0xC0000094: "Integer divide by zero",
	0xC00000FD: "Stack overflow",
	0xC000013A: reasonInterrupted,
	0xC0000135: "Missing DLL",
	0xC0000142: "DLL initialization failed",
	0xC0000409: "Stack buffer overrun",
}

var signalReasons = map[string]string{
	"SIGHUP":  "Hung up (terminal closed)",
	"SIGINT":  reasonInterrupted,
	"SIGABRT": "Aborted",
	"SIGKILL": reasonTerminated,
	"SIGBUS":  "Bus error",
	"SIGSEGV": "Segmentation fault",
	"SIGTERM": reasonTerminated,
}

// signalNames are the signal numbers that are the same on macOS and Linux.
var signalNames = map[int32]string{1: "SIGHUP", 2: "SIGINT", 6: "SIGABRT", 9: "SIGKILL", 11: "SIGSEGV", 15: "SIGTERM"}

// ReasonForFailure returns the reason a finished job did not succeed, and
// false for a successful job.
func ReasonForFailure(job *tunapb.Job) (FailureReason, bool) {
	outcome := job.GetOutcome()
	var parts []string
	add := func(part string) {
		if part == "" {
			return
		}
		for _, existing := range parts {
			if existing == part {
				return
			}
		}
		parts = append(parts, part)
	}
	result := func(reason string) (FailureReason, bool) {
		add(outcome.GetDetail())
		return FailureReason{Reason: reason, Detail: strings.Join(parts, " · ")}, true
	}
	switch outcome.GetKind() {
	case tunapb.OutcomeKind_OUTCOME_KIND_CANCELLED_BEFORE_START:
		add(job.GetCancelReason())
		return result("Cancelled before start")
	case tunapb.OutcomeKind_OUTCOME_KIND_REMOVED_DISCONNECTED:
		return result("Runner disconnected (session or terminal closed)")
	case tunapb.OutcomeKind_OUTCOME_KIND_LAUNCH_FAILED:
		return result("Couldn't start")
	case tunapb.OutcomeKind_OUTCOME_KIND_EXITED, tunapb.OutcomeKind_OUTCOME_KIND_SIGNALED:
	default:
		return result("Outcome unknown")
	}

	var reason, code string
	if outcome.GetKind() == tunapb.OutcomeKind_OUTCOME_KIND_EXITED {
		if outcome.ExitCode == nil {
			add("exit code not recorded")
			return result("Outcome unknown")
		}
		exit := outcome.GetExitCode()
		if exit == 0 {
			return FailureReason{}, false
		}
		formatted := formatExitCode(exit)
		code = "exit code " + formatted
		posix := job.GetClient().GetOs() != tunapb.ClientOS_CLIENT_OS_WINDOWS
		switch {
		case ntStatusReasons[exit] != "":
			reason = ntStatusReasons[exit]
		case exit == 137:
			// SIGKILL through a shell on POSIX; Tuna's own termination code on Windows.
			reason = reasonTerminated
		case posix && exit == 126:
			reason = "Command not executable"
		case posix && exit == 127:
			reason = "Command not found"
		case posix && exit == 130:
			reason = reasonInterrupted
		case posix && exit == 143:
			reason = reasonTerminated
		default:
			reason, code = "Exited with code "+formatted, ""
		}
	} else {
		name := outcome.GetSignalName()
		if name == "" && outcome.SignalNumber != nil {
			name = signalNames[outcome.GetSignalNumber()]
		}
		switch {
		case signalReasons[name] != "":
			reason = signalReasons[name]
			code = outcome.GetSignalName()
			if code == "" {
				code = fmt.Sprintf("signal %d", outcome.GetSignalNumber())
			}
		case name != "":
			reason = "Killed by signal " + name
		case outcome.SignalNumber != nil:
			reason = fmt.Sprintf("Killed by signal %d", outcome.GetSignalNumber())
		default:
			reason = "Killed by a signal"
		}
	}
	add(code)

	cancelled := job.GetCancelRequestedAt() != nil
	termination := job.GetBrokerTermination()
	terminationText := TerminationReasonText(termination.GetReason())
	switch {
	case reason == reasonTerminated && cancelled:
		reason += " (cancelled)"
		add(job.GetCancelReason())
	case cancelled && job.GetCancelReason() != "":
		add("cancellation requested: " + job.GetCancelReason())
	case cancelled:
		add("cancellation requested")
	}
	switch {
	case termination == nil:
	case reason == reasonTerminated:
		reason += " by broker"
		add(terminationText)
	case terminationText != "":
		add("broker terminated: " + terminationText)
	default:
		add("broker terminated")
	}
	return result(reason)
}

// TerminationReasonText says why the broker took over termination, or ""
// when the reason was not recorded.
func TerminationReasonText(reason tunapb.BrokerTermination_Reason) string {
	switch reason {
	case tunapb.BrokerTermination_REASON_RUNNER_DEAD:
		return "runner died"
	case tunapb.BrokerTermination_REASON_CANCEL_ACK_DEADLINE:
		return "cancellation not acknowledged in time"
	case tunapb.BrokerTermination_REASON_CANCEL_COMPLETION_DEADLINE:
		return "cancellation did not complete in time"
	case tunapb.BrokerTermination_REASON_CANCEL_RUNNER_FAILED:
		return "runner failed to cancel"
	default:
		return ""
	}
}

// formatExitCode writes Windows error-severity codes in hexadecimal, as
// Windows documents them, and other codes in decimal.
func formatExitCode(code int64) string {
	if code >= 0x80000000 && code <= 0xFFFFFFFF {
		return fmt.Sprintf("0x%08X", code)
	}
	return fmt.Sprintf("%d", code)
}
