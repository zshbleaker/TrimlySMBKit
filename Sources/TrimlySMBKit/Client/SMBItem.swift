import Foundation

/// A file, folder or symbolic link on a server, as a listing or a query
/// describes it.
public struct SMBItem: Hashable, Sendable {
    /// What an item is.
    public enum Kind: Hashable, Sendable {
        case file
        case directory
        /// A link. It is reported as one and never followed.
        case symbolicLink
    }

    /// The item's name, which for a share's root is the share's name.
    public let name: String
    public let kind: Kind
    /// The size in bytes, 0 for folders.
    public let size: Int64
    /// `nil` when the server has none.
    public let creationDate: Date?
    /// `nil` when the server has none.
    public let modificationDate: Date?
    /// `nil` for a share itself. The items of one listing share it, so a large
    /// folder does not build a component array for each.
    private let parent: SMBPath?

    /// Where the item is.
    public var path: SMBPath {
        parent?.appending(valid: name) ?? .root(ofValidShare: name)
    }

    /// Describes an item that is already known, for example one that was saved
    /// earlier.
    public init(
        path: SMBPath,
        kind: Kind,
        size: Int64 = 0,
        creationDate: Date? = nil,
        modificationDate: Date? = nil
    ) {
        self.init(
            validName: path.name, parent: path.parent, kind: kind, size: size,
            creationDate: creationDate, modificationDate: modificationDate
        )
    }

    /// An entry of `folder`. `nil` when no path can hold the name.
    init?(
        name: String,
        in folder: SMBPath,
        kind: Kind,
        size: Int64 = 0,
        creationDate: Date? = nil,
        modificationDate: Date? = nil
    ) {
        guard SMBPath.isValidComponent(name) else { return nil }
        self.init(
            validName: name, parent: folder, kind: kind, size: size,
            creationDate: creationDate, modificationDate: modificationDate
        )
    }

    private init(
        validName: String, parent: SMBPath?, kind: Kind, size: Int64,
        creationDate: Date?, modificationDate: Date?
    ) {
        name = validName
        self.parent = parent
        self.kind = kind
        self.size = kind == .directory ? 0 : max(size, 0)
        self.creationDate = creationDate
        self.modificationDate = modificationDate
    }
}
