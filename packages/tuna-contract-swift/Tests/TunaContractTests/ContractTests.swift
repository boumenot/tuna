import Foundation
import TunaContract
import Testing

// The Go bindings test in apps/tuna/gen/tunapb asserts the same bytes.
private let submitJobHex =
    "0a2431623461323765632d376537352d346333612d396436322d33323236326538613836343812096461727420746573"
    + "741a042f72657020022a0d0a0474756e611205302e302e3132150a0c626f756d656e6f742f7265702a056275696c643a"
    + "260a2430663162633533632d396135612d343165652d613232622d643462363139303734666233"

private func sampleSubmitJob() -> Tuna_SubmitJobRequest {
    var request = Tuna_SubmitJobRequest()
    request.idempotencyKey = "1b4a27ec-7e75-4c3a-9d62-32262e8a8648"
    request.command = "dart test"
    request.cwd = "/rep"
    request.weight = 2
    request.client.name = "tuna"
    request.client.version = "0.0.1"
    request.attribution.repository = "boumenot/rep"
    request.attribution.purpose = "build"
    request.runner.incarnationID = "0f1bc53c-9a5a-41ee-a22b-d4b619074fb3"
    return request
}

private func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

@Test func submitJobMatchesGoEncoding() throws {
    let encoded: Data = try sampleSubmitJob().serializedBytes()
    #expect(hex(encoded) == submitJobHex)
    let decoded = try Tuna_SubmitJobRequest(serializedBytes: encoded)
    #expect(decoded == sampleSubmitJob())
    #expect(!decoded.hasRetryOfJobID)
}

@Test func finishMeasurementsMatchGoEncoding() throws {
    var report = Tuna_ReportFinishedRequest()
    report.jobID = "job"
    report.grantID = "grant"
    report.process.pid = 42
    report.process.startTime.seconds = 1_764_121_200
    report.process.startTime.nanos = 123_456_789
    report.elapsed = .init()
    report.rootCpuTime.seconds = 1
    report.rootCpuTime.nanos = 234_000_000
    let encoded: Data = try report.serializedBytes()
    #expect(hex(encoded) == "0a036a6f6212056772616e742a0f082a120b08f0b499c90610959aef3a32003a07080110809dca6f")
    let decoded = try Tuna_ReportFinishedRequest(serializedBytes: encoded)
    #expect(decoded == report)
    #expect(decoded.hasElapsed && decoded.elapsed.seconds == 0 && decoded.elapsed.nanos == 0)
    #expect(decoded.hasRootCpuTime && decoded.rootCpuTime.seconds == 1 && decoded.rootCpuTime.nanos == 234_000_000)
}

@Test func statusLoadAveragesMatchGoEncoding() throws {
    var status = Tuna_BrokerStatus()
    status.loadAverage1M = 1.25
    status.loadAverage5M = 2.5
    status.loadAverage15M = 0
    let encoded: Data = try status.serializedBytes()
    #expect(hex(encoded) == "51000000000000f43f8101000000000000044089010000000000000000")
    let decoded = try Tuna_BrokerStatus(serializedBytes: encoded)
    #expect(decoded == status)
    #expect(decoded.hasLoadAverage15M && decoded.loadAverage15M == 0)
}

@Test func contractNames() {
    #expect(Tuna_RunnerService.descriptor.fullyQualifiedService == "tuna.RunnerService")
    #expect(Tuna_ControlService.descriptor.fullyQualifiedService == "tuna.ControlService")
    #expect(Tuna_ErrorReason.jobNotWaiting.rawValue == 5)
    #expect(TunaContract.errorDomain == "tuna")
}

@Test func serviceIdentityAndProtocol() throws {
    var health = Tuna_Health()
    health.live = true
    health.ready = false
    health.serviceIdentity = "tuna"
    health.serviceVersion = "any"
    health.protocolVersion = 1
    health.minProtocolVersion = 1
    try TunaContract.checkService(health)

    var wrong = health
    wrong.serviceIdentity = "unrelated"
    #expect(throws: TunaContract.ServiceCompatibilityError.identityMismatch) {
        try TunaContract.checkService(wrong)
    }
    wrong = health
    wrong.protocolVersion = 0
    wrong.minProtocolVersion = 0
    #expect(throws: TunaContract.ServiceCompatibilityError.missingProtocolVersion) {
        try TunaContract.checkService(wrong)
    }
    wrong = health
    wrong.protocolVersion = 2
    wrong.minProtocolVersion = 2
    #expect(throws: TunaContract.ServiceCompatibilityError.incompatibleVersion) {
        try TunaContract.checkService(wrong)
    }
    wrong = health
    wrong.live = false
    #expect(throws: TunaContract.ServiceCompatibilityError.notLive) {
        try TunaContract.checkService(wrong)
    }

    for (client, low, high, compatible) in [
        (1, 1, 1, true),
        (1, 1, 2, true),
        (1, 2, 2, false),
        (3, 1, 2, false),
        (1, 2, 1, false),
    ] as [(UInt32, UInt32, UInt32, Bool)] {
        health.minProtocolVersion = low
        health.protocolVersion = high
        let result = Result { try TunaContract.checkService(health, clientProtocol: client) }
        #expect(((try? result.get()) != nil) == compatible)
    }
}
