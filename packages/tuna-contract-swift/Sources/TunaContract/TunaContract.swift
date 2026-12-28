import Foundation
import TunaContractVersion

/// Constants shared by every Tuna client. The protobuf messages and
/// gRPC clients in this module are generated from docs/tuna.proto.
public enum TunaContract {
    /// The `google.rpc.ErrorInfo` domain attached to every non-OK status.
    public static let errorDomain = "tuna"
    /// Informational; compatibility uses the protocol range.
    public static let serviceVersion = String(cString: tuna_contract_service_version())
    /// The wire protocol this client speaks.
    public static let protocolVersion: UInt32 = 1

    public enum ServiceCompatibilityError: Error, Equatable {
        case identityMismatch
        case incompatibleVersion
        case missingProtocolVersion
        case notLive
    }

    /// Accepts a live Tuna broker whose protocol range includes
    /// `clientProtocol`. Service versions are informational.
    public static func checkService(
        _ health: Tuna_Health,
        clientProtocol: UInt32 = TunaContract.protocolVersion
    ) throws {
        guard health.serviceIdentity == Self.errorDomain else {
            throw ServiceCompatibilityError.identityMismatch
        }
        let low = health.minProtocolVersion
        let high = health.protocolVersion
        guard low != 0, high != 0 else {
            throw ServiceCompatibilityError.missingProtocolVersion
        }
        guard low <= clientProtocol, clientProtocol <= high else {
            throw ServiceCompatibilityError.incompatibleVersion
        }
        guard health.live else {
            throw ServiceCompatibilityError.notLive
        }
    }
}
