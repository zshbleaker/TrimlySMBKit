import Foundation

enum Terminal {
    static func error(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    /// Whether somebody watches standard error, so that progress is worth
    /// showing.
    static let showsProgress = isatty(STDERR_FILENO) != 0

    /// Replaces the line of progress.
    static func progress(_ line: String) {
        guard showsProgress else { return }
        FileHandle.standardError.write(Data("\r\u{1B}[K\(line)".utf8))
    }

    static func endProgress() {
        progress("")
    }

    /// A name from a server, without the control characters that could make a
    /// terminal do things.
    static func printable(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map {
            $0.properties.generalCategory == .control ? "?" : $0
        }))
    }

    /// Asks on the terminal, without showing what is typed.
    static func askForPassword() throws -> String {
        var buffer = [CChar](repeating: 0, count: 1_024)
        defer { _ = buffer.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        guard readpassphrase("Password: ", &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
            throw CommandError("Set SMB_PASSWORD, or run in a terminal to be asked for the password.")
        }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
