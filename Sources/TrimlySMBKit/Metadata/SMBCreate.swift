import Darwin
import Foundation
internal import SMB2
internal import SMB2.Raw

/// The request that opens something on the server.
///
/// Its answer describes what was opened. libsmb2's own calls keep that to
/// themselves, so asking for a file's size would take another request.
enum SMBCreate {
    /// Asks to open a file for reading, as `smb2_open_async` would. Folders are
    /// refused, and so are symbolic links, which that call would follow.
    ///
    /// The answer has ``SMBReply/created``, with ``handle(from:on:)`` for reading.
    /// Returns 0 when it is on its way.
    static func openFile(
        at path: SMBPath, on context: UnsafeMutablePointer<smb2_context>, reply: SMBReply
    ) -> Int32 {
        let request = make(
            path, access: SMB2_FILE_READ_DATA | SMB2_FILE_READ_EA | SMB2_FILE_READ_ATTRIBUTES,
            options: SMB2_FILE_NON_DIRECTORY_FILE, on: context, reply: reply
        )
        guard let request else { return -ENOMEM }
        smb2_queue_pdu(context, request)
        return 0
    }

    /// Asks to describe a symbolic link itself. The server refuses to open one
    /// unless asked for it like this. `closed` gets the answer that ends the
    /// exchange, and `reply` before that what the server said about the link.
    static func describeLink(
        at path: SMBPath, on context: UnsafeMutablePointer<smb2_context>, reply: SMBReply, closed: SMBReply
    ) -> Int32 {
        let open = make(
            path, access: SMB2_FILE_READ_ATTRIBUTES, options: SMB2_FILE_OPEN_REPARSE_POINT, on: context, reply: reply
        )
        guard let open else { return -ENOMEM }
        var request = smb2_close_request()
        request.file_id = compound_file_id
        guard let close = smb2_cmd_close_async(context, &request, SMBReply.callback, closed.pointer) else {
            smb2_free_pdu(context, open)
            return -ENOMEM
        }
        smb2_add_compound_pdu(context, open, close)
        smb2_queue_pdu(context, open)
        return 0
    }

    /// Others may go on to write, rename and delete what is open.
    private static func make(
        _ path: SMBPath, access: Int32, options: Int32,
        on context: UnsafeMutablePointer<smb2_context>, reply: SMBReply
    ) -> UnsafeMutablePointer<smb2_pdu>? {
        path.wirePath.withCString { name in
            var create = smb2_create_request()
            create.requested_oplock_level = UInt8(SMB2_OPLOCK_LEVEL_NONE)
            create.impersonation_level = UInt32(SMB2_IMPERSONATION_IMPERSONATION)
            create.desired_access = UInt32(access)
            create.share_access = UInt32(SMB2_FILE_SHARE_READ | SMB2_FILE_SHARE_WRITE | SMB2_FILE_SHARE_DELETE)
            create.create_disposition = UInt32(SMB2_FILE_OPEN)
            create.create_options = UInt32(options)
            create.name = name
            return smb2_cmd_create_async(context, &create, SMBReply.createCallback, reply.pointer)
        }
    }

    /// The handle that the reads and the CLOSE of a file take. It belongs to the
    /// context, like one that libsmb2 opened itself. `nil` without memory.
    static func handle(
        from created: smb2_create_reply, on context: UnsafeMutablePointer<smb2_context>
    ) -> OpaquePointer? {
        var id = created.file_id
        return smb2_fh_from_file_id(context, &id)
    }
}

extension SMBReply {
    /// For a CREATE of one's own. A raw request gets the server's code where
    /// libsmb2's calls pass on a negated errno.
    static let createCallback: smb2_command_cb = { _, status, data, pointer in
        guard let pointer else { return }
        let reply = Unmanaged<SMBReply>.fromOpaque(pointer).takeUnretainedValue()
        reply.ntStatus = UInt32(bitPattern: status)
        reply.status = -nterror_to_errno(reply.ntStatus)
        if status == 0 { reply.created = data?.assumingMemoryBound(to: smb2_create_reply.self).pointee }
    }
}

extension SMBItem {
    /// What the answer to a CREATE says about `path`. That it is a link is not
    /// in there: it takes a request of its own to open one.
    init(path: SMBPath, kind: Kind? = nil, _ created: smb2_create_reply) {
        func date(_ ticks: UInt64) -> Date? {
            var time = smb2_timeval()
            smb2_win_to_timeval(ticks, &time)
            return SMBServerValue.date(
                seconds: UInt64(bitPattern: Int64(time.tv_sec)), nanoseconds: UInt64(time.tv_usec) * 1_000
            )
        }
        let isFolder = created.file_attributes & UInt32(SMB2_FILE_ATTRIBUTE_DIRECTORY) != 0
        self.init(
            path: path, kind: kind ?? (isFolder ? .directory : .file), size: Int64(clamping: created.end_of_file),
            creationDate: date(created.creation_time), modificationDate: date(created.last_write_time)
        )
    }
}
