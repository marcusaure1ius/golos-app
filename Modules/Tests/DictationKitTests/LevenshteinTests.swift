import Testing
@testable import DictationKit

@Suite struct LevenshteinTests {
    private func d(_ a: String, _ b: String) -> Int {
        Levenshtein.distance(Array(a), Array(b))
    }

    @Test func identicalIsZero() { #expect(d("код", "код") == 0) }
    @Test func emptyLeftIsRightLength() { #expect(d("", "код") == 3) }
    @Test func emptyRightIsLeftLength() { #expect(d("код", "") == 3) }
    @Test func singleSubstitution() { #expect(d("кот", "код") == 1) }
    @Test func insertion() { #expect(d("commit", "commits") == 1) }
    @Test func twoEdits() { #expect(d("кубернатис", "кубернетес") == 2) }
}
