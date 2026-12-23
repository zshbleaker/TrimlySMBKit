import Darwin
import Foundation
internal import SMB2

/// The requests themselves, each a blocking exchange on one connection.
extension SMBMetadata {
    /// In the server's order.
    func items(in folder: SMBPath, on connection: SMBContext) throws(SMBError) -> [SMBItem] {
        let reply = try send(on: connection) { smb2_opendir_async($0, folder.wirePath, SMBReply.callback, $1) }
        guard let handle = reply.handle else { throw SMBError(.connectionLost) }
        let listing = UnsafeMutablePointer<smb2dir>(handle)
        defer { smb2_closedir(connection.pointer, listing) }
        var items: [SMBItem] = []
        while let entry = smb2_readdir(connection.pointer, listing)?.pointee {
            guard let name = entry.name else { continue }
            let stat = entry.st
            if let item = SMBItem(
                name: String(cString: name), in: folder, kind: SMBItem.Kind(stat), size: Int64(clamping: stat.smb2_size),
                creationDate: SMBServerValue.date(seconds: stat.smb2_btime, nanoseconds: stat.smb2_btime_nsec),
                modificationDate: SMBServerValue.date(seconds: stat.smb2_mtime, nanoseconds: stat.smb2_mtime_nsec)
            ) { items.append(item) }
        }
        return items.reversed() // libsmb2 puts each entry before the ones it had
    }

    func item(at path: SMBPath, on connection: SMBContext) throws(SMBError) -> SMBItem {
        var stat = smb2_stat_64()
        do throws(SMBError) {
            try withUnsafeMutablePointer(to: &stat) { stat throws(SMBError) in
                _ = try send(on: connection) { smb2_stat_async($0, path.wirePath, stat, SMBReply.callback, $1) }
            }
        } catch {
            guard error.code == .symbolicLink else { throw error }
            return try link(at: path, on: connection)
        }
        return SMBItem(
            path: path, kind: SMBItem.Kind(stat), size: Int64(clamping: stat.smb2_size),
            creationDate: SMBServerValue.date(seconds: stat.smb2_btime, nanoseconds: stat.smb2_btime_nsec),
            modificationDate: SMBServerValue.date(seconds: stat.smb2_mtime, nanoseconds: stat.smb2_mtime_nsec)
        )
    }

    /// The link itself, not its target.
    private func link(at path: SMBPath, on connection: SMBContext) throws(SMBError) -> SMBItem {
        let link = SMBReply()
        // Its answer comes before the one that `exchange` waits for.
        defer { withExtendedLifetime(link) {} }
        _ = try exchange(on: connection) { connection, closed in
            guard let context = connection.pointer else { return -ENOTCONN }
            return SMBCreate.describeLink(at: path, on: context, reply: link, closed: closed)
        }
        guard let created = link.created else {
            throw Self.failure(status: link.status ?? 0, ntStatus: link.ntStatus)
        }
        return SMBItem(path: path, kind: .symbolicLink, created)
    }

    /// The shares worth showing, in the server's order. `connection` has to be
    /// one to ``controlShare``.
    func shares(on connection: SMBContext) throws(SMBError) -> [SMBShare] {
        let reply = try send(on: connection) { smb2_share_enum_async($0, SMB2_SHARE_INFO_1, SMBReply.callback, $1) }
        guard let data = reply.handle.map(UnsafeMutableRawPointer.init) else { throw SMBError(.connectionLost) }
        defer { smb2_free_data(connection.pointer, data) }
        let answer = data.assumingMemoryBound(to: smb2_share_enum_reply.self).pointee
        guard let first = answer.share_info.info_1, answer.entries_read > 0 else {
            // A Windows error code, not an NT status.
            guard let code = reply.status, code != 0 else { return [] }
            login.log.log(.error, "[SMB-METADATA] share list refused conn=\(connection.label) code=\(code)")
            throw SMBError(code == 5 ? .accessDenied : .failed) // 5 is ERROR_ACCESS_DENIED
        }
        return UnsafeBufferPointer(start: first, count: Int(answer.entries_read)).compactMap { share in
            guard let name = share.netname.map({ String(cString: $0) }),
                  SMBServerValue.isVisibleShare(name, type: share.type) else { return nil }
            return SMBShare(name: name, comment: share.remark.map { String(cString: $0) } ?? "")
        }
    }

    /// An `exchange` that throws what the server refused.
    private func send(
        on connection: SMBContext, _ request: (UnsafeMutablePointer<smb2_context>?, UnsafeMutableRawPointer) -> Int32
    ) throws(SMBError) -> SMBReply {
        let reply = try exchange(on: connection) { request($0.pointer, $1.pointer) }
        guard let status = reply.status, status < 0 else { return reply }
        // Not every call of libsmb2 passes the server's code on. With one request
        // at a time, the last header is this one's. But it can also be the answer
        // to a later part of a compound, which only failed because this one did.
        let reasons = [reply.ntStatus, connection.pointer?.pointee.hdr.status ?? 0]
        let reason = reasons.first { $0 != 0 && nterror_to_errno($0) == -status }
        throw Self.failure(status: status, ntStatus: reason ?? 0)
    }

    private static func failure(status: Int32, ntStatus: UInt32) -> SMBError {
        switch SMBReplyFailure(status: status, ntStatus: ntStatus) {
        case .request(let error): error
        case .handle, .connection: SMBError(.connectionLost, status: ntStatus)
        }
    }
}

private extension SMBItem.Kind {
    init(_ stat: smb2_stat_64) {
        switch stat.smb2_type {
        case UInt32(SMB2_TYPE_DIRECTORY): self = .directory
        case UInt32(SMB2_TYPE_LINK): self = .symbolicLink
        default: self = .file
        }
    }
}
