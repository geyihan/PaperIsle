import Foundation
import Testing
@testable import PaperIsle
import IsleCore

struct ExtensionTests {
    private typealias Provider = OmniFocusExtension
    private let library = UUID()
    private let document = UUID()
    private let sample = "omnifocus:///task/mbp0SlWkvqq"

    @Test func draftDeliversOnlyNameAndBacklink() throws {
        let title = "核对 C++ & SQL #1?&autosave=true"
        let url = try Provider.draftURL(title: title, libraryID: library, documentID: document)
        let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "omnifocus")
        #expect(parts.path == "/add")
        #expect(parts.fragment == nil)
        #expect(url.absoluteString.contains("%2B"))
        let items = try #require(parts.queryItems)
        #expect(items.map(\.name) == ["name", "note"])
        #expect(items.first?.value == title)
        let backlink = try #require(items.last?.value.flatMap(URL.init(string:)))
        #expect(Desktop.destination(backlink) == EntryKey(library: library, document: document))
    }

    @Test(arguments: ["", "  ", "换\n行", "前\0后", String(repeating: "A", count: 201)])
    func invalidDraftNameRejected(_ title: String) {
        #expect(throws: Problem.self) {
            try Provider.draftURL(title: title, libraryID: library, documentID: document)
        }
    }

    @Test(arguments: [
        "", "https://example.org/", "omnifocus://host/task/a", "omnifocus:///add?name=abc",
        "omnifocus:///task/", "omnifocus:///task/../add", "omnifocus:///task/id?foo=1",
        "omnifocus:///task/id#fragment", "omnifocus:///task/a%2F..", "omnifocus:///task/a b",
        "omnifocus:///task/" + String(repeating: "x", count: 129)
    ])
    func rejectArbitraryURL(_ input: String) {
        #expect(throws: Problem.self) { try Provider.taskURL(input) }
    }

    @Test func localLinksRespectEnablementAndScope() throws {
        let suite = "PaperIsleTests.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let store = Provider.Links(libraryID: library, documentID: document, defaults: prefs)
        #expect(throws: Problem.self) { try store.add(sample) }
        prefs.set(true, forKey: Provider.enabledKey)
        let link = try Provider.taskURL(sample)
        #expect(try store.add("  \(sample)\n") == [link])
        #expect(throws: Problem.self) { try store.add(sample) }
        let otherLibrary = Provider.Links(libraryID: UUID(), documentID: document, defaults: prefs)
        let otherDoc = Provider.Links(libraryID: library, documentID: UUID(), defaults: prefs)
        #expect(try otherLibrary.read().isEmpty)
        #expect(try otherDoc.read().isEmpty)
        prefs.set(false, forKey: Provider.enabledKey)
        #expect(throws: Problem.self) { try store.remove(link) }
        #expect(try store.read() == [link])
        prefs.set(true, forKey: Provider.enabledKey)
        #expect(try store.remove(link).isEmpty)
        #expect(try store.read().isEmpty)
    }

    @Test func localLinksBounded() throws {
        let suite = "PaperIsleTests.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: Provider.enabledKey)
        let store = Provider.Links(libraryID: library, documentID: document, defaults: prefs)
        for index in 0..<Provider.maxLinks {
            _ = try store.add("omnifocus:///task/abc_def-\(index)")
        }
        #expect(throws: Problem.self) { try store.add(sample) }
        #expect(try store.read().count == Provider.maxLinks)
    }
}
