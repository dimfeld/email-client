import Foundation
import Testing
@testable import EmailCheckCore

@Test func remoteImageRulesMatchOnlyTheSenderOrExactDomain() {
    #expect(RemoteImageRules.address("Jane <Jane@News.Example.com>") == "jane@news.example.com")
    #expect(RemoteImageRules.allows("Jane <Jane@News.Example.com>", rules: ["address:jane@news.example.com"]))
    #expect(RemoteImageRules.allows("Jane <Jane@News.Example.com>", rules: ["domain:news.example.com"]))
    #expect(!RemoteImageRules.allows("Jane <Jane@News.Example.com>", rules: ["domain:example.com"]))
    #expect(!RemoteImageRules.allows("unknown", rules: ["domain:example.com"]))
    #expect(RemoteImageRules.hasRemoteImages("<div style=\"background:url(https://example.com/a)\">"))
}

@Test func htmlDocumentBlocksRemoteContentAndResolvesExactInlineIds() {
    let html = "<img src='cid:logo'><img src='cid:logo2'><img src='https://example.com/a'>"
    let blocked = EmailHTML.document(html, allowRemote: false, inline: ["logo": "data:image/png;base64,AA=="])
    #expect(blocked.contains("img-src data:;"))
    #expect(blocked.contains("src='data:image/png;base64,AA=='"))
    #expect(blocked.contains("src='cid:logo2'"))
    #expect(blocked.contains("default-src 'none'"))
    let allowed = EmailHTML.document(html, allowRemote: true, inline: [:])
    #expect(allowed.contains("img-src data: https: http:"))
}
