import Darwin
import Foundation

/// A socket on 127.0.0.1 and a port the system chose, closed with the object.
final class LoopbackSocket: Sendable {
    enum Kind { case tcp, tcpNotListening, udp }

    let port: UInt16
    private let descriptor: Int32

    init(_ kind: Kind) throws {
        let descriptor = socket(AF_INET, kind == .udp ? SOCK_DGRAM : SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound, kind != .tcp || listen(descriptor, 8) == 0 else {
            close(descriptor)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit { close(descriptor) }

    /// Waits for one datagram, on a thread of its own, sends what `reply` makes
    /// of it back, and gives its length. Gives up after 30 s.
    func answerOneDatagram(_ reply: @escaping @Sendable (Data) -> Data) -> Task<Int, Never> {
        var limit = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let descriptor = descriptor
        return Task { @concurrent [self] in
            _ = self
            var buffer = [UInt8](repeating: 0, count: 1_024)
            var sender = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            return withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sender in
                    let count = recvfrom(descriptor, &buffer, buffer.count, 0, sender, &length)
                    guard count > 0 else { return 0 }
                    let answer = reply(Data(buffer.prefix(count)))
                    _ = answer.withUnsafeBytes {
                        sendto(descriptor, $0.baseAddress, $0.count, 0, sender, length)
                    }
                    return count
                }
            }
        }
    }
}
