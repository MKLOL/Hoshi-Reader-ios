import XCTest
import WebKit
import CoreGraphics
@testable import Sui_Manga

nonisolated final class PopupCardStyleTests: XCTestCase {
    @MainActor private func checkPopup(_ body: String) async throws {
        func asset(_ name: String, _ ext: String) throws -> String {
            let url = try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: ext))
            return try String(contentsOf: url, encoding: .utf8)
        }
        let css = PopupWebView.sharedPopup["style"]!
        let popupJs = try asset("furigana", "js") + "\n" + PopupWebView.popupJs
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 360))
        let checked = try await web.callAsyncJavaScript("""
        const style = document.createElement('style');
        style.textContent = css;
        document.head.appendChild(style);
        const script = document.createElement('script');
        script.textContent = popupJs;
        document.head.appendChild(script);
        \(body)
        return true;
        """, arguments: ["css": css, "popupJs": popupJs], in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(checked, true)
    }

    @MainActor func testFirstFrameContainsTheWordAndItsFirstDefinition() async throws {
        try await checkPopup("""
        document.body.innerHTML = '<div id="entries-container"></div>';
        window.webkit = {messageHandlers: {duplicateCheck: {postMessage: async () => false}}};
        const frames = [];
        window.requestAnimationFrame = callback => { frames.push(callback); return frames.length; };
        window.entryCount = 1;
        window.lookupEntries = [{ expression: '聞く', reading: 'きく', rules: [], frequencies: [], pitches: [],
            glossaries: [{dictionary: 'constructor', content: 'to listen'}, {dictionary: 'Second', content: 'to ask'}] }];
        window.renderPopup();
        await Promise.resolve();
        const container = document.getElementById('entries-container');
        const glossary = () => [...container.querySelectorAll('.glossary-content')].map(node => node.textContent);
        if (!container.querySelector('.expression rt') || JSON.stringify(glossary()) !== '["to listen"]')
            throw new Error('Incomplete first frame: ' + container.textContent);
        frames.splice(0).forEach(callback => callback(0));
        await Promise.resolve();
        if (JSON.stringify(glossary()) !== '["to listen","to ask"]')
            throw new Error('Second dictionary did not arrive in order: ' + container.textContent);
        """)
    }

    @MainActor func testAudioAndAnkiStayInPlaceAcrossHeadwordsAndActionStates() async throws {
        try await checkPopup("""
        let reply;
        window.audioSources = ['fixture'];
        window.webkit = {messageHandlers: {duplicateCheck: {
            postMessage: () => new Promise(resolve => { reply = resolve; }),
        }}};
        const viewport = document.createElement('div');
        viewport.style.width = '250px';
        document.body.appendChild(viewport);
        for (const fontScale of [1, 1.5]) {
            viewport.style.setProperty('--hoshi-popup-font-scale', fontScale);
            let first;
            for (const [expression, reading] of [
                ['かな', 'かな'], ['聞く', 'きく'], ['国際連合', 'こくさいれんごう'],
                ['あいうえお'.repeat(9), ''], ['W'.repeat(30), ''],
            ]) {
                const entry = {expression, reading, frequencies: [], pitches: [], rules: [], glossaries: []};
                const header = createEntryHeader(entry, 0);
                viewport.replaceChildren(header);
                const audio = header.querySelector('.audio-button'), mine = header.querySelector('.mine-button');
                const bounds = () => [audio, mine].map(button => {
                    const rect = button.getBoundingClientRect(), parent = header.getBoundingClientRect();
                    return [parent.right - rect.right, rect.top - parent.top, rect.width, rect.height];
                });
                const before = bounds();
                if (before[1][0] !== 0 || before[0][1] !== 4 || before[1][1] !== 4)
                    throw new Error('Actions outside upper right corner of ' + expression + ': ' + JSON.stringify(before));
                first ??= JSON.stringify(before);
                if (JSON.stringify(before) !== first) throw new Error('Actions moved for ' + expression);
                reply(true);
                await Promise.resolve();
                if (!mine.classList.contains('duplicate')) throw new Error('Missing duplicate fixture response');
                showAudioError(audio);
                if (JSON.stringify(bounds()) !== first) throw new Error('Action state moved buttons for ' + expression);
            }
        }
        """)
    }

    @MainActor func testMangaCardStaysOnItsSideUsingTheGlyphWhenTheBubbleIsWide() {
        let bubble = CGRect(x: 50, y: 180, width: 305, height: 80)
        let glyph = CGRect(x: 100, y: 200, width: 20, height: 22)
        let screen = CGSize(width: 390, height: 800)
        let layout = PopupLayout(selectionRect: bubble, screenSize: screen, maxWidth: 240, maxHeight: 170,
                                 isVertical: false, isFullWidth: false, mangaBubbleRect: bubble,
                                 mangaGlyphRect: glyph, mangaLookupOnRight: true)
        XCTAssertEqual(layout.frame.minX, screen.width / 2)
        XCTAssertGreaterThanOrEqual(layout.frame.width, 120)
        XCTAssertEqual(layout.frame.minY, glyph.minY)
    }

    @MainActor func testFullWidthOverridesMangaSidePlacement() {
        let bubble = CGRect(x: 120, y: 180, width: 70, height: 70)
        let screen = CGSize(width: 390, height: 800)
        let layout = PopupLayout(selectionRect: bubble, screenSize: screen, maxWidth: 240, maxHeight: 170,
                                 isVertical: false, isFullWidth: true, bottomInset: 20, mangaBubbleRect: bubble)
        XCTAssertEqual(layout.frame.width, 378)
        XCTAssertEqual(layout.frame.maxY, 774)
    }

    @MainActor func testDictionaryNearPageBottomKeepsItsHeightAboveTheSelection() {
        let bubble = CGRect(x: 30, y: 690, width: 330, height: 95)
        let screen = CGSize(width: 390, height: 800)
        for vertical in [false, true] {
            let layout = PopupLayout(selectionRect: bubble, screenSize: screen, maxWidth: 240, maxHeight: 170,
                                     isVertical: vertical, isFullWidth: false, topInset: 24, bottomInset: 10)
            XCTAssertEqual(layout.frame.height, 240, accuracy: 0.1)
            XCTAssertEqual(layout.frame.maxY, bubble.minY - 4, accuracy: 0.1)
        }
    }

    @MainActor func testUnsetControlsKeepResponsiveDefaultsAndOverridesStayInsideViewport() throws {
        let style = PopupCardStyle(fontScale: 1.5)
        XCTAssertEqual(style.size(defaults: CGSize(width: 240, height: 330), available: CGSize(width: 1032, height: 1376)), CGSize(width: 240, height: 330))
        XCTAssertNil(style.width)
        let bounded = PopupCardStyle(width: 900, height: 1500).size(defaults: .zero, available: CGSize(width: 402, height: 874), margin: 16)
        XCTAssertEqual(bounded, CGSize(width: 370, height: 842))
        XCTAssertEqual(try JSONDecoder().decode(PopupCardStyle.self, from: JSONEncoder().encode(style)), style)
    }
    @MainActor func testTranslationDefaultsStayResponsiveAcrossPhoneAndTabletViewports() {
        let phone = CGSize(width: 402, height: 874)
        let phoneDefaults = PopupCardGeometry.translationDefaults(in: phone, isPad: false)
        XCTAssertEqual(phoneDefaults.width, 520)
        XCTAssertEqual(phoneDefaults.height, phone.height * 0.78, accuracy: 0.001)
        let phoneCard = PopupCardStyle().size(defaults: phoneDefaults, available: phone, margin: 16)
        XCTAssertEqual(phoneCard.width, 370)
        XCTAssertEqual(phoneCard.height, phoneDefaults.height, accuracy: 0.001)

        let tablet = CGSize(width: 1032, height: 1376)
        let tabletDefaults = PopupCardGeometry.translationDefaults(in: tablet, isPad: true)
        XCTAssertEqual(tabletDefaults.width, 680)
        XCTAssertEqual(tabletDefaults.height, tablet.height * 0.84, accuracy: 0.001)
        let tabletCard = PopupCardStyle().size(defaults: tabletDefaults, available: tablet, margin: 36)
        XCTAssertEqual(tabletCard, tabletDefaults)
    }
    @MainActor func testTranslationCardsClampSmallWindowsAndAllowExplicitSizes() {
        // Landscape and split-view can be smaller than the responsive minimum height.
        for (viewport, isPad, margin) in [(CGSize(width: 300, height: 200), false, CGFloat(16)),
                                          (CGSize(width: 320, height: 400), true, CGFloat(36))] {
            let defaults = PopupCardGeometry.translationDefaults(in: viewport, isPad: isPad)
            let card = PopupCardStyle().size(defaults: defaults, available: viewport, margin: margin)
            XCTAssertGreaterThan(card.width, 0)
            XCTAssertGreaterThan(card.height, 0)
            XCTAssertLessThanOrEqual(card.width, viewport.width - 2 * margin)
            XCTAssertLessThanOrEqual(card.height, viewport.height - 2 * margin)
        }
        let viewport = CGSize(width: 1032, height: 1376)
        let defaults = PopupCardGeometry.translationDefaults(in: viewport, isPad: true)
        let chosen = PopupCardStyle(width: 300, height: 240).size(defaults: defaults, available: viewport, margin: 36)
        XCTAssertEqual(chosen, CGSize(width: 300, height: 240), "An explicit size overrides the responsive floor.")
        let oversized = PopupCardStyle(width: 1600, height: 2000).size(defaults: defaults, available: viewport, margin: 36)
        XCTAssertEqual(oversized, CGSize(width: 960, height: 1304))
    }
    @MainActor func testExplicitHeightOverridesLegacyFloorWithoutChangingDefaults() {
        let base = PopupLayout(selectionRect: CGRect(x: 10, y: 10, width: 40, height: 20), screenSize: CGSize(width: 1032, height: 1376), maxWidth: 240, maxHeight: 170, isVertical: false, isFullWidth: false, preferTallPopup: true)
        XCTAssertEqual(base.width, 240)
        XCTAssertEqual(base.height, 1376 * 0.32, accuracy: 0.001)
        var explicit = base
        explicit.customHeight = true
        XCTAssertEqual(explicit.height, 170)
        XCTAssertEqual(PopupCardStyle(scale: .infinity, fontScale: 99).normalized, PopupCardStyle(fontScale: 3))
    }
}
