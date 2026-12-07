import Foundation
import Testing
@testable import MacCleanCore

@Test func exclusionCoversDescendantsOnly() {
    var exclusions = ResultExclusions()
    let added = exclusions.add(URL(fileURLWithPath: "/Users/me/Downloads/Old/"))
    #expect(added)
    #expect(exclusions.excludes(URL(fileURLWithPath: "/Users/me/Downloads/Old")))
    #expect(exclusions.excludes(URL(fileURLWithPath: "/Users/me/Downloads/Old/a.zip")))
    #expect(!exclusions.excludes(URL(fileURLWithPath: "/Users/me/Downloads/Older")))
    let nested = exclusions.add(URL(fileURLWithPath: "/Users/me/Downloads/Old/a.zip"))
    #expect(!nested)
    exclusions.remove("/Users/me/Downloads/Old")
    #expect(exclusions.paths.isEmpty)
}

@Test func exclusionListIsBounded() {
    let exclusions = ResultExclusions(paths: (0..<(ResultExclusions.limit + 20)).map { "/tmp/item-\($0)" })
    #expect(exclusions.paths.count == ResultExclusions.limit)
}

@Test func searchMatchesAllTerms() {
    #expect(ResultSearch.matches("", ["anything"]))
    #expect(ResultSearch.matches("xcode derived", ["Xcode DerivedData", "/Users/me/Library"]))
    #expect(ResultSearch.matches("cafe", ["Café cache"]))
    #expect(!ResultSearch.matches("xcode npm", ["Xcode DerivedData"]))
}
