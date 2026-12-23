import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("SMB items")
struct SMBItemTests {
    @Test("a listed item's path is its folder's path and its name")
    func pathFromParent() throws {
        let folder: SMBPath = "Movies/2026"
        let item = try #require(SMBItem(name: "clip.mov", in: folder, kind: .file, size: 1_234))
        #expect(item.path == "Movies/2026/clip.mov")
        #expect(item.name == "clip.mov")
        #expect(item.size == 1_234)
    }

    @Test("a share is an item whose path is the share itself")
    func shareItem() {
        let item = SMBItem(path: "Movies", kind: .directory)
        #expect(item.name == "Movies")
        #expect(item.path == "Movies")
    }

    @Test("an item made from a path gives the same path back")
    func pathRoundTrip() throws {
        let item = SMBItem(path: "Movies/2026/clip.mov", kind: .file, size: 5)
        #expect(item.path == "Movies/2026/clip.mov")
        #expect(item == SMBItem(name: "clip.mov", in: "Movies/2026", kind: .file, size: 5))
    }

    @Test("folders have no size, and no size is negative")
    func sizes() {
        #expect(SMBItem(path: "Movies/a", kind: .directory, size: 4_096).size == 0)
        #expect(SMBItem(name: "a", in: "Movies", kind: .directory, size: 4_096)?.size == 0)
        #expect(SMBItem(path: "Movies/a", kind: .file, size: -1).size == 0)
        #expect(SMBItem(path: "Movies/a", kind: .symbolicLink, size: 8).size == 8)
    }

    @Test("a name no path can hold makes no item", arguments: ["", ".", "..", "a/b", "a\\b", "a\0b"])
    func unusableNames(name: String) {
        #expect(SMBItem(name: name, in: "Movies", kind: .file) == nil)
    }
}
