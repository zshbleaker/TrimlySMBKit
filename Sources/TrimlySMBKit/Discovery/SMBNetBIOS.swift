import Foundation
import Network

/// The NetBIOS node status query (RFC 1002 §4.2.17–18), by which a machine that
/// announces nothing still tells its name.
enum SMBNetBIOS {
    static func request(transaction: UInt16) -> Data {
        var bytes: [UInt8] = [UInt8(transaction >> 8), UInt8(transaction & 255), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 32]
        for byte in [UInt8(42)] + Array(repeating: UInt8(0), count: 15) {
            bytes.append(65 + (byte >> 4))
            bytes.append(65 + (byte & 15))
        }
        bytes += [0, 0, 33, 0, 1]
        return Data(bytes)
    }

    /// The machine's name in a reply, never a workgroup's (the group bit).
    /// `nil` for a reply that is malformed, truncated or not for `transaction`.
    static func serverName(in packet: Data, transaction: UInt16) -> String? {
        let bytes = Array(packet)
        func word(_ offset: Int) -> UInt16 { UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]) }
        guard bytes.count >= 12, word(0) == transaction,
              word(2) & 0x8000 != 0, word(2) & 0x7a0f == 0,
              word(4) <= 1, word(6) > 0, word(6) <= 16 else { return nil }
        var cursor = 12
        func skipName() -> Bool {
            while cursor < bytes.count {
                let length = Int(bytes[cursor]); cursor += 1
                if length == 0 { return true }
                if length & 0xc0 == 0xc0 {
                    guard cursor < bytes.count else { return false }
                    cursor += 1
                    return true
                }
                guard length <= 63, cursor + length <= bytes.count else { return false }
                cursor += length
            }
            return false
        }
        for _ in 0..<word(4) {
            guard skipName(), cursor + 4 <= bytes.count else { return nil }
            cursor += 4
        }
        for _ in 0..<word(6) {
            guard skipName(), cursor + 10 <= bytes.count else { return nil }
            let type = word(cursor), recordClass = word(cursor + 2), size = Int(word(cursor + 8))
            cursor += 10
            guard cursor + size <= bytes.count else { return nil }
            let end = cursor + size
            defer { cursor = end }
            guard type == 33, recordClass == 1, size >= 1 else { continue }
            let count = Int(bytes[cursor]); cursor += 1
            guard count * 18 + 1 <= size else { return nil }
            var workstation: String?
            for _ in 0..<count {
                let suffix = bytes[cursor + 15], flags = word(cursor + 16)
                let raw = bytes[cursor..<(cursor + 15)]
                cursor += 18
                guard flags & 0x8000 == 0, flags & 0x0400 != 0,
                      flags & 0x1800 == 0, raw.allSatisfy({ (32...126).contains($0) }),
                      let name = String(bytes: raw, encoding: .ascii)?.trimmingCharacters(in: .whitespaces),
                      !name.isEmpty else { continue }
                // The file server's own name wins over the workstation's.
                if suffix == 0x20 { return name }
                if suffix == 0 { workstation = name }
            }
            if let workstation { return workstation }
        }
        return nil
    }

    /// Asks the machine at `address` once, and waits `limit` at most.
    static func name(of address: String, port: UInt16 = 137, within limit: Duration = .seconds(1)) async -> String? {
        guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let transaction = UInt16.random(in: 1...UInt16.max)
        let connection = NWConnection(host: NWEndpoint.Host(address), port: port, using: .udp)
        return await SMBNetworkQuestion.ask(over: connection, within: limit, otherwise: nil) {
            connection, answer in
            connection.stateUpdateHandler = { [weak connection] state in
                switch state {
                case .ready:
                    connection?.send(
                        content: request(transaction: transaction),
                        completion: .contentProcessed { [weak connection] error in
                            guard error == nil, let connection else { return answer(nil) }
                            connection.receiveMessage { data, _, _, _ in
                                answer(data.flatMap { serverName(in: $0, transaction: transaction) })
                            }
                        }
                    )
                case .failed, .cancelled:
                    answer(nil)
                default:
                    break
                }
            }
        }
    }
}
