import Testing
@testable import TrimlySMBKit

@Suite("SMB log budget")
struct SMBLogBudgetTests {
    @Test("a flood of lines is cut and counted")
    func floodIsCutAndCounted() {
        var budget = SMBLogBudget(lines: 2, seconds: 10)
        #expect(budget.admit(now: 0) == "")
        #expect(budget.admit(now: 1) == "")
        #expect(budget.admit(now: 2) == nil)
        #expect(budget.admit(now: 9) == nil)
        #expect(budget.admit(now: 10) == " suppressed=2")
        #expect(budget.admit(now: 11) == "")
    }
}
