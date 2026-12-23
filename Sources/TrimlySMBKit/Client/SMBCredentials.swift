import Foundation

/// What a client signs in with. NTLMSSP is the only method.
///
/// The password appears in no description and in no `dump` or `Mirror`.
public struct SMBCredentials: Hashable, Sendable {
    /// The user name. It may be written `domain\user`, `domain;user` or
    /// `domain;workstation\user`.
    ///
    /// The prefixes are never sent as part of the name. ``domain`` and
    /// ``workstation`` win over them where they are not empty.
    public var user: String
    public var password: String
    public var domain: String
    public var workstation: String

    public init(user: String, password: String, domain: String = "", workstation: String = "") {
        self.user = user
        self.password = password
        self.domain = domain
        self.workstation = workstation
    }

    /// The guest account, without a password.
    public static let guest = SMBCredentials(user: "guest", password: "")

    /// The names to send, with the prefixes of `user` moved to their places.
    ///
    /// - Throws: ``SMBError/Code/authenticationFailed`` for a user name with
    ///   more than one backslash.
    func resolved() throws(SMBError) -> SMBCredentials {
        let parts = user.components(separatedBy: ";")
        let hasDomain = parts.count == 2
        let login = (hasDomain ? parts[1] : user).components(separatedBy: "\\")
        guard login.count <= 2 else { throw SMBError(.authenticationFailed) }
        let prefix = login.count == 2 ? login[0] : ""

        var result = self
        result.user = login[login.count - 1]
        if domain.isEmpty { result.domain = hasDomain ? parts[0] : prefix }
        if workstation.isEmpty, hasDomain { result.workstation = prefix }
        return result
    }
}

extension SMBCredentials: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "SMBCredentials(user: \"\(user)\", password: <redacted>, "
            + "domain: \"\(domain)\", workstation: \"\(workstation)\")"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: ["user": user, "password": "<redacted>", "domain": domain, "workstation": workstation],
            displayStyle: .struct
        )
    }
}
