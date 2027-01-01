import Foundation
import TunaContract

public enum JobSidebar {
    public struct Line: Equatable {
        public let flag: String
        public let value: String
    }

    public struct Command {
        public let original: String
        public let lines: [Line]
        public var initialLineCount: Int { self.lines.count > 8 ? 6 : self.lines.count }

        public init(_ original: String, home: String) {
            self.original = original
            let tokens = original.matches(of: #/(?:[A-Za-z0-9_@%+=:,./-]+|'[^']*'|\\')+/#).map { String($0.output) }
            guard !tokens.isEmpty, tokens.joined(separator: " ") == original else {
                self.lines = [Line(flag: "", value: JobSidebar.display(original))]
                return
            }
            var lines: [Line] = []
            var options = true
            var index = 0
            while index < tokens.count {
                let token = tokens[index]
                if index > 0, token == "--" { options = false }
                if index > 0, options, JobSidebar.isFlag(token) {
                    if let split = token.firstIndex(of: "=") {
                        let raw = String(token[token.index(after: split)...])
                        let value =
                            token.hasPrefix("'")
                            ? String(JobSidebar.path("'" + raw, home: home).dropFirst())
                            : JobSidebar.path(raw, home: home)
                        lines.append(Line(flag: String(token[..<split]), value: "=" + value))
                    } else if index + 1 < tokens.count, !JobSidebar.isFlag(tokens[index + 1]), tokens[index + 1] != "--"
                    {
                        index += 1
                        lines.append(Line(flag: token, value: " " + JobSidebar.path(tokens[index], home: home)))
                    } else {
                        lines.append(Line(flag: token, value: ""))
                    }
                } else {
                    lines.append(Line(flag: "", value: JobSidebar.path(token, home: home)))
                }
                index += 1
            }
            self.lines = lines
        }
    }

    private static func isFlag(_ token: String) -> Bool {
        let candidate =
            token.hasPrefix("'") && token.hasSuffix("'") && token.contains("=") ? token.dropFirst() : token[...]
        return candidate.first == "-"
            && candidate.drop(while: { $0 == "-" }).first.map { $0.isASCII && $0.isLetter } == true
    }

    private static func display(_ value: String) -> String {
        value.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n")
    }

    private static func path(_ token: String, home: String) -> String {
        let quote = token.hasPrefix("'") && token.hasSuffix("'") ? "'" : ""
        let path = quote.isEmpty ? token : String(token.dropFirst().dropLast())
        let normalizedHome = home.hasSuffix("/") || home.hasSuffix("\\") ? String(home.dropLast()) : home
        let windows = normalizedHome.contains("\\")
        let prefix = String(path.prefix(normalizedHome.count))
        let rest = path.dropFirst(normalizedHome.count)
        if !normalizedHome.isEmpty,
            windows ? prefix.lowercased() == normalizedHome.lowercased() : prefix == normalizedHome,
            rest.isEmpty || rest.first == "/" || (windows && rest.first == "\\")
        {
            return self.display(quote + "~" + rest.replacingOccurrences(of: "\\", with: windows ? "/" : "\\") + quote)
        }
        return self.display(token)
    }

    public static func worklogLabel(_ worklog: WorklogReference) -> String {
        let repo = worklog.repository?.split(separator: "/").last
        return (repo.map { "\($0) · " } ?? "") + "Worklog \(worklog.label)"
    }

    public static func issueTitle(_ title: String?) -> String? {
        guard let title else { return nil }
        return title.hasPrefix("Worklog: ") ? String(title.dropFirst("Worklog: ".count)) : title
    }

    public static func branch(_ job: Tuna_Job, fallback: String? = nil) -> String? {
        job.attribution.hasBranch && !job.attribution.branch.isEmpty ? job.attribution.branch : fallback
    }

    public struct ContextItem: Equatable {
        public let label: String
        public let value: String
        public var help: String? = nil
        public var url: URL? = nil
    }

    public static func context(_ job: Tuna_Job) -> [ContextItem] {
        var items: [ContextItem] = JobOutput.context(job).compactMap { item -> ContextItem? in
            switch item.label {
            case "Repository": ContextItem(label: item.label, value: item.value, url: Self.repositoryURL(job))
            case "Commit":
                ContextItem(
                    label: item.label, value: String(item.value.prefix(7)),
                    help: item.value.count > 7 ? item.value : nil, url: Self.commitURL(job, item.value))
            case "Purpose": ContextItem(label: item.label, value: item.value)
            default: nil
            }
        }
        if job.state == .running, job.hasProcess, job.process.pid > 0 {
            items.append(ContextItem(label: "PID", value: String(job.process.pid)))
        }
        return items
    }

    public static func repositoryURL(_ job: Tuna_Job) -> URL? {
        guard job.attribution.hasRepository, let host = job.attribution.extra[AttributionKey.repositoryHost] else {
            return nil
        }
        let parts = job.attribution.repository.split(separator: "/", omittingEmptySubsequences: false)
        let valid = ([Substring(host)] + parts).allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._:".contains($0)) }
        }
        return parts.count == 2 && valid ? URL(string: "https://\(host)/\(parts[0])/\(parts[1])") : nil
    }

    private static func commitURL(_ job: Tuna_Job, _ commit: String) -> URL? {
        guard !commit.isEmpty, commit.allSatisfy(\.isHexDigit), commit.allSatisfy(\.isASCII),
            let repository = repositoryURL(job)
        else { return nil }
        return repository.appendingPathComponent("commit").appendingPathComponent(commit)
    }

    public static func platform(
        _ job: Tuna_Job, brokerVersion: String?, os: Tuna_ClientOS, architecture: Tuna_ClientArchitecture,
        osVersion: String
    ) -> String? {
        guard job.hasClient else { return nil }
        let client = job.client
        func version(_ value: String) -> String {
            value.hasSuffix(".0") && value.split(separator: ".").count == 3 ? String(value.dropLast(2)) : value
        }
        let differs =
            (client.os != .unspecified && client.os != os)
            || (client.architecture != .unspecified && client.architecture != architecture)
            || (!client.osVersion.isEmpty && !osVersion.isEmpty && version(client.osVersion) != version(osVersion))
            || (!client.version.isEmpty && brokerVersion.map { !$0.isEmpty && $0 != client.version } == true)
        return differs ? Presentation.clientText(job) : nil
    }

    public static func extraDetails(_ job: Tuna_Job, worklog: WorklogReference?) -> [String] {
        var details: [String] = []
        if job.attempt > 1 { details.append("Attempt \(job.attempt)") }
        details.append(contentsOf: Presentation.weightDetails(job))
        if job.admittedByBackfill { details.append("Admitted by backfill") }
        if job.attribution.hasWorklog, worklog == nil { details.append("Worklog: \(job.attribution.worklog)") }
        if job.state == .finished, job.hasBrokerTermination {
            let reason = Presentation.terminationReasonText(job.brokerTermination.reason)
            details.append("Broker took over termination" + (reason.map { ": \($0)" } ?? ""))
        }
        return details
    }
}
