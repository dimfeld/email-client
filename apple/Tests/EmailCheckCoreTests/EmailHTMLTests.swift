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

@Test func darkModeInvertsLightEmailTextAndBackgroundTogether() {
    let html = """
        <p style="color:#222">Styled text</p>
        <picture><source media="(prefers-color-scheme: dark)" srcset="dark.png"><img src="light.png"></picture>
        """
    let dark = EmailHTML.document(html, allowRemote: false, inline: [:], darkMode: true)
    #expect(dark.contains("color-scheme:light"))
    #expect(dark.contains("body{filter:invert(0.9)"))
    #expect(dark.contains("filter:invert(1)"))
    #expect(dark.contains("media=\"(min-width: 0px)\""))
    #expect(dark.contains("style=\"color:#222\""))

    let light = EmailHTML.document(html, allowRemote: false, inline: [:], darkMode: false)
    #expect(!light.contains("filter:invert"))
    #expect(light.contains("media=\"(max-width: 0px) and (min-width: 1px)\""))
}

@Test func darkModeUsesSenderStylesWhenAvailable() {
    let html = "<style>@media (prefers-color-scheme: dark){body{color:white}}</style>"
    let document = EmailHTML.document(html, allowRemote: false, inline: [:], darkMode: true)
    #expect(document.contains("color-scheme:dark"))
    #expect(document.contains("@media (min-width: 0px){body{color:white}}"))
    #expect(!document.contains("filter:invert"))
}
@Test func readerModeAddsMobileReflowStylesAndKeepsImageRestrictions() {
    let html = "<p style='font-size:9px'>Small text</p>"
    let reader = EmailHTML.document(html, allowRemote: false, inline: [:], readerMode: true)
    let original = EmailHTML.document(html, allowRemote: false, inline: [:])
    #expect(reader.contains("width=device-width"))
    #expect(reader.contains("line-height:1.4!important"))
    #expect(reader.contains("img-src data:;"))
    #expect(reader.contains(html))
    #expect(original.contains("width=device-width"))
}

@Test func htmlDocumentReplacesTheSenderViewport() {
    let html = """
        <head><META content="width=600" NAME='viewport'><meta name=viewport content="width=700"/></head>
        <meta name="author" content="Jane"><p>Text</p>
        """
    for readerMode in [false, true] {
        let document = EmailHTML.document(html, allowRemote: false, inline: [:], readerMode: readerMode)
        #expect(!document.contains("width=600"))
        #expect(!document.contains("width=700"))
        #expect(document.components(separatedBy: "width=device-width").count == 2)
        #expect(document.contains("<meta name=\"author\" content=\"Jane\">"))
    }
}
