import Foundation
import SwiftProtobuf
import Testing
import TunaContract

@testable import TunaMonitorCore

/// Checks every case in `docs/design/monitor/failure-reasons.json`, which
/// the Windows Core and the CLI also check, so the three cannot drift apart.
@Suite struct FailureReasonTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let name: String
        let job: String
        let outcome: String
        let reason: String?
        let detail: String?
        var testDescription: String { self.name }
    }

    static var cases: [Case] {
        let url = MonitorFixtureTests.directory.deletingLastPathComponent().appendingPathComponent(
            "failure-reasons.json")
        guard let data = try? Data(contentsOf: url),
            let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let cases = file["cases"] as? [[String: Any]]
        else { return [] }
        return cases.map { entry in
            let job = (try? JSONSerialization.data(withJSONObject: entry["job"] ?? [:])) ?? Data()
            return Case(
                name: entry["name"] as? String ?? "", job: String(decoding: job, as: UTF8.self),
                outcome: entry["outcome"] as? String ?? "", reason: entry["reason"] as? String,
                detail: entry["detail"] as? String)
        }
    }

    @Test func casesExist() {
        #expect(Self.cases.count >= 20)
    }

    @Test(arguments: Self.cases) func matchesSharedCase(_ shared: Case) throws {
        let job = try Tuna_Job(jsonString: shared.job)
        #expect(FinishedHistory.classify(job).rawValue == shared.outcome)
        let expected = shared.reason.map { FailureReason(reason: $0, detail: shared.detail) }
        #expect(FailureReason.of(job) == expected)
    }
}
