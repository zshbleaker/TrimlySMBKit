import Foundation
import TrimlySMBKit

/// `shares`, `ls` and `stat`.
extension SMBProbe {
    static func shares(_ client: SMBClient) async throws {
        let shares = try await client.shares()
        let width = shares.map { $0.name.count }.max() ?? 0
        for share in shares {
            var line = Terminal.printable(share.name)
            if !share.comment.isEmpty {
                line += String(repeating: " ", count: width - share.name.count + 2) + Terminal.printable(share.comment)
            }
            print(line)
        }
    }

    static func list(_ folder: SMBPath, _ client: SMBClient) async throws {
        let items = try await client.items(in: folder).sorted {
            if ($0.kind == .directory) != ($1.kind == .directory) { return $0.kind == .directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let width = items.map { String($0.size).count }.max() ?? 0
        for item in items {
            let size = item.kind == .directory ? "-" : String(item.size)
            let name = Terminal.printable(item.name)
            print(
                String(repeating: " ", count: max(width - size.count, 0)) + size,
                date(item.modificationDate),
                item.kind == .directory ? name + "/" : item.kind == .symbolicLink ? name + "@" : name
            )
        }
    }

    static func stat(_ path: SMBPath, _ client: SMBClient) async throws {
        let item = try await client.item(at: path)
        let kind = switch item.kind {
        case .file: "file"
        case .directory: "folder"
        case .symbolicLink: "symbolic link"
        }
        print("name:     \(Terminal.printable(item.name))")
        print("kind:     \(kind)")
        print("size:     \(item.size)")
        print("created:  \(date(item.creationDate))")
        print("modified: \(date(item.modificationDate))")
    }

    /// Local time, `-` when the server has none.
    private static func date(_ date: Date?) -> String {
        guard let date else { return "-               " }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
