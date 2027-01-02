import GRPCCore
import GRPCNIOTransportHTTP2TransportServices
import GRPCProtobuf
import Testing
import TunaContract
import TunaMonitorCore

struct GRPCBrokerClientTests {
    @Test func recentFinishedJobsAcceptsResponsesOverFourMebibytes() async throws {
        var response = Tuna_ListJobsResponse()
        response.eventSeq = 7
        response.jobs = (0..<500).map { index in
            var job = Tuna_Job()
            job.jobID = "job-\(index)"
            job.command = String(repeating: "x", count: 9_000)
            job.state = .finished
            return job
        }
        let bytes: [UInt8] = try response.serializedBytes()
        #expect(bytes.count > 4 * 1024 * 1024)

        let transport = HTTP2ServerTransport.TransportServices(
            address: .ipv4(host: "127.0.0.1", port: 0), transportSecurity: .plaintext)
        let server = GRPCServer(transport: transport, services: [ListJobsService(response: response)])
        try await withThrowingDiscardingTaskGroup { group in
            group.addTask { try await server.serve() }
            defer { server.beginGracefulShutdown() }
            let port = try #require(try await transport.listeningAddress.ipv4?.port)

            let page = try await GRPCBrokerClient(port: port).recentFinishedJobs(limit: 500)

            #expect(page.eventSeq == 7)
            #expect(page.jobs.count == 500)
        }
    }
}

private struct ListJobsService: RegistrableRPCService {
    let response: Tuna_ListJobsResponse

    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        let response = self.response
        router.registerHandler(
            forMethod: Tuna_ControlService.Method.ListJobs.descriptor,
            deserializer: ProtobufDeserializer<Tuna_ListJobsRequest>(),
            serializer: ProtobufSerializer<Tuna_ListJobsResponse>()
        ) { _, _ in
            StreamingServerResponse(single: ServerResponse(message: response))
        }
    }
}
