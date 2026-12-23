import Synchronization
import Testing
@testable import TrimlySMBKit

private final class Lines: Sendable {
    private let values = Mutex<[String]>([])
    var all: [String] { values.withLock { $0 } }
    func append(_ level: SMBLog.Level, _ message: String) {
        values.withLock { $0.append("\(level) \(message)") }
    }
}

@Suite("SMB logging")
struct SMBLogTests {
    @Test("lines below the minimum level are neither written nor built")
    func minimumLevel() {
        let lines = Lines()
        let log = SMBLog(minimumLevel: .warning) { lines.append($0, $1) }
        var built = 0
        func message() -> String {
            built += 1
            return "line"
        }
        log.log(.debug, message())
        log.log(.info, message())
        log.log(.warning, message())
        log.log(.error, message())
        #expect(lines.all == ["warning line", "error line"])
        #expect(built == 2)
    }

    @Test("a disabled log builds nothing at any level")
    func disabled() {
        var built = 0
        func message() -> String {
            built += 1
            return "line"
        }
        for level in [SMBLog.Level.debug, .info, .warning, .error] {
            SMBLog.disabled.log(level, message())
        }
        #expect(built == 0)
    }

    @Test("levels order from debug up to error")
    func levels() {
        #expect([SMBLog.Level.error, .debug, .warning, .info].sorted() == [.debug, .info, .warning, .error])
        #expect(SMBLog.system.minimumLevel == .info)
    }
}
