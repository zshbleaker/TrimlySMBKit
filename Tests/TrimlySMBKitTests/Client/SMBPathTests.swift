import Testing
@testable import TrimlySMBKit

@Suite("SMB paths")
struct SMBPathTests {
    @Test("the first component is the share, the rest is inside it")
    func splitsTheShare() throws {
        let path: SMBPath = "Movies/2026/clip.mov"
        #expect(path.share == "Movies")
        #expect(path.components == ["2026", "clip.mov"])
        #expect(path.name == "clip.mov")
        #expect(path.wirePath == "2026/clip.mov")
        #expect(path.description == "Movies/2026/clip.mov")
        #expect(!path.isShareRoot)
    }

    @Test("a share alone is its root, with an empty wire path")
    func shareRoot() throws {
        let root: SMBPath = "Movies"
        #expect(root.isShareRoot)
        #expect(root.name == "Movies")
        #expect(root.components.isEmpty)
        #expect(root.wirePath == "")
        #expect(root.parent == nil)
    }

    @Test("parents lead back to the share, and appending leads down again")
    func parentAndAppending() throws {
        let path: SMBPath = "Movies/2026/clip.mov"
        #expect(path.parent == "Movies/2026")
        #expect(path.parent?.parent == "Movies")
        #expect(try path.parent?.appending("clip.mov") == path)
    }

    @Test("one slash at either end is accepted", arguments: ["/Movies/a", "Movies/a/", "/Movies/a/"])
    func surroundingSlashes(string: String) throws {
        #expect(try SMBPath(string) == SMBPath(share: "Movies", components: ["a"]))
    }

    @Test("a string that is no path is refused", arguments: [
        "", "/", "//", "//Movies", "Movies//", "Movies//a", "Movies/.", "Movies/../a", ".", "..",
        "Movies\\a", "Movies/a\\b", "Movies/a\0b",
    ])
    func invalidStrings(string: String) {
        #expect(throws: SMBError(.invalidPath)) { try SMBPath(string) }
    }

    @Test("components cannot hold separators, NUL or dot names", arguments: [
        "", ".", "..", "a/b", "a\\b", "a\0b", "/\u{301}", "\\\u{301}",
    ])
    func invalidComponents(component: String) {
        #expect(throws: SMBError(.invalidPath)) { try SMBPath(share: "Movies", components: [component]) }
        #expect(throws: SMBError(.invalidPath)) { try SMBPath(share: component) }
        #expect(throws: SMBError(.invalidPath)) { try SMBPath(share: "Movies").appending(component) }
    }

    @Test("names with spaces, accents, emoji and leading dots are ordinary names", arguments: [
        "clip 10.mov", "Caf\u{e9}.mov", "\u{1F3AC} take.mov", ".hidden", "...", "a:b;c",
    ])
    func ordinaryNames(name: String) throws {
        let path = try SMBPath(share: "Movies", components: [name])
        #expect(try SMBPath(path.description) == path)
        #expect(path.name == name)
    }
}
