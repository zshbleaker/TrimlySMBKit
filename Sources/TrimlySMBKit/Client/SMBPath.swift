/// The place of a share, folder or file on a server: a share name and the
/// components inside it.
///
/// The server's address is not part of a path. In the string form the first
/// component is the share, as in `"Movies/2026/clip.mov"`.
///
/// No component is empty, `.` or `..`, or contains `/`, `\` or NUL, so a path
/// cannot lead out of its share.
public struct SMBPath: Hashable, Sendable {
    /// The name of the share.
    public let share: String
    /// The components inside the share, empty for the share's root.
    public let components: [String]

    /// Parses `share/folder/file`. One leading and one trailing `/` are
    /// accepted.
    ///
    /// Swift treats `SMBPath("…")` with a literal argument as a literal, see
    /// ``init(stringLiteral:)``. This initializer is for strings made at run
    /// time.
    ///
    /// - Throws: ``SMBError/Code/invalidPath``.
    public init(_ string: String) throws(SMBError) {
        var bytes = string.utf8[...]
        if bytes.first == UInt8(ascii: "/") { bytes = bytes.dropFirst() }
        if bytes.last == UInt8(ascii: "/") { bytes = bytes.dropLast() }
        let parts = bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard let share = parts.first else { throw SMBError(.invalidPath) }
        try self.init(share: share, components: Array(parts.dropFirst()))
    }

    /// Makes a path from a share name and the components inside it.
    ///
    /// - Throws: ``SMBError/Code/invalidPath``.
    public init(share: String, components: [String] = []) throws(SMBError) {
        guard Self.isValidComponent(share), components.allSatisfy(Self.isValidComponent) else {
            throw SMBError(.invalidPath)
        }
        self.init(validShare: share, components: components)
    }

    private init(validShare: String, components: [String]) {
        share = validShare
        self.components = components
    }

    /// The last component, or the share's name at its root.
    public var name: String { components.last ?? share }

    /// The folder that holds this item, `nil` for a share's root.
    public var parent: SMBPath? {
        guard !components.isEmpty else { return nil }
        return SMBPath(validShare: share, components: components.dropLast())
    }

    /// Whether this is a share itself and not something inside it.
    public var isShareRoot: Bool { components.isEmpty }

    /// The path of `component` inside this folder.
    ///
    /// - Throws: ``SMBError/Code/invalidPath``.
    public func appending(_ component: String) throws(SMBError) -> SMBPath {
        guard Self.isValidComponent(component) else { throw SMBError(.invalidPath) }
        return appending(valid: component)
    }

    func appending(valid component: String) -> SMBPath {
        SMBPath(validShare: share, components: components + [component])
    }

    /// The path of a share's root, for a name that has passed
    /// ``isValidComponent(_:)``.
    static func root(ofValidShare share: String) -> SMBPath {
        SMBPath(validShare: share, components: [])
    }

    /// The path inside the share, as it goes on the wire: `/`-joined, without a
    /// leading slash.
    var wirePath: String { components.joined(separator: "/") }

    /// Bytes, not characters: a combining mark after a separator would hide it
    /// from a comparison of characters.
    static func isValidComponent(_ component: String) -> Bool {
        guard !component.isEmpty, component != ".", component != ".." else { return false }
        return !component.utf8.contains {
            $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") || $0 == 0
        }
    }
}

extension SMBPath: CustomStringConvertible {
    /// The share and the components, `/`-joined.
    public var description: String {
        isShareRoot ? share : share + "/" + wirePath
    }
}

extension SMBPath: ExpressibleByStringLiteral {
    /// A path written in code, in the form ``init(_:)`` parses.
    ///
    /// - Precondition: the literal is a valid path. A literal that is not one
    ///   stops the program.
    public init(stringLiteral value: String) {
        // A variable, or `SMBPath` would take it for a literal again.
        let string = value
        do {
            try self.init(string)
        } catch {
            preconditionFailure("Not an SMB path: \(value)")
        }
    }
}
