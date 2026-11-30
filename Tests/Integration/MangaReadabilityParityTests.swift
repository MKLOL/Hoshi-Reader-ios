import XCTest
import WebKit
import SwiftUI
@testable import Hoshi_Reader

nonisolated final class MangaReadabilityParityTests: XCTestCase {
    private var page: MokuroPage {
        MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
                   textBoxes: [MokuroTextBox(left: 60, top: 120, width: 160, height: 60,
                                           fontSize: 19, vertical: false, lines: ["こんにちは。"], originalFontSize: 8)])
    }
    private func config(enlarge: Bool = true, copy: Bool = false, furigana: Bool = true,
                        amount: Int = 50, threshold: Int = 30,
                        viewport: CGSize = CGSize(width: 320, height: 640), selectionScript: String = "") -> MangaPageRenderConfig {
        MangaPageRenderConfig(backgroundCssColor: "#000", scanNonJapaneseText: false,
            viewportCssWidth: Int(viewport.width), viewportCssHeight: Int(viewport.height), singleTapLookup: false,
            useNotoSansJpFont: false, showActionButtons: true, selectionScript: selectionScript,
            showCopyButton: copy, enlargeSmallText: enlarge, textEnlargementAmount: amount,
            smallTextThreshold: threshold, showFurigana: furigana)
    }

    @MainActor func testCopyOnlyPageOmitsTranslateEvenAfterAnEnabledPageWasCached() async {
        var settings = config(copy: true)
        let cache = MangaPageRenderCache()
        let enabled = await cache.htmlFor(page: page, config: settings)
        XCTAssertTrue(enabled.contains(#"<button class="ocr-action-btn ocr-ai-btn""#))
        settings.showTranslationButton = false
        let copyOnly = await cache.htmlFor(page: page, config: settings)
        XCTAssertFalse(copyOnly.contains(#"<button class="ocr-action-btn ocr-ai-btn""#))
        XCTAssertTrue(copyOnly.contains(#"<button class="ocr-action-btn ocr-copy-btn""#))
        XCTAssertFalse(copyOnly.contains(#"<body class="translate-only""#))
    }

    @MainActor func testSmallTextPreferenceDefaultsOnAndPersistsIndependentlyOfCardSettings() {
        let defaults = UserDefaults.standard, key = "mangaEnlargeSmallText"
        let saved = defaults.object(forKey: key)
        let savedCompound = defaults.object(forKey: "mangaTextEnlargement.ios")
        defer {
            ReaderPreferencesStore.shared.reset()
            if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) }
            if let savedCompound { defaults.set(savedCompound, forKey: "mangaTextEnlargement.ios") } else { defaults.removeObject(forKey: "mangaTextEnlargement.ios") }
        }
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: "mangaTextEnlargement.ios")
        ReaderPreferencesStore.shared.reset()
        let preferences = UserConfig()
        XCTAssertTrue(preferences.mangaEnlargeSmallText)
        let dictionary = preferences.dictionaryCard, translation = preferences.translationCard
        preferences.mangaEnlargeSmallText = false
        XCTAssertFalse(UserConfig().mangaEnlargeSmallText)
        XCTAssertEqual(preferences.dictionaryCard, dictionary)
        XCTAssertEqual(preferences.translationCard, translation)
    }

    @MainActor func testCachedPageUsesAndroidImageRelativeSizeAndOriginalSizeWhenEnlargementIsDisabled() async throws {
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let measurement = """
        (() => {
          const box = document.querySelector('.ocr-box');
          const before = parseFloat(getComputedStyle(box).fontSize);
          box.classList.add('revealed');
          return [before, parseFloat(getComputedStyle(box).fontSize)];
        })()
        """
        try await load(await cache.htmlFor(page: page, config: config()), in: browser)
        let bigValue = try await browser.web.evaluateJavaScript(measurement)
        let big = try XCTUnwrap(bigValue as? [Double])
        try await load(await cache.htmlFor(page: page, config: config(enlarge: false)), in: browser)
        let exactValue = try await browser.web.evaluateJavaScript(measurement)
        let exact = try XCTUnwrap(exactValue as? [Double])
        XCTAssertEqual(big[1], big[0], accuracy: 0.01)
        XCTAssertGreaterThan(big[1], exact[1])
        XCTAssertEqual(big[0], 19, accuracy: 0.1)
        XCTAssertEqual(exact[1], exact[0], accuracy: 0.01)
        XCTAssertEqual(exact[0], 8, accuracy: 0.1)
        // Returning to the original preference can reuse its cached page without changing behavior.
        try await load(await cache.htmlFor(page: page, config: config()), in: browser)
        let repeatedValue = try await browser.web.evaluateJavaScript(measurement)
        let repeated = try XCTUnwrap(repeatedValue as? [Double])
        XCTAssertEqual(repeated[1], big[1], accuracy: 0.1)
    }

    func testMokuroSourceGlyphSizesAndBoostMatchAndroidWithoutGeometryDependentScaling() throws {
        let sourceSizes = [8, 18, 30, 45, 0]
        let blocks: [[String: Any]] = sourceSizes.enumerated().map { index, size in
            ["box": [10, 20, 200 + index * 70, 500], "font_size": size,
             "vertical": index % 2 == 0, "lines": [String(repeating: "学校", count: index + 1)],
             "lines_coords": [[[0, 0], [100, 0], [100, 100], [0, 100]]]]
        }
        let data = try JSONSerialization.data(withJSONObject: ["pages": [[
            "img_path": "fixture.png", "img_width": 1400, "img_height": 2100, "blocks": blocks
        ]]])
        let book = try XCTUnwrap(JSONDecoder().decode(RawMokuro.self, from: data).toMokuroBook(fallbackTitle: "Fixture"))
        let boxes = try XCTUnwrap(book.pages.first).textBoxes
        XCTAssertEqual(boxes.map(\.fontSize), [19, 24, 30, 45, 15])
        XCTAssertEqual(boxes.map(\.originalFontSize), [8, 18, 30, 45, 1])
        XCTAssertEqual(boxes.map { $0.revealFontSize(enlargeSmallText: false) }, [8, 18, 30, 45, 1])
        XCTAssertEqual(boxes.map { $0.revealFontSize(enlargeSmallText: true) }, [19, 24, 30, 45, 15])
        let encoded = try JSONEncoder().encode(boxes[0])
        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        older.removeValue(forKey: "originalFontSize")
        let oldBox = try JSONDecoder().decode(MokuroTextBox.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertEqual(oldBox.originalFontSize, oldBox.fontSize)
    }

    func testRepeatedGlyphSizesAcrossPagesKeepTheirSourceBlockIndexes() throws {
        let data = Data("""
            {"pages":[
              {"img_path":"first.jpg","blocks":[
                {"box":[0,0,20,20],"font_size":8.9},
                {"box":[0,0,20,20],"font_size":18},
                {"box":[0,0,20,20],"font_size":30}
              ]},
              {"img_path":"second.jpg","blocks":[
                {"box":[0,0],"font_size":12},
                {"box":[0,0,20,20],"font_size":30},
                {"box":[0,0,20,20],"font_size":8},
                {"box":[0,0,20,20],"font_size":18}
              ]}
            ]}
            """.utf8)
        let book = try XCTUnwrap(JSONDecoder().decode(RawMokuro.self, from: data).toMokuroBook(fallbackTitle: "Fixture"))
        XCTAssertEqual(book.pages[0].textBoxes.map(\.fontSize), [19, 24, 30])
        XCTAssertEqual(book.pages[1].textBoxes.map(\.fontSize), [30, 19, 24])
        XCTAssertEqual(book.pages[1].textBoxes.map(\.originalFontSize), [30, 8, 18])
        XCTAssertEqual(book.pages[1].textBoxes.map(\.blockIndex), [1, 2, 3])
    }

    func testEveryEnlargementSettingPreservesSourceSizeOrder() {
        let configuration = MangaTextEnlargement.configuration
        let originals = Array(1...120)
        for threshold in configuration.threshold.min...configuration.threshold.max {
            for amount in configuration.amount.min...configuration.amount.max {
                let settings = MangaTextEnlargement(amount: amount, threshold: threshold)
                let output = settings.fontSizes(originals: originals)
                XCTAssertEqual(output.count, originals.count)
                guard zip(output, output.dropFirst()).allSatisfy({ $0 <= $1 }) else {
                    return XCTFail("Size order changed at amount \(amount), cutoff \(threshold)")
                }
                for (original, result) in zip(originals, output) {
                    if original < threshold && !(original...threshold).contains(result) ||
                        original >= threshold && result != original {
                        return XCTFail("Invalid size \(result) for source \(original), amount \(amount), cutoff \(threshold)")
                    }
                }
            }
        }
    }

    func testPresetAndSliderValuesKeepTheAndroidBaseline() {
        let configuration = MangaTextEnlargement.configuration
        XCTAssertEqual(configuration.amount.sliderRange, 0...100)
        XCTAssertEqual(configuration.amount.step, 5)
        XCTAssertEqual(configuration.threshold.sliderRange, 10...60)
        XCTAssertEqual(configuration.threshold.step, 1)
        XCTAssertEqual(configuration.presets.map(\.id), ["subtle", "balanced", "strong"])
        XCTAssertEqual(configuration.presets.map(\.amount), [25, 50, 75])
        XCTAssertEqual(configuration.presets.map(\.threshold), [24, 30, 40])
        let originals = [12, 20, 30, 40, 12]
        XCTAssertEqual(configuration.presets.map {
            MangaTextEnlargement(amount: $0.amount, threshold: $0.threshold).fontSizes(originals: originals)
        }, [[15, 21, 30, 40, 15], [21, 25, 30, 40, 21], [33, 35, 37, 40, 33]])
    }

    func testCorruptedStoredSizesClampToAndroidLimitsAndPreserveBatchOrder() {
        let originals = [Int.min, -10, 0, 1, 6, 50, Int.max]
        XCTAssertEqual(MangaTextEnlargement(amount: .max, threshold: .min).fontSizes(originals: originals),
                       [10, 10, 10, 10, 10, 50, .max])
        XCTAssertEqual(MangaTextEnlargement(enabled: false, amount: .max, threshold: .max).fontSizes(originals: originals),
                       [1, 1, 1, 1, 6, 50, .max])
        XCTAssertTrue(MangaTextEnlargement().fontSizes(originals: []).isEmpty)
    }

    @MainActor func testPagePreviewRevealsEveryBubbleWithoutLookupAndKeepsOriginalComparison() async throws {
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        var preview = config(amount: 75, threshold: 40)
        preview.textSizePreview = true
        try await load(await cache.htmlFor(page: page, config: preview), in: browser)
        let result = try await browser.web.evaluateJavaScript("""
            (() => { const boxes = [...document.querySelectorAll('.ocr-box')];
              return [boxes.every(b => b.classList.contains('revealed')), parseFloat(getComputedStyle(boxes[0]).fontSize)]; })()
            """)
        let values = try XCTUnwrap(result as? [NSNumber])
        XCTAssertTrue(values[0].boolValue)
        XCTAssertEqual(values[1].doubleValue, 32, accuracy: 0.1)
        preview.enlargeSmallText = false
        try await load(await cache.htmlFor(page: page, config: preview), in: browser)
        let original = try await browser.web.evaluateJavaScript("parseFloat(getComputedStyle(document.querySelector('.ocr-box')).fontSize)")
        XCTAssertEqual(try XCTUnwrap(original as? Double), 8, accuracy: 0.1)
    }

    @MainActor func testPreviewAndReaderUseIdenticalPageAndGlyphGeometryIncludingSpreads() async throws {
        let cache = MangaPageRenderCache()
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 250, top: 3, width: 65, height: 185,
                fontSize: 21, vertical: true, lines: ["学校で本を読む。"], originalFontSize: 12),
                MokuroTextBox(left: 30, top: 250, width: 190, height: 70,
                    fontSize: 40, vertical: false, lines: ["大きな文字"], blockIndex: 1, originalFontSize: 40)])
        let facingPage = MokuroPage(index: 1, imagePath: "facing.png", imageWidth: 400, imageHeight: 600,
            textBoxes: page.textBoxes)
        let measurement = """
            (() => {
              const rect = e => { const r = e.getBoundingClientRect(); return [r.x,r.y,r.width,r.height]; };
              const boxes = [...document.querySelectorAll('.ocr-box')];
              if (!boxes.every(box => box.classList.contains('revealed'))) return 'unrevealed boxes';
              if (!boxes[0].querySelector('rt') || boxes[0].dataset.furiganaFitted !== '1') return 'unfitted ruby';
              return [innerWidth,innerHeight,
                ...[...document.querySelectorAll('.frame')].flatMap(rect),
                ...boxes.flatMap(e => [parseFloat(getComputedStyle(e).fontSize),...rect(e),...rect(e.querySelector('p'))])];
            })()
            """
        for viewport in [CGSize(width: 744, height: 1133), CGSize(width: 1133, height: 744)] {
            let browser = try MangaTestBrowser(viewport: viewport)
            defer { browser.close() }
            let left: MokuroPage? = viewport.width > viewport.height ? facingPage : nil
            let readerConfig = config(amount: 75, threshold: 40, viewport: viewport)
            try await load(await cache.htmlFor(page: page, leftPage: left, config: readerConfig), in: browser)
            _ = try await browser.web.evaluateJavaScript("""
                document.querySelectorAll('.ocr-box').forEach(box => {
                  window.hoshiManga.prepareReveal(box);
                  box.classList.add('revealed');
                  window.hoshiManga.tryWrapFallback(box);
                  window.hoshiManga.fitFurigana(box);
                });
                """)
            let normalValue = try await browser.web.evaluateJavaScript(measurement)
            let normal = try XCTUnwrap(normalValue as? [Double])
            var preview = readerConfig
            preview.textSizePreview = true
            try await load(await cache.htmlFor(page: page, leftPage: left, config: preview), in: browser)
            let actualValue = try await browser.web.evaluateJavaScript(measurement)
            let actual = try XCTUnwrap(actualValue as? [Double])
            XCTAssertEqual(actual, normal, "Preview must use the reader's exact image and OCR geometry")
        }
    }

    @MainActor func testPreviewAndReaderRestoreZoomAndPanAfterReloadAndRecovery() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let controller = MangaWebViewController()
        let imageRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: imageRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: imageRoot) }
        let pixel = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try pixel.write(to: imageRoot.appendingPathComponent(page.imagePath))
        controller.bookRootForScheme = imageRoot
        var ready: XCTestExpectation?
        window.rootViewController = UIHostingController(rootView:
            MangaReaderWebView(controller: controller, backgroundColor: .black,
                onNavigate: { _ in }, onTextSelected: { _, _ in }, onTapOutside: {},
                onAskAi: { _, _ in }, onCopy: { _ in }, onPageReady: { _ in ready?.fulfill() },
                pageTurnEnabled: false)
                .ignoresSafeArea())
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        let cache = MangaPageRenderCache()
        let normalConfig = config(viewport: window.bounds.size)
        var previewConfig = normalConfig
        previewConfig.textSizePreview = true
        let normal = await cache.htmlFor(page: page, config: normalConfig)
        let preview = await cache.htmlFor(page: page, config: previewConfig)
        let zoomed = MangaViewportState(zoomScale: 1.7, offsetX: 95, offsetY: 175)
        let previewReady = expectation(description: "Retried preview reaches ready")
        ready = previewReady
        let superseded = controller.load(html: preview, allowedImagePaths: [page.imagePath],
            preservingViewport: zoomed, textSizePreview: true)
        controller.reissueCurrentPage()
        XCTAssertGreaterThan(controller.loadToken, superseded)
        await fulfillment(of: [previewReady], timeout: 10)
        XCTAssertTrue(controller.isCurrentPageReady)
        let actual = try XCTUnwrap(controller.viewportForReload())
        XCTAssertEqual(actual.zoomScale, zoomed.zoomScale, accuracy: 0.01)
        XCTAssertEqual(actual.offsetX, zoomed.offsetX, accuracy: 1)
        XCTAssertEqual(actual.offsetY, zoomed.offsetY, accuracy: 1)

        let readerReady = expectation(description: "Updated reader page reaches ready")
        ready = readerReady
        controller.load(html: normal, allowedImagePaths: [page.imagePath], preservingViewport: actual)
        await fulfillment(of: [readerReady], timeout: 10)
        XCTAssertTrue(controller.isCurrentPageReady)
        let updated = try XCTUnwrap(controller.viewportForReload())
        XCTAssertEqual(updated.zoomScale, zoomed.zoomScale, accuracy: 0.01)
        XCTAssertEqual(updated.offsetX, zoomed.offsetX, accuracy: 1)
        XCTAssertEqual(updated.offsetY, zoomed.offsetY, accuracy: 1)

        let fittedReady = expectation(description: "A fresh reader page still starts fitted")
        ready = fittedReady
        controller.load(html: normal, allowedImagePaths: [page.imagePath])
        await fulfillment(of: [fittedReady], timeout: 10)
        let fitted = try XCTUnwrap(controller.viewportForReload())
        XCTAssertEqual(fitted.zoomScale, 1, accuracy: 0.01)
        XCTAssertEqual(fitted.offsetX, 0, accuracy: 1)
        XCTAssertEqual(fitted.offsetY, 0, accuracy: 1)
    }

    func testAdjustableEnlargementUsesTheSameCurveAsThePreview() {
        XCTAssertEqual([12, 20, 30, 40].map { MangaTextEnlargement().fontSize(original: $0) }, [21, 25, 30, 40])
        XCTAssertEqual([12, 20, 30, 40].map { MangaTextEnlargement(amount: 75, threshold: 40).fontSize(original: $0) }, [33, 35, 37, 40])
        XCTAssertEqual(MangaTextEnlargement(enabled: false, amount: 100, threshold: 60).fontSize(original: 8), 8)
        XCTAssertEqual(MangaTextEnlargement(amount: 0, threshold: 60).fontSize(original: 8), 8)
        XCTAssertEqual(MangaTextEnlargement(amount: 100, threshold: 40).fontSize(original: 8), 40)
        XCTAssertEqual(MangaTextEnlargement(amount: 100, threshold: 40).fontSize(original: 45), 45)
        XCTAssertEqual(MangaTextEnlargement(amount: 58, threshold: 51).fontSize(original: 1), 30)
    }

    @MainActor func testRenderCacheUsesAmountAndThresholdWithoutReimportingManga() async throws {
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        for (amount, threshold, expected) in [(50, 30, 19), (100, 40, 40), (0, 40, 8), (50, 30, 19)] {
            try await load(await cache.htmlFor(page: page, config: config(amount: amount, threshold: threshold)), in: browser)
            let value = try await browser.web.evaluateJavaScript("""
                (() => { const box = document.querySelector('.ocr-box');
                  box.classList.add('revealed'); window.hoshiManga.tryWrapFallback(box);
                  return parseFloat(getComputedStyle(box).fontSize); })()
                """)
            XCTAssertEqual(try XCTUnwrap(value as? Double), Double(expected), accuracy: 0.1)
        }
    }

    func testUnusedLineCoordinatesDoNotAffectParsedBook() throws {
        let block: [String: Any] = [
            "box": [10, 20, 110, 420], "font_size": 18.125,
            "vertical": true, "lines": ["学校で本を読む。"]
        ]
        func parse(coordinates: Any?) throws -> MokuroBook {
            var source = block
            source["lines_coords"] = coordinates
            let data = try JSONSerialization.data(withJSONObject: ["pages": [[
                "img_path": "fixture.png", "img_width": 1400,
                "img_height": 2100, "blocks": [source]
            ]]])
            return try XCTUnwrap(JSONDecoder().decode(RawMokuro.self, from: data)
                .toMokuroBook(fallbackTitle: "Fixture"))
        }
        let expected = try parse(coordinates: nil)
        XCTAssertEqual(try parse(coordinates: NSNull()), expected)
        XCTAssertEqual(try parse(coordinates: "malformed coordinates"), expected)
        let quadrilateral = [[10.125, 20.75], [110.125, 20.75], [110.125, 420.75], [10.125, 420.75]]
        XCTAssertEqual(try parse(coordinates: Array(repeating: quadrilateral, count: 4_096)), expected)
        XCTAssertEqual(expected.pages[0].textBoxes[0].fontSize, 24)
        XCTAssertEqual(expected.pages[0].textBoxes[0].originalFontSize, 18)
    }

    @MainActor func testIPadOCRLookupKeepsImageRelativeFontAndTranslationButtonStableWithRuby() async throws {
        let text = "学校で本を読む。"
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 1400, imageHeight: 2100,
            textBoxes: [MokuroTextBox(left: 450, top: 700, width: 110, height: 500,
                fontSize: 19, vertical: true, lines: [text], blockIndex: 3, originalFontSize: 8)])
        let cache = MangaPageRenderCache()
        for viewport in [CGSize(width: 744, height: 1133), CGSize(width: 1133, height: 744)] {
            let browser = try MangaTestBrowser(viewport: viewport)
            defer { browser.close() }
            for enlarge in [true, false] {
                for copy in [true, false] {
                    try await load(await cache.htmlFor(page: page,
                        config: config(enlarge: enlarge, copy: copy, viewport: viewport)), in: browser)
                    let value = try await browser.web.evaluateJavaScript("""
                    (() => {
                      const box = document.querySelector('.ocr-box'), manga = window.hoshiManga;
                      let lookups = 0;
                      window.hoshiSelection = {clearSelection() {}, selectText() {lookups++; return '学校';}};
                      const fontBefore = parseFloat(getComputedStyle(box).fontSize);
                      function tapBox() { const r = box.getBoundingClientRect(); return manga.handleTap(r.left+r.width/2, r.top+r.height/2, 16); }
                      function snapshot() {
                        const actions = document.querySelector('.ocr-actions');
                        const r = actions.querySelector('.ocr-ai-btn').getBoundingClientRect();
                        return {x:r.x,y:r.y,width:r.width,height:r.height,placement:actions.dataset.placement,
                          font:parseFloat(getComputedStyle(box).fontSize), visible:actions.classList.contains('is-visible')};
                      }
                      const firstResult = tapBox(), first = snapshot();
                      const lookupResult = tapBox(), second = snapshot();
                      const thirdResult = tapBox(), third = snapshot();
                      const actions = document.querySelector('.ocr-actions');
                      return {fontBefore,firstResult,lookupResult,thirdResult,first,second,third,lookups,
                        hasRuby:box.querySelectorAll('rt').length > 0,source:manga.bubbleText(box),
                        actionText:actions.dataset.bubbleText,block:actions.dataset.blockId};
                    })()
                    """)
                    let fields = try XCTUnwrap(value as? [String: Any])
                    XCTAssertEqual(fields["firstResult"] as? String, "__revealed__")
                    XCTAssertEqual(fields["lookupResult"] as? String, "学校")
                    XCTAssertEqual(fields["thirdResult"] as? String, "学校")
                    XCTAssertEqual(fields["lookups"] as? Int, 2)
                    XCTAssertEqual(fields["hasRuby"] as? Bool, true)
                    XCTAssertEqual(fields["source"] as? String, text)
                    XCTAssertEqual(fields["actionText"] as? String, text)
                    XCTAssertEqual(fields["block"] as? String, "p0b3")
                    let expectedFont = Double(enlarge ? 19 : 8) * min(Double(viewport.width) / 1400, Double(viewport.height) / 2100)
                    XCTAssertEqual(try XCTUnwrap(fields["fontBefore"] as? Double), expectedFont, accuracy: 0.03)
                    let first = try XCTUnwrap(fields["first"] as? [String: Any])
                    XCTAssertEqual(first["visible"] as? Bool, true)
                    XCTAssertEqual(try XCTUnwrap(first["font"] as? Double), expectedFont, accuracy: 0.03)
                    XCTAssertGreaterThan(try XCTUnwrap(first["width"] as? Double), 25)
                    for key in ["second", "third"] {
                        let repeated = try XCTUnwrap(fields[key] as? [String: Any])
                        XCTAssertEqual(repeated["visible"] as? Bool, true)
                        XCTAssertEqual(repeated["placement"] as? String, first["placement"] as? String)
                        for metric in ["x", "y", "width", "height", "font"] {
                            XCTAssertEqual(try XCTUnwrap(repeated[metric] as? Double), try XCTUnwrap(first[metric] as? Double), accuracy: 0.01)
                        }
                    }
                }
            }
        }
    }

    @MainActor func testHorizontalRubyWrapRestoresOriginalFontAndReopensWithStableActions() async throws {
        let viewport = CGSize(width: 744, height: 1133)
        let text = String(repeating: "学校で本を読みます。", count: 2)
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 744, imageHeight: 1133,
            textBoxes: [MokuroTextBox(left: 300, top: 100, width: 80, height: 800,
                fontSize: 19, vertical: false, lines: [text], blockIndex: 5, originalFontSize: 8)])
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        let cache = MangaPageRenderCache()
        try await load(await cache.htmlFor(page: page, config: config(viewport: viewport)), in: browser)
        let value = try await browser.web.evaluateJavaScript("""
        (() => {
          const box = document.querySelector('.ocr-box'), manga = window.hoshiManga;
          let lookups = 0;
          window.hoshiSelection = {clearSelection() {}, selectText() {lookups++; return '学校';}};
          const originalStyle = box.style.cssText, originalFont = box.style.fontSize;
          const fontBefore = parseFloat(getComputedStyle(box).fontSize);
          function tapBox() {
            const r = box.getBoundingClientRect();
            return manga.handleTap(r.left+r.width/2, r.top+r.height/2, 16);
          }
          function snapshot() {
            const actions = document.querySelector('.ocr-actions');
            const r = actions.querySelector('.ocr-ai-btn').getBoundingClientRect();
            return {x:r.x,y:r.y,width:r.width,height:r.height,placement:actions.dataset.placement,
              visible:actions.classList.contains('is-visible'),font:parseFloat(getComputedStyle(box).fontSize),
              wrap:box.classList.contains('wrap'),source:manga.bubbleText(box),
              actionText:actions.dataset.bubbleText,block:actions.dataset.blockId};
          }
          const revealResult = tapBox(), first = snapshot();
          const lookupResult = tapBox(), second = snapshot();
          manga.clearRevealed();
          const reset = {style:box.style.cssText,font:box.style.fontSize,
            computedFont:parseFloat(getComputedStyle(box).fontSize),wrap:box.classList.contains('wrap'),
            visible:document.querySelector('.ocr-actions').classList.contains('is-visible'),
            hasOriginalFont:'wrapOriginalFontSize' in box.dataset};
          const reopenResult = tapBox(), reopened = snapshot();
          const reopenedLookupResult = tapBox(), reopenedLookup = snapshot();
          return {fontBefore,originalFont,originalStyle,revealResult,lookupResult,reopenResult,
            reopenedLookupResult,lookups,hasRuby:box.querySelectorAll('rt').length > 0,
            first,second,reset,reopened,reopenedLookup};
        })()
        """)
        let fields = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual(fields["hasRuby"] as? Bool, true)
        XCTAssertEqual(fields["revealResult"] as? String, "__revealed__")
        XCTAssertEqual(fields["reopenResult"] as? String, "__revealed__")
        XCTAssertEqual(fields["lookupResult"] as? String, "学校")
        XCTAssertEqual(fields["reopenedLookupResult"] as? String, "学校")
        XCTAssertEqual(fields["lookups"] as? Int, 2)
        let first = try XCTUnwrap(fields["first"] as? [String: Any])
        let originalFont = try XCTUnwrap(fields["originalFont"] as? String)
        XCTAssertTrue(originalFont.hasSuffix("cqw"))
        XCTAssertEqual(first["wrap"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(first["font"] as? Double),
            try XCTUnwrap(fields["fontBefore"] as? Double), accuracy: 0.01)
        let reset = try XCTUnwrap(fields["reset"] as? [String: Any])
        XCTAssertEqual(reset["font"] as? String, originalFont)
        XCTAssertEqual(reset["style"] as? String, fields["originalStyle"] as? String)
        XCTAssertEqual(try XCTUnwrap(reset["computedFont"] as? Double),
            try XCTUnwrap(fields["fontBefore"] as? Double), accuracy: 0.01)
        XCTAssertEqual(reset["wrap"] as? Bool, false)
        XCTAssertEqual(reset["visible"] as? Bool, false)
        XCTAssertEqual(reset["hasOriginalFont"] as? Bool, false)
        for key in ["first", "second", "reopened", "reopenedLookup"] {
            let snapshot = try XCTUnwrap(fields[key] as? [String: Any])
            XCTAssertEqual(snapshot["visible"] as? Bool, true)
            XCTAssertEqual(snapshot["wrap"] as? Bool, true)
            XCTAssertEqual(snapshot["source"] as? String, text)
            XCTAssertEqual(snapshot["actionText"] as? String, text)
            XCTAssertEqual(snapshot["block"] as? String, "p0b5")
            XCTAssertEqual(snapshot["placement"] as? String, first["placement"] as? String)
            for metric in ["x", "y", "width", "height", "font"] {
                XCTAssertEqual(try XCTUnwrap(snapshot[metric] as? Double),
                    try XCTUnwrap(first[metric] as? Double), accuracy: 0.01)
            }
        }
    }

    @MainActor func testMangaLookupUsesRoomierSideAndActionsUseTheOtherSide() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let cache = MangaPageRenderCache()
        try await load(await cache.htmlFor(page: page, config: config(copy: true, furigana: false)), in: browser)
        let result = try await browser.web.evaluateJavaScript("""
        (() => {
          const manga = window.hoshiManga;
          const box = document.querySelector('.ocr-box');
          const row = document.querySelector('.ocr-actions');
          const hostFrame = () => manga.hostRectFromViewportRect(row.getBoundingClientRect());
          const same = (a,b) => ['x','y','width','height'].every(key => a[key] === b[key]);
          box.style.cssText = 'left:85px;top:200px;width:48px;height:52px;font-size:14px';
          box.querySelector('p').textContent = '猫';
          box.classList.add('revealed');
          const snapshots = [];
          for (const vertical of [false, true]) {
            box.classList.toggle('vertical', vertical);
            for (const left of [85, 197]) {
              box.style.left = left + 'px';
              manga.placeActions(box);
              const bubble = manga.lookupBubbleRect(box);
              const dictionaryOnRight = manga.lookupOpensOnRight(bubble);
              const home = hostFrame();
              const buttonsTappable = ['.ocr-ai-btn', '.ocr-copy-btn'].every(selector => {
                const button = row.querySelector(selector).getBoundingClientRect();
                return document.elementFromPoint(button.x + button.width/2, button.y + button.height/2)?.closest(selector);
              });
              manga.placeActions(box);
              snapshots.push({
                visible: row.classList.contains('is-visible'),
                opposite: dictionaryOnRight ? home.x + home.width <= bubble.x : home.x >= bubble.x + bubble.width,
                correctSide: dictionaryOnRight === (left === 85),
                steady: same(home, hostFrame()),
                buttonsTappable
              });
            }
          }
          return snapshots;
        })()
        """)
        let checks = try XCTUnwrap(result as? [[String: Bool]])
        XCTAssertEqual(checks.count, 4)
        for snapshot in checks {
            XCTAssertEqual(snapshot.count, 5)
            for (name, passed) in snapshot { XCTAssertTrue(passed, name) }
        }
    }

    @MainActor func testSoloTranslateHasThirtyPercentMoreAreaAndKeepsClearOfRevealedText() async throws {
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let measurement = """
        (() => {
          const box = document.querySelector('.ocr-box');
          box.classList.add('revealed');
          window.hoshiManga.tryWrapFallback(box);
          window.hoshiManga.placeActions(box);
          const action = document.querySelector('.ocr-ai-btn').getBoundingClientRect();
          const copy = getComputedStyle(document.querySelector('.ocr-copy-btn')).display;
          const text = window.hoshiManga.renderedTextRects(box);
          const overlap = text.some(r => Math.min(r.right, action.right) > Math.max(r.left, action.left) &&
                                        Math.min(r.bottom, action.bottom) > Math.max(r.top, action.top));
          return { width: action.width, height: action.height, copyHidden: copy === 'none', overlap };
        })()
        """
        try await load(await cache.htmlFor(page: page, config: config(copy: true)), in: browser)
        let pairValue = try await browser.web.evaluateJavaScript(measurement)
        let pair = try XCTUnwrap(pairValue as? [String: Any])
        try await load(await cache.htmlFor(page: page, config: config()), in: browser)
        let oneValue = try await browser.web.evaluateJavaScript(measurement)
        let one = try XCTUnwrap(oneValue as? [String: Any])
        let pairedArea = try XCTUnwrap(pair["width"] as? Double) * XCTUnwrap(pair["height"] as? Double)
        let soloArea = try XCTUnwrap(one["width"] as? Double) * XCTUnwrap(one["height"] as? Double)
        XCTAssertEqual(soloArea / pairedArea, 1.14 * 1.14, accuracy: 0.015)
        XCTAssertEqual(pair["copyHidden"] as? Bool, false)
        XCTAssertEqual(one["copyHidden"] as? Bool, true)
        XCTAssertEqual(one["overlap"] as? Bool, false)
    }

    @MainActor func testMangaReadingPreferencesPersistWithSafeDefaults() {
        let defaults = UserDefaults.standard
        let keys = ["mangaShowFurigana", "disablePageTurnAnimation"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            ReaderPreferencesStore.shared.reset()
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        keys.forEach { defaults.removeObject(forKey: $0) }
        ReaderPreferencesStore.shared.reset()
        let settings = UserConfig()
        XCTAssertTrue(settings.mangaShowFurigana)
        XCTAssertFalse(settings.disablePageTurnAnimation)
        settings.mangaShowFurigana = false
        settings.disablePageTurnAnimation = true
        XCTAssertFalse(UserConfig().mangaShowFurigana)
        XCTAssertTrue(UserConfig().disablePageTurnAnimation)
    }

    @MainActor func testGeneratedRubyPreservesCanonicalOCRAndCachedPreferenceChanges() async throws {
        let text = "😀学校に行きます。\n本を読む。"
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 60, top: 120, width: 160, height: 100,
                fontSize: 16, vertical: false, lines: text.components(separatedBy: "\n"))])
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let probe = """
        (() => {
          const box = document.querySelector('.ocr-box'), manga = window.hoshiManga;
          manga.prepareReveal(box); box.classList.add('revealed'); manga.fitFurigana(box); manga.placeActions(box);
          const clone = box.querySelector('p').cloneNode(true);
          clone.querySelectorAll('rt, rp').forEach(node => node.remove());
          return { source:manga.bubbleText(box), base:clone.textContent,
            action:document.querySelector('.ocr-actions').dataset.bubbleText,
            readings:Array.from(box.querySelectorAll('rt')).map(rt => rt.textContent),
            bases:Array.from(box.querySelectorAll('ruby span')).map(base => base.textContent) };
        })()
        """
        for enabled in [true, false, true] {
            try await load(await cache.htmlFor(page: page, config: config(enlarge: false, copy: true, furigana: enabled)), in: browser)
            let result = try await browser.web.evaluateJavaScript(probe)
            let fields = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(fields["source"] as? String, text)
            XCTAssertEqual(fields["base"] as? String, text)
            XCTAssertEqual(fields["action"] as? String, text)
            let readings = try XCTUnwrap(fields["readings"] as? [String])
            XCTAssertEqual(readings.contains("がっこう"), enabled)
            XCTAssertEqual((fields["bases"] as? [String])?.contains("学校"), enabled)
            if !enabled { XCTAssertTrue(readings.isEmpty) }
        }
    }

    @MainActor func testLongRubyBubbleScrollsWithoutShrinkingAndReopensAtBeginning() async throws {
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 280, top: 600, width: 30, height: 30,
                fontSize: 24, vertical: true, lines: [String(repeating: "学校に行く。", count: 180)])])
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        try await load(await cache.htmlFor(page: page, config: config(enlarge: false)), in: browser)
        let result = try await browser.web.evaluateJavaScript("""
        (() => {
          const box = document.querySelector('.ocr-box'), p = box.querySelector('p'), manga = window.hoshiManga;
          const originalRect = box.getBoundingClientRect(), font = parseFloat(getComputedStyle(box).fontSize);
          manga.prepareReveal(box); box.classList.add('revealed'); manga.fitFurigana(box);
          const scrolling = box.classList.contains('furigana-scroll');
          const rect = box.getBoundingClientRect(), fittedFont = parseFloat(getComputedStyle(box).fontSize);
          p.scrollLeft = -100; p.scrollTop = 100;
          manga.clearRevealed();
          const reset = box.getBoundingClientRect();
          const restored = ['left','top','width','height'].every(key => Math.abs(reset[key] - originalRect[key]) < 0.01);
          manga.prepareReveal(box); box.classList.add('revealed'); manga.fitFurigana(box);
          return {scrolling, restored, font, fittedFont, left:rect.left, top:rect.top,
            right:rect.right, bottom:rect.bottom, scrollLeft:p.scrollLeft, scrollTop:p.scrollTop};
        })()
        """)
        let fields = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(fields["scrolling"] as? Bool, true)
        XCTAssertEqual(fields["restored"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(fields["font"] as? Double), try XCTUnwrap(fields["fittedFont"] as? Double), accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(fields["left"] as? Double), 0)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(fields["top"] as? Double), 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(fields["right"] as? Double), 320)
        XCTAssertLessThanOrEqual(try XCTUnwrap(fields["bottom"] as? Double), 640)
        XCTAssertEqual(fields["scrollLeft"] as? Double, 0)
        XCTAssertEqual(fields["scrollTop"] as? Double, 0)
    }

    @MainActor func testMangaWordHighlightSurvivesRubyParagraphScrolling() async throws {
        let viewport = CGSize(width: 744, height: 1133)
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 744, imageHeight: 1133,
            textBoxes: [MokuroTextBox(left: 600, top: 700, width: 70, height: 70,
                fontSize: 24, vertical: true, lines: [String(repeating: "学校に行く。", count: 180)])])
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        let cache = MangaPageRenderCache()
        try await load(await cache.htmlFor(page: page,
            config: config(enlarge: false, viewport: viewport, selectionScript: script)), in: browser)

        let marked = try await browser.web.callAsyncJavaScript("""
        const box = document.querySelector('.ocr-box'), p = box.querySelector('p'), manga = window.hoshiManga;
        manga.prepareReveal(box);
        box.classList.add('revealed');
        manga.fitFurigana(box);
        const base = p.querySelector('ruby span').firstChild;
        const selected = manga.selectBaseHit({node: base, offset: 0}, 16);
        window.hoshiSelection.highlightSelection(2);
        function highlighted() {
          const highlights = CSS.highlights.get('hoshi-selection');
          return Array.from(highlights || [], range => range.toString()).join('');
        }
        function highlightFollowsGlyphs() {
          const marks = [...p.querySelectorAll('.manga-word-highlight span')];
          const ranges = [...(CSS.highlights.get('hoshi-selection') ?? [])];
          const glyphs = ranges.flatMap(range => [...range.getClientRects()]);
          return marks.length > 0 && marks.length === glyphs.length && marks.every((mark, i) => {
            const r = mark.getBoundingClientRect();
            return ['left', 'top', 'width', 'height'].every(key => Math.abs(r[key] - glyphs[i][key]) < 1);
          });
        }
        const beforeScroll = highlighted(), alignedBefore = highlightFollowsGlyphs();
        const scrolled = new Promise(resolve => {
          const timeout = setTimeout(() => resolve(false), 1000);
          p.addEventListener('scroll', () => { clearTimeout(timeout); resolve(true); }, {once: true});
        });
        p.scrollLeft = -100;
        p.scrollTop = 100;
        const moved = await scrolled;
        const afterScroll = highlighted(), alignedAfter = highlightFollowsGlyphs();
        manga.clearRevealed();
        return { selected, moved, beforeScroll, afterScroll, alignedBefore, alignedAfter,
          afterDismissal: highlighted(), visibleMarksAfterDismissal: p.querySelectorAll('.manga-word-highlight span').length };
        """, contentWorld: .page)
        let result = try XCTUnwrap(marked as? [String: Any])
        XCTAssertTrue((result["selected"] as? String)?.hasPrefix("学校") ?? false)
        XCTAssertEqual(result["moved"] as? Bool, true)
        XCTAssertEqual(result["beforeScroll"] as? String, "学校")
        XCTAssertEqual(result["afterScroll"] as? String, "学校")
        XCTAssertEqual(result["alignedBefore"] as? Bool, true)
        XCTAssertEqual(result["alignedAfter"] as? Bool, true)
        XCTAssertEqual(result["afterDismissal"] as? String, "")
        XCTAssertEqual(result["visibleMarksAfterDismissal"] as? Int, 0)
    }

    @MainActor func testOldLookupCannotPaintOrClearNewWord() async throws {
        let viewport = CGSize(width: 500, height: 500)
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        try await load(await MangaPageRenderCache().htmlFor(page: page,
            config: config(viewport: viewport, selectionScript: script)), in: browser)

        let value = try await browser.web.callAsyncJavaScript("""
        const p = document.querySelector('.ocr-box p'), manga = window.hoshiManga;
        p.textContent = '猫。学校。';
        p.closest('.ocr-box').classList.add('revealed');
        const selection = window.hoshiSelection;
        const tap = offset => manga.selectBaseHit({node:p.firstChild, offset}, 16);
        const first = tap(0), firstId = selection.selection.id;
        const second = tap(2), secondId = selection.selection.id;
        const marked = selection.highlightSelection(2, secondId);
        const oldMarked = selection.highlightSelection(1, firstId);
        selection.clearSelection(firstId);
        const text = [...CSS.highlights.get('hoshi-selection')].map(range => range.toString()).join('');
        selection.clearSelection(secondId);
        return {first, second, marked, oldMarked, text, cleared: CSS.highlights.get('hoshi-selection').size === 0};
        """, contentWorld: .page)
        let fields = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual(fields["first"] as? String, "猫")
        XCTAssertEqual(fields["second"] as? String, "学校")
        XCTAssertEqual(fields["marked"] as? Bool, true)
        XCTAssertEqual(fields["oldMarked"] as? Bool, false)
        XCTAssertEqual(fields["text"] as? String, "学校")
        XCTAssertEqual(fields["cleared"] as? Bool, true)
    }

    @MainActor func testTappingVisibleRubyScrollsItsClippedBaseIntoView() async throws {
        let viewport = CGSize(width: 500, height: 500)
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        try await load(await MangaPageRenderCache().htmlFor(page: page,
            config: config(viewport: viewport, selectionScript: script)), in: browser)

        let value = try await browser.web.callAsyncJavaScript("""
        const frame = document.querySelector('.frame'), box = document.querySelector('.ocr-box');
        Object.assign(frame.style, {width:'500px', height:'500px'});
        box.className = 'ocr-box vertical revealed has-furigana furigana-scroll';
        box.style.cssText = 'left:150px;top:100px;width:80px;height:180px;font-size:24px';
        const p = box.querySelector('p'), manga = window.hoshiManga;
        p.innerHTML = Array(40).fill('<ruby><span>学校</span><rt>がっこう</rt></ruby>だ').join(String.fromCharCode(10));
        const clip = p.getBoundingClientRect();
        const overlaps = (a, b) => a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top;
        const ranges = document.createRange();
        const annotations = [...p.querySelectorAll('rt')];
        for (let offset = 0; offset < 80; offset++) {
          p.scrollLeft = -offset;
          for (const rt of annotations) {
            const annotation = rt.getBoundingClientRect();
            if (!overlaps(annotation, clip)) continue;
            const base = rt.previousElementSibling.firstChild;
            ranges.selectNodeContents(base);
            if (overlaps(ranges.getBoundingClientRect(), clip)) continue;
            const x = Math.max(clip.left + 0.1, Math.min(clip.right - 0.1, (annotation.left + annotation.right) / 2));
            const y = Math.max(clip.top + 0.1, Math.min(clip.bottom - 0.1, (annotation.top + annotation.bottom) / 2));
            const hit = manga.annotationBaseHit(box, x, y);
            if (hit?.node !== base) continue;
            const selected = manga.handleTap(x, y, 16);
            window.hoshiSelection.highlightSelection(2);
            const marked = [...(CSS.highlights.get('hoshi-selection') ?? [])];
            return {selected, word: marked.map(range => range.toString()).join(''),
              glyphVisible: marked.some(range => [...range.getClientRects()].some(rect => overlaps(rect, clip)))};
          }
        }
        return {selected: null, word: null, glyphVisible: false};
        """, contentWorld: .page)
        let fields = try XCTUnwrap(value as? [String: Any])
        XCTAssertTrue((fields["selected"] as? String)?.hasPrefix("学校") == true, String(describing: fields))
        XCTAssertEqual(fields["word"] as? String, "学校")
        XCTAssertEqual(fields["glyphVisible"] as? Bool, true)
    }

    @MainActor func testMangaLookupTracksBubbleAndDocumentAcrossAsyncPaintAndViewportChanges() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let controller = MangaWebViewController()
        let ready = expectation(description: "Initial page ready")
        var onReady: (() -> Void)? = { ready.fulfill() }
        var resumeLookup: CheckedContinuation<Void, Never>?
        let lookupPending = expectation(description: "First dictionary lookup is pending")
        var onLookupEnd: ((Bool) -> Void)?
        var onDismiss: (() -> Void)?
        let host = UIHostingController(rootView: MangaReaderWebView(controller: controller, backgroundColor: .black,
            onNavigate: { _ in }, onTextSelected: { selection, highlight in
                let cat = selection.text == "猫"
                if cat {
                    await withCheckedContinuation { continuation in
                        resumeLookup = continuation
                        lookupPending.fulfill()
                    }
                }
                let marked = await highlight(cat ? 1 : 2)
                onLookupEnd?(marked)
            }, onTapOutside: {}, onAskAi: { _, _ in }, onCopy: { _ in },
            onPageReady: { _ in onReady?() }, pageTurnEnabled: false,
            onLookupDismissed: { onDismiss?() }).ignoresSafeArea())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            resumeLookup?.resume()
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let fixture = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 500, imageHeight: 780,
            textBoxes: [
                MokuroTextBox(left: 100, top: 140, width: 140, height: 80, fontSize: 34, vertical: false, lines: ["猫"]),
                MokuroTextBox(left: 200, top: 300, width: 140, height: 80, fontSize: 34, vertical: false, lines: ["学校"])
            ])
        let html = await MangaPageRenderCache().htmlFor(page: fixture,
            config: config(furigana: false, viewport: window.bounds.size, selectionScript: script))
        controller.load(html: html, allowedImagePaths: [])
        await fulfillment(of: [ready], timeout: 10)
        onReady = nil

        func findWebView(_ view: UIView) -> WKWebView? {
            (view as? WKWebView) ?? view.subviews.lazy.compactMap(findWebView).first
        }
        let web = try XCTUnwrap(findWebView(host.view))
        func tap(_ index: Int) async throws -> String? {
            try await web.callAsyncJavaScript("""
            const p = document.querySelectorAll('.ocr-box p')[index];
            const range = document.createRange();
            range.setStart(p.firstChild, 0);
            range.setEnd(p.firstChild, 1);
            const r = range.getBoundingClientRect();
            return window.hoshiManga.handleTap(r.left + r.width / 2, r.top + r.height / 2, 16);
            """, arguments: ["index": index], contentWorld: .page) as? String
        }
        func markedWord() async throws -> String? {
            try await web.evaluateJavaScript("""
            [...(CSS.highlights.get('hoshi-selection') ?? [])].map(range => range.toString()).join('')
            """) as? String
        }

        let catRevealed = try await tap(0)
        let catTapped = try await tap(0)
        XCTAssertEqual(catRevealed, "__revealed__")
        XCTAssertEqual(catTapped, "猫")
        await fulfillment(of: [lookupPending], timeout: 5)
        let invalidated = expectation(description: "Changing bubbles dismisses the pending lookup")
        onDismiss = { invalidated.fulfill() }
        let schoolRevealed = try await tap(1)
        XCTAssertEqual(schoolRevealed, "__revealed__")
        await fulfillment(of: [invalidated], timeout: 5)
        onDismiss = { XCTFail("Unexpected lookup dismissal") }
        let oldLookupFinished = expectation(description: "Old lookup cannot present")
        onLookupEnd = { painted in
            XCTAssertFalse(painted)
            oldLookupFinished.fulfill()
        }
        try XCTUnwrap(resumeLookup).resume()
        resumeLookup = nil
        await fulfillment(of: [oldLookupFinished], timeout: 5)

        let newLookupFinished = expectation(description: "New lookup presents only after highlighting")
        onLookupEnd = { painted in
            XCTAssertTrue(painted)
            newLookupFinished.fulfill()
        }
        let schoolTapped = try await tap(1)
        XCTAssertEqual(schoolTapped, "学校")
        await fulfillment(of: [newLookupFinished], timeout: 5)
        controller.restoreViewport(MangaViewportState(zoomScale: 1.4, offsetX: 12, offsetY: 30))
        XCTAssertGreaterThan(try XCTUnwrap(controller.captureViewport()).zoomScale, 1.2)
        let afterLayout = try await markedWord()
        XCTAssertEqual(afterLayout, "学校", "An unrelated viewport adjustment must keep the highlighted word")

        let reloaded = expectation(description: "Replacement page ready")
        let closedOnReload = expectation(description: "Replacing the document dismisses its lookup")
        onReady = { reloaded.fulfill() }
        onDismiss = { closedOnReload.fulfill() }
        controller.reissueCurrentPage()
        controller.reissueCurrentPage()
        await fulfillment(of: [closedOnReload, reloaded], timeout: 10)
        let afterReload = try await markedWord()
        XCTAssertEqual(afterReload, "")
    }

    func testImageLoaderRejectsAnObsoleteBooksNamespace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("page.png"))
        let previous = MangaImageLoader(), current = MangaImageLoader()
        await previous.configure(root: root, declaredPaths: ["page.png"])
        await current.configure(root: root, declaredPaths: ["page.png"])
        let obsoleteSource = await previous.source(relativePath: "page.png")
        let obsoleteURL = try XCTUnwrap(obsoleteSource.flatMap { URL(string: $0.url) })
        do {
            _ = try await current.image(for: obsoleteURL, allowedPaths: ["page.png"])
            XCTFail("an old document must not request bytes from the new book through an identical relative path")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .noPermissionsToReadFile)
        }
        let source = await current.source(relativePath: "page.png")
        let url = try XCTUnwrap(source.flatMap { URL(string: $0.url) })
        let bytes = try await current.image(for: url, allowedPaths: ["page.png"])
        XCTAssertEqual(bytes, Data([1, 2, 3]))
    }

    func testHTMLCacheRevalidatesReplacedImageVersions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("fixture.png")
        try Data([1, 2, 3]).write(to: file)
        let loader = MangaImageLoader()
        await loader.configure(root: root, declaredPaths: ["fixture.png"])
        let cache = MangaPageRenderCache(imageLoader: loader)
        let first = await cache.htmlFor(page: page, config: config())
        try Data([4, 5]).write(to: file)
        let replaced = await cache.htmlFor(page: page, config: config())
        XCTAssertNotEqual(first, replaced)
        let repeated = await cache.htmlFor(page: page, config: config())
        XCTAssertEqual(replaced, repeated)
    }

    @MainActor private func load(_ html: String, in browser: MangaTestBrowser) async throws {
        let finished = expectation(description: "Manga document loaded")
        browser.finished = finished
        browser.failure = nil
        browser.loaded = false
        browser.web.loadHTMLString(html, baseURL: URL(string: MangaPageHtml.baseURLString))
        await fulfillment(of: [finished], timeout: 15)
        if let error = browser.failure { throw error }
        guard browser.loaded else { throw URLError(.timedOut) }
    }
}

/// WebKit suspends detached views. Host one live view and serve the same custom scheme as the
/// reader so neither document navigation nor the image fixture relies on an unhandled URL.
@MainActor private final class MangaTestBrowser: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let web: WKWebView
    private let window: UIWindow
    private weak var previous: UIWindow?
    var finished: XCTestExpectation?
    var failure: Error?
    var loaded = false

    init(viewport: CGSize) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first(where: \.isKeyWindow)
        window = UIWindow(windowScene: scene)
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.setURLSchemeHandler(MangaTestImageScheme(), forURLScheme: MangaImageScheme.scheme)
        web = WKWebView(frame: CGRect(origin: .zero, size: viewport), configuration: config)
        super.init()
        web.scrollView.contentInsetAdjustmentBehavior = .never
        config.userContentController.add(self, name: "hoshiManga")
        config.userContentController.add(self, name: "textSelected")
        web.navigationDelegate = self
        let host = UIViewController()
        host.view.addSubview(web)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
    }

    func close() {
        web.stopLoading()
        web.navigationDelegate = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: "hoshiManga")
        web.configuration.userContentController.removeScriptMessageHandler(forName: "textSelected")
        web.removeFromSuperview()
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKeyAndVisible()
    }
    private func finish() { finished?.fulfill(); finished = nil }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true; finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failure = error; finish()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failure = error; finish()
    }
}

@MainActor private final class MangaTestImageScheme: NSObject, WKURLSchemeHandler {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, url.lastPathComponent == "fixture.png" else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        urlSchemeTask.didReceive(URLResponse(url: url, mimeType: "image/png", expectedContentLength: png.count, textEncodingName: nil))
        urlSchemeTask.didReceive(png)
        urlSchemeTask.didFinish()
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}
