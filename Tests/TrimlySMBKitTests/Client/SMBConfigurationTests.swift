import Testing
@testable import TrimlySMBKit

@Suite("SMB configuration")
struct SMBConfigurationTests {
    @Test("the read timeout covers a cold connect, a request and one retry of both")
    func readBudget() {
        let configuration = SMBConfiguration()
        let twoAttempts = (configuration.connectTimeout + configuration.requestTimeout) * 2
        #expect(configuration.readTimeout > twoAttempts)
    }

    @Test("the defaults are longer and eager on Apple TV only")
    func platformDefaults() {
        let configuration = SMBConfiguration()
        #if os(tvOS)
        #expect(configuration.connectTimeout == .seconds(60))
        #expect(configuration.readTimeout == .seconds(150))
        #expect(configuration.opensFilesEagerly)
        #else
        #expect(configuration.connectTimeout == .seconds(10))
        #expect(configuration.readTimeout == .seconds(40))
        #expect(!configuration.opensFilesEagerly)
        #endif
        #expect(configuration.requestTimeout == .seconds(8))
        #expect(configuration.encryption == .whenServerRequires)
    }

    @Test("priorities order from background up to playback")
    func priorityOrder() {
        #expect(SMBPriority.allCases == [.background, .readAhead, .batch, .interactive, .playback])
        #expect(SMBPriority.allCases.sorted() == SMBPriority.allCases)
        #expect(SMBPriority.playback > .interactive)
    }
}
