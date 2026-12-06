import Foundation
import TunaContract

/// The plain-language reason a finished job did not succeed: a short
/// `reason` and an optional `detail`. The rules are the monitor UI
/// contract's choice C19 (`docs/design/monitor/README.md`), and
/// `docs/design/monitor/failure-reasons.json` holds the cases this, the
/// Windows monitor and the CLI must all reproduce.
public struct FailureReason: Equatable, Sendable {
    public let reason: String
    public let detail: String?

    public init(reason: String, detail: String? = nil) {
        self.reason = reason
        self.detail = detail
    }

    /// The reason and its detail on one line.
    public var text: String { self.detail.map { "\(self.reason) · \($0)" } ?? self.reason }

    private static let terminated = "Terminated"
    private static let interrupted = "Interrupted"

    /// Windows NTSTATUS exit codes whose meaning does not depend on the
    /// tool. They cannot collide with POSIX exit codes (0-255).
    private static let ntStatus: [Int64: String] = [
        0xC000_0005: "Access violation",
        0xC000_0017: "Out of memory",
        0xC000_001D: "Illegal instruction",
        0xC000_0094: "Integer divide by zero",
        0xC000_00FD: "Stack overflow",
        0xC000_013A: interrupted,
        0xC000_0135: "Missing DLL",
        0xC000_0142: "DLL initialization failed",
        0xC000_0409: "Stack buffer overrun",
    ]

    private static let signals: [String: String] = [
        "SIGHUP": "Hung up (terminal closed)",
        "SIGINT": interrupted,
        "SIGABRT": "Aborted",
        "SIGKILL": terminated,
        "SIGBUS": "Bus error",
        "SIGSEGV": "Segmentation fault",
        "SIGTERM": terminated,
    ]

    /// Signal numbers that are the same on macOS and Linux.
    private static let signalNames: [Int32: String] = [
        1: "SIGHUP", 2: "SIGINT", 6: "SIGABRT", 9: "SIGKILL", 11: "SIGSEGV", 15: "SIGTERM",
    ]

    /// The reason a finished job did not succeed, or nil when it succeeded.
    public static func of(_ job: Tuna_Job) -> FailureReason? {
        let outcome = job.outcome
        var parts: [String] = []
        func add(_ part: String?) {
            guard let part, !part.isEmpty, !parts.contains(part) else { return }
            parts.append(part)
        }
        func result(_ reason: String) -> FailureReason {
            if job.hasOutcome, outcome.hasDetail { add(outcome.detail) }
            return FailureReason(reason: reason, detail: parts.isEmpty ? nil : parts.joined(separator: " · "))
        }
        guard job.hasOutcome else { return result("Outcome unknown") }
        switch outcome.kind {
        case .cancelledBeforeStart:
            if job.hasCancelReason { add(job.cancelReason) }
            return result("Cancelled before start")
        case .removedDisconnected:
            return result("Runner disconnected (session or terminal closed)")
        case .launchFailed:
            return result("Couldn't start")
        case .exited, .signaled:
            break
        default:
            return result("Outcome unknown")
        }

        var reason: String
        var code: String?
        if outcome.kind == .exited {
            guard outcome.hasExitCode else {
                add("exit code not recorded")
                return result("Outcome unknown")
            }
            let exit = outcome.exitCode
            if exit == 0 { return nil }
            let formatted = Self.formatExitCode(exit)
            code = "exit code \(formatted)"
            let posix = job.client.os != .windows
            if let known = Self.ntStatus[exit] {
                reason = known
            } else if exit == 137 {
                // SIGKILL through a shell on POSIX; Tuna's own termination code on Windows.
                reason = Self.terminated
            } else if posix, exit == 126 {
                reason = "Command not executable"
            } else if posix, exit == 127 {
                reason = "Command not found"
            } else if posix, exit == 130 {
                reason = Self.interrupted
            } else if posix, exit == 143 {
                reason = Self.terminated
            } else {
                reason = "Exited with code \(formatted)"
                code = nil
            }
        } else {
            var name = outcome.hasSignalName ? outcome.signalName : ""
            if name.isEmpty, outcome.hasSignalNumber { name = Self.signalNames[outcome.signalNumber] ?? "" }
            if let known = Self.signals[name] {
                reason = known
                code = outcome.hasSignalName && !outcome.signalName.isEmpty
                    ? outcome.signalName : "signal \(outcome.signalNumber)"
            } else if !name.isEmpty {
                reason = "Killed by signal \(name)"
            } else if outcome.hasSignalNumber {
                reason = "Killed by signal \(outcome.signalNumber)"
            } else {
                reason = "Killed by a signal"
            }
        }
        add(code)

        let cancelled = job.hasCancelRequestedAt
        let cancelReason = job.hasCancelReason ? job.cancelReason : ""
        if reason == Self.terminated, cancelled {
            reason += " (cancelled)"
            add(cancelReason)
        } else if cancelled {
            add(cancelReason.isEmpty ? "cancellation requested" : "cancellation requested: \(cancelReason)")
        }
        if job.hasBrokerTermination {
            let text = Presentation.terminationReasonText(job.brokerTermination.reason)
            if reason == Self.terminated {
                reason += " by broker"
                add(text)
            } else {
                add(text.map { "broker terminated: \($0)" } ?? "broker terminated")
            }
        }
        return result(reason)
    }

    /// Windows error-severity codes in hexadecimal, as Windows documents
    /// them; other codes in decimal.
    static func formatExitCode(_ code: Int64) -> String {
        if code >= 0x8000_0000, code <= 0xFFFF_FFFF { return String(format: "0x%08llX", code) }
        return String(code)
    }
}
