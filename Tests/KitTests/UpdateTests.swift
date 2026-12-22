import Foundation
import Testing
@testable import StudioKit

/// Check for Updates must open this project's own page, the one the release scripts link to.
@Test func updatesOpenThisProjectsReleases() throws {
    let list = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("script/release-links.txt")
    let project = try #require(try String(contentsOf: list, encoding: .utf8).split(separator: " ").first)
    #expect(Studio.releases == "https://github.com/theisegoria/\(project)/releases")
    #expect(URL(string: Studio.releases) != nil)
}
