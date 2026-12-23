import Testing
@testable import TrimlySMBKit

@Suite("SMB credentials")
struct SMBCredentialsTests {
    private func resolved(
        _ user: String, domain: String = "", workstation: String = ""
    ) throws -> [String] {
        let login = try SMBCredentials(user: user, password: "p", domain: domain, workstation: workstation).resolved()
        #expect(login.password == "p")
        return [login.domain, login.workstation, login.user]
    }

    @Test("a user name may be written domain\\user or domain;workstation\\user")
    func spellings() throws {
        #expect(try resolved("me") == ["", "", "me"])
        #expect(try resolved("corp;me") == ["corp", "", "me"])
        #expect(try resolved("corp\\me") == ["corp", "", "me"])
        #expect(try resolved("corp;desk\\me") == ["corp", "desk", "me"])
        #expect(try resolved("") == ["", "", ""])
    }

    @Test("what is set explicitly wins over the spelling")
    func explicitFields() throws {
        #expect(try resolved("corp;me", domain: "home") == ["home", "", "me"])
        #expect(try resolved("corp;desk\\me", domain: "home", workstation: "laptop") == ["home", "laptop", "me"])
        #expect(try resolved("corp;desk\\me", domain: "home") == ["home", "desk", "me"])
        #expect(try resolved("corp\\me", workstation: "laptop") == ["corp", "laptop", "me"])
        #expect(try resolved("corp\\me", domain: "home") == ["home", "", "me"])
        #expect(try resolved("a;b;c") == ["", "", "a;b;c"])
    }

    @Test("more than one backslash is no login")
    func tooManyBackslashes() {
        #expect(throws: SMBError(.authenticationFailed)) {
            try SMBCredentials(user: "a\\b\\c", password: "p").resolved()
        }
    }

    @Test("guest signs in without a password")
    func guest() {
        #expect(SMBCredentials.guest.user == "guest")
        #expect(SMBCredentials.guest.password.isEmpty)
    }

    @Test("no description or dump shows the password")
    func passwordStaysHidden() {
        let secret = "hunter2-secret"
        let credentials = SMBCredentials(user: "me", password: secret, domain: "corp")
        var dumped = ""
        dump(credentials, to: &dumped)
        var wrapped = ""
        dump([Optional(credentials)], to: &wrapped)
        let mirrored = Mirror(reflecting: credentials).children.map { "\($0.value)" }
        let texts = [
            "\(credentials)", String(describing: credentials), String(reflecting: credentials),
            credentials.description, credentials.debugDescription, dumped, wrapped,
        ] + mirrored
        for text in texts {
            #expect(!text.contains(secret))
        }
        #expect(credentials.description.contains("me"))
        #expect(dumped.contains("corp"))
    }
}
