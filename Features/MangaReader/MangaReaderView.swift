//
//  MangaReaderView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  The mokuro manga reader screen. Ported from Android `features/mangareader/
//  MangaReaderScreen.kt`, adapted to SwiftUI + WKWebView. Owns the current page index and the
//  parsed MokuroBook, hosts the OCR-overlay WebView, the reader chrome (title, page X/Y, back,
//  focus toggle, go-to-page dialog, statistics sheet), RTL paging with a directional page-turn
//  slide (the outgoing page snapshot slides off while the new page slides in), debounced
//  bookmark persistence, manga reading statistics, the shared dictionary PopupView (the same one
//  the EPUB reader uses), and the screenshot-crop overlay.
//
//  Phase 2 seams (wired by the orchestrator):
//   - `onAskAi`: invoked with a bubble's OCR text when the sparkles button is tapped.
//   - `onTranslateCrop`: invoked with an `AiChatImage` PNG when a screenshot crop is confirmed.
//

import Foundation
import SwiftUI

struct MangaReaderView: View {
    @Environment(\.dismissReader) private var dismissReader
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(UserConfig.self) private var userConfig

    let metadata: BookMetadata
    /// Phase 2: hand the bubble's OCR text to the AI controller (sparkles button).
    var onAskAi: ((String) -> Void)?
    /// Phase 2: hand a screenshot crop PNG to the AI controller (translate selection).
    var onTranslateCrop: ((AiChatImage) -> Void)?

    @State private var model: MangaReaderViewModel
    @State private var controller: MangaWebViewController
    /// Drives the ChatGPT popup (bubble translate + screenshot translate). Used when the host
    /// doesn't override `onAskAi`/`onTranslateCrop`.
    @State private var aiController = MangaAiController()
    @State private var focusMode = false
    @State private var showGoToPageDialog = false
    @State private var screenshotCropMode = false
    @State private var showMangaSettings = false
    @State private var showTextPreview = false
    @State private var showStatisticsSheet = false
    @State private var goToPageText = ""
    @FocusState private var goToPageFieldFocused: Bool
    @State private var pageOpacity: Double = 1
    @State private var topBarBottom: CGFloat = 0
    @State private var uiTestSelectionProbe = "none"
    @State private var uiTestCropProbe = "none"
    @State private var uiTestActionProbe = "actions=pending"
    @State private var uiTestCopyProbe = "copy=none"
    @State private var initialRenderPage: Int?
    @State private var initialRenderSize: CGSize = .zero

    // MARK: Directional page-turn slide
    //
    // On a page change the outgoing page is snapshotted and slid off-screen in the swipe
    // direction while the WebView — already reloading to the new page underneath — slides in from
    // the opposite edge. Mirrors Android `MangaReaderScreen`'s filmstrip slide (a forward turn in
    // a right-to-left manga slides the outgoing page off to the *right*; backward to the left).
    //
    /// The frozen outgoing page, drawn on top of the reloading WebView. Non-nil only mid-slide.
    @State private var slideSnapshot: UIImage?
    /// Which way the outgoing page leaves. `forward` → off to the right (RTL), `backward` → left.
    @State private var slideDirection: NavigationDirection = .forward
    /// 0 = slide just started (snapshot centred, WebView fully off the opposite edge); 1 = settled
    /// (WebView centred, snapshot fully off-screen). Read by the offset modifiers each frame.
    @State private var slideProgress: CGFloat = 0
    /// The page index whose `onPageReady` should kick off the slide — the incoming page must finish
    /// its first draw before the slide starts, or the artwork would visibly resize mid-slide.
    @State private var pendingSlideIndex: Int?
    /// The exact WebView load token that must finish before the pending slide can start.
    @State private var pendingSlideLoadToken: Int?
    /// Bumped per page change so a stale snapshot task for a superseded turn is discarded.
    @State private var slideGeneration = 0
    /// Safety net for a page that never reports `onPageReady` (e.g. an image that fails to load):
    /// after a short timeout it restores opacity and clears any pending slide so the page can't get
    /// stuck invisible / held off-screen. Cancelled the moment the page reports ready.
    @State private var pageReadyTimeoutTask: Task<Void, Never>?

    init(
        metadata: BookMetadata,
        onAskAi: ((String) -> Void)? = nil,
        onTranslateCrop: ((AiChatImage) -> Void)? = nil
    ) {
        self.metadata = metadata
        self.onAskAi = onAskAi
        self.onTranslateCrop = onTranslateCrop
        let model = MangaReaderViewModel(metadata: metadata)
        let controller = MangaWebViewController()
        controller.startupTrace = model.startupTrace
        _model = State(initialValue: model)
        _controller = State(initialValue: controller)
    }

    private var textPreviewSource: MangaTextPreviewSource? {
        guard let book = model.book, let root = model.bookRoot else { return nil }
        return MangaTextPreviewSource(book: book, root: root, pageIndex: model.pageIndex,
            twoPageEnabled: model.twoPageEnabled, viewport: controller.viewportForReload())
    }

    private let backgroundColor: Color = .black

    private var pageIndicator: String {
        guard model.pageCount > 0 else { return "" }
        if model.twoPageActive {
            // Show the spread's page range, e.g. "5–6 / 201" (or a lone page at the end).
            let start = MangaReaderViewModel.spreadStart(model.pageIndex)
            let right = start + 1
            if right < model.pageCount {
                return "\(start + 1)–\(right + 1) / \(model.pageCount)"
            }
            return "\(start + 1) / \(model.pageCount)"
        }
        return "\(model.pageIndex + 1) / \(model.pageCount)"
    }

    /// Read once: the environment cannot change, and the view's body asks on every pass.
    private static let uiTestingRequested = ProcessInfo.processInfo.environment["HOSHI_UI_TESTING"] == "1"
    private var uiTestingEnabled: Bool { Self.uiTestingRequested }

    private var uiTestingAiStubEnabled: Bool {
#if DEBUG
        uiTestingEnabled && ProcessInfo.processInfo.environment["HOSHI_UI_TESTING_AI_STUB"] == "1"
#else
        false
#endif
    }

    private var firstImageProbeLabel: String {
        controller.firstImagePaintedMilliseconds.map {
            "first_image_ms=\(Int($0.rounded()));load_token=\(controller.loadToken);painted_pages=\(controller.firstImagePaintedPages.map(String.init).joined(separator: ","));painted_token=\(controller.decodedPageToken);decoded_pages=\(controller.decodedPageIndices.map(String.init).joined(separator: ","))"
        } ?? "first_image=pending"
    }

    private var viewportProbe: some View {
        Text("page=\(model.pageIndex + 1);\(controller.uiTestViewportProbeLabel())")
            .font(.system(size: 1))
            .foregroundStyle(.clear)
            .frame(width: 1, height: 1)
            .accessibilityIdentifier("manga-viewport-probe")
    }

    private var pageNavigationEnabled: Bool {
        !screenshotCropMode && !showGoToPageDialog && !showMangaSettings &&
        !showStatisticsSheet && !showTextPreview && !aiController.isPresented
    }

    var body: some View {
        ZStack {
            backgroundColor.ignoresSafeArea()

            // Start WebKit alongside local decoding, rather than after network and model work.
            // Until the local page is ready, only the loading/error overlay is interactive.
            pageContent
                .ignoresSafeArea()
                .allowsHitTesting(model.isReady)
                .accessibilityHidden(!model.isReady)
            if let error = model.errorMessage {
                Text(error)
                    .foregroundStyle(.secondary)
                    .padding()
            } else if !model.isReady {
                ProgressView().tint(.secondary)
            }
        }
        .overlay(alignment: .top) {
            if !focusMode && !screenshotCropMode { topBar }
        }
        .overlay(alignment: .bottom) {
            if !screenshotCropMode { bottomBar }
        }
        .overlay {
            if showGoToPageDialog {
                goToPageDialog
            }
        }
        .overlay(alignment: .topLeading) {
            if uiTestingEnabled || MangaStartupTrace.isEnabled {
                VStack(spacing: 0) {
                    Text(verbatim: firstImageProbeLabel)
                        .font(.system(size: 1))
                        .foregroundStyle(.clear)
                        .frame(width: 1, height: 1)
                        .accessibilityIdentifier("manga-first-image-probe")
                        .accessibilityLabel(firstImageProbeLabel)
                    if uiTestingEnabled {
                        TimelineView(.periodic(from: .now, by: 0.25)) { _ in viewportProbe }
                    } else {
                        // Real-library startup diagnosis observes state changes without adding
                        // a periodic UI refresh to the work being measured.
                        viewportProbe
                    }
                    Text(uiTestSelectionProbe)
                        .font(.system(size: 1))
                        .foregroundStyle(.clear)
                        .frame(width: 1, height: 1)
                        .accessibilityIdentifier("manga-selection-probe")
                        .accessibilityLabel(uiTestSelectionProbe)
                    Text(uiTestCropProbe)
                        .font(.system(size: 1))
                        .foregroundStyle(.clear)
                        .frame(width: 1, height: 1)
                        .accessibilityIdentifier("manga-crop-probe")
                        .accessibilityLabel(uiTestCropProbe)
                    Text(uiTestActionProbe)
                        .font(.system(size: 1))
                        .foregroundStyle(.clear)
                        .frame(width: 1, height: 1)
                        .accessibilityIdentifier("manga-action-layout-probe")
                        .accessibilityLabel(uiTestActionProbe)
                    Text(uiTestCopyProbe)
                        .font(.system(size: 1))
                        .foregroundStyle(.clear)
                        .frame(width: 1, height: 1)
                        .accessibilityIdentifier("manga-copy-probe")
                        .accessibilityLabel(uiTestCopyProbe)
                }
            }
        }
        .sheet(isPresented: $showMangaSettings) {
            NavigationStack {
                MangaReaderSettingsView(previewSource: textPreviewSource)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showMangaSettings = false } } }
            }
            .environment(userConfig)
        }
        .fullScreenCover(isPresented: $showTextPreview) {
            MangaTextPreviewLauncher(source: textPreviewSource).environment(userConfig)
        }
        .sheet(isPresented: $showStatisticsSheet) {
            MangaStatisticsView(model: model, userConfig: userConfig)
        }
        .overlay {
            if AiChatSettingsStore.shared.showsReaderTranslationControls && aiController.isPresented {
                MangaAiPopupView(
                    controller: aiController,
                    book: metadata,
                    userConfig: userConfig,
                    coverURL: metadata.coverURL
                )
            }
        }
        .onAppear {
            HttpSyncActiveBooks.open(syncId(for: metadata))
            // Push new ChatGPT replies to the HTTP KV sync server (no-op unless sync is enabled).
            aiController.onEntryPersisted = { book, entry in
                HttpSyncManager.shared.onChatEntryPersisted(book: book, entry: entry)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .task { await model.load(controller: controller, userConfig: userConfig) }
        .onChange(of: model.pageIndex) { oldIndex, newIndex in
            if controller.hasFinishedPage { beginPageTurn(from: oldIndex, to: newIndex) }
            else { renderInitialPageIfNeeded(size: lastSize) }
        }
        .onChange(of: model.isReady) { _, ready in
            if ready { renderInitialPageIfNeeded(size: lastSize) }
        }
        .task(id: model.isReady) {
            guard model.isReady else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { break }
                model.persistStatistics()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            model.suspendStatistics()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            model.resumeStatistics()
        }
        .onDisappear {
            model.closePopups()
            model.flushPendingBookmark()
            model.suspendStatistics()
            model.usage?.close()
            model.cancelPreload() // stop warming adjacent pages once we're leaving the reader
            pageReadyTimeoutTask?.cancel()
            pageReadyTimeoutTask = nil
            aiController.dismiss() // detach the popup; the app-owned request keeps running
            Task {
                async let statistics: Void = HttpStatisticsLane.shared.refresh()
                await HttpSyncManager.shared.flushBookmarkSync()
                await statistics
                HttpSyncActiveBooks.close(syncId(for: metadata))
                HttpSyncManager.shared.syncInBackground()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readingStatisticsChanged)) { note in
            guard let changed = note.object as? URL, changed.standardizedFileURL == model.bookRoot?.standardizedFileURL,
                  note.userInfo?["origin"] as? UUID != model.statisticsOrigin else { return }
            model.reloadStatistics()
        }
        .onReceive(NotificationCenter.default.publisher(for: .httpSyncBookmarkApplied)) { note in
            guard note.userInfo?["syncId"] as? String == syncId(for: metadata) else { return }
            model.reloadAfterHttpBookmark()
        }
    }

    @State private var lastSize: CGSize = .zero

    @ViewBuilder
    private var pageContent: some View {
        GeometryReader { geometry in
            ZStack {
                readerSurface(geometry: geometry)

                        // Shared dictionary popups — identical presentation to the EPUB reader.
                        ForEach($model.popups) { $popup in
                            let popupId = popup.id
                            PopupView(
                                userConfig: userConfig,
                                isVisible: $popup.showPopup,
                                selectionData: popup.currentSelection,
                                lookupResults: popup.lookupResults,
                                dictionaryStyles: popup.dictionaryStyles,
                                screenSize: geometry.size,
                                isVertical: popup.isVertical,
                                isFullWidth: popup.isFullWidth,
                                // The reader surface is full-bleed, so keep popups out of the
                                // status-bar / home-indicator regions.
                                topInset: UIApplication.topSafeArea,
                                bottomInset: UIApplication.bottomSafeArea,
                                coverURL: metadata.coverURL,
                                documentTitle: model.title,
                                clearSelection: popup.clearSelection,
                                onTextSelected: { selection in
                                    var childSelection = selection
                                    if let side = model.popups.first?.currentSelection?.mangaLookupOnRight {
                                        childSelection.mangaBubbleRect = selection.rect
                                        childSelection.mangaLookupOnRight = side
                                    }
                                    if let index = model.popups.firstIndex(where: { $0.id == popupId }) {
                                        model.closeChildPopups(parent: index)
                                    }
                                    return await model.handleTextSelection(
                                        childSelection,
                                        maxResults: userConfig.maxResults,
                                        scanLength: userConfig.scanLength,
                                        isVertical: false,
                                        isFullWidth: false
                                    )
                                },
                                onTapOutside: {
                                    if let index = model.popups.firstIndex(where: { $0.id == popupId }) {
                                        model.closeChildPopups(parent: index)
                                    }
                                },
                                onSwipeDismiss: {
                                    guard let index = model.popups.firstIndex(where: { $0.id == popupId }),
                                          model.popups.indices.contains(index) else { return }
                                    if index == 0 {
                                        model.clearSelection(in: controller)
                                        model.closePopups()
                                    } else if model.popups.indices.contains(index - 1) {
                                        model.popups[index - 1].clearSelection.toggle()
                                        model.closeChildPopups(parent: index - 1)
                                    }
                                }
                            )
                            .zIndex(Double(100 + (model.popups.firstIndex(where: { $0.id == popupId }) ?? 0)))
                        }

                        if screenshotCropMode {
                            MangaScreenshotCropOverlay(
                                containerSize: geometry.size,
                                onCancel: { screenshotCropMode = false },
                                onConfirm: { rect in
                                    screenshotCropMode = false
                                    Task { await translateCrop(rect) }
                                }
                            )
                            .zIndex(500)
                        }
                    }
                }
    }

    @ViewBuilder
    private func readerSurface(geometry: GeometryProxy) -> some View {
        // RTL filmstrip: a forward turn (page 1 at the right) slides the outgoing page off to the
        // right and pulls the incoming WebView in from the left; backward is the reverse. The
        // outgoing snapshot and the WebView stay edge-to-edge, so there is never a gap or a flash
        // of the reloading page. While a turn is in flight (`slideSnapshot != nil`) the WebView is
        // held off-screen until its `onPageReady` starts the slide; otherwise it sits at offset 0.
        let width = geometry.size.width
        let leavingSign: CGFloat = slideDirection == .backward ? -1 : 1
        let webViewOffset = slideSnapshot == nil ? 0 : -leavingSign * width * (1 - slideProgress)
        let snapshotOffset = leavingSign * width * slideProgress

        ZStack {
            MangaReaderWebView(
                controller: controller,
                backgroundColor: UIColor(backgroundColor),
                onNavigate: { direction in
                    guard pageNavigationEnabled else { return }
                    model.navigate(direction)
                },
                onTextSelected: { selection, highlight in
                    if uiTestingEnabled {
                        uiTestSelectionProbe = uiTestProbeLabel(for: selection)
                    }
                    model.closePopups()
                    #if DEBUG
                    if uiTestingEnabled, selection.text.hasPrefix("犬"),
                       ProcessInfo.processInfo.environment["HOSHI_UI_TESTING_DELAY_DOG_LOOKUP"] == "1" {
                        try? await Task.sleep(for: .seconds(3))
                    }
                    #endif
                    _ = await model.handleTextSelection(
                        selection,
                        maxResults: userConfig.maxResults,
                        scanLength: userConfig.scanLength,
                        isVertical: false,
                        isFullWidth: userConfig.popupFullWidth,
                        highlight: highlight
                    )
                },
                onTapOutside: {
                    model.closePopups()
                    // Tapping empty artwork is also the way OUT of focus mode (the
                    // page-indicator capsule that toggles it is hidden while focused).
                    if focusMode {
                        withAnimation(.default.speed(2)) { focusMode = false }
                    }
                },
                onAskAi: { text, blockId in
                    guard AiChatSettingsStore.shared.showsReaderTranslationControls else { return }
                    model.closePopups()
                    model.usage?.record(.translated, text: text, page: model.pageIndex + 1)
                    if let onAskAi {
                        onAskAi(text)
                    } else if uiTestingAiStubEnabled {
#if DEBUG
                        aiController.resolveForUITest(bubbleText: text, book: metadata)
#else
                        aiController.ask(bubbleText: text, blockId: blockId, book: metadata)
#endif
                    } else {
                        aiController.ask(bubbleText: text, blockId: blockId, book: metadata)
                    }
                },
                onCopy: { text in
                    model.closePopups()
                    model.usage?.record(.copied, text: text, page: model.pageIndex + 1)
                    UIPasteboard.general.string = text
                    if uiTestingEnabled {
                        uiTestCopyProbe = "copy=\(text)"
                    }
                },
                onPageReady: { loadToken in onPageReady(loadToken: loadToken) },
                tappableTopInset: mangaActionTopInset(for: geometry),
                // Keep hardware keys and trackpad gestures from changing the page behind a
                // translation, history, settings, statistics, crop or page-jump presentation.
                onBubbleRevealed: { text, block in model.usage?.reveal(text: text, block: block, page: model.pageIndex + 1) },
                pageTurnEnabled: pageNavigationEnabled,
                onLookupDismissed: { model.closePopups() }
            )
            // One reused WebView (matches the Android single-WebView model).
            .offset(x: webViewOffset)
            .opacity(pageOpacity)

            if let snapshot = slideSnapshot {
                Image(uiImage: snapshot)
                    .resizable()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .offset(x: snapshotOffset)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
        // Keep the sliding pages contained to the page area so they never bleed into the chrome.
        .clipped()
        .onAppear {
            lastSize = geometry.size
            model.viewportSize = geometry.size
            model.isLandscape = geometry.size.width > geometry.size.height
            renderInitialPageIfNeeded(size: geometry.size)
        }
        .onChange(of: geometry.size) { _, newSize in
            model.closePopups()
            lastSize = newSize
            model.viewportSize = newSize
            model.isLandscape = newSize.width > newSize.height
            renderInitialPageIfNeeded(size: newSize)
        }
        .onChange(of: model.twoPageEnabled) { _, _ in
            // Flipping the spread toggle re-renders the current page (as a spread or single page).
            model.closePopups()
            model.renderCurrentPage(controller: controller, screenSize: lastSize, userConfig: userConfig)
        }
        .onChange(of: userConfig.mangaSingleTapLookup) { _, _ in
            model.closePopups()
            model.renderCurrentPage(controller: controller, screenSize: geometry.size, userConfig: userConfig)
        }
        .onChange(of: userConfig.mangaUseNotoSansJpFont) { _, _ in
            model.closePopups()
            model.renderCurrentPage(controller: controller, screenSize: geometry.size, userConfig: userConfig)
        }
        .onChange(of: userConfig.mangaScanNonJapaneseText) { _, _ in
            model.closePopups()
            model.renderCurrentPage(controller: controller, screenSize: geometry.size, userConfig: userConfig)
        }
        .onChange(of: userConfig.mangaTextEnlargement) { _, _ in
            model.closePopups()
            model.renderCurrentPage(controller: controller, screenSize: lastSize, userConfig: userConfig, preserveViewport: true)
        }
        .onChange(of: userConfig.mangaShowFurigana) { _, _ in
            model.closePopups()
            model.renderCurrentPage(controller: controller, screenSize: geometry.size, userConfig: userConfig)
        }
        .onChange(of: AiChatSettingsStore.shared.showsReaderTranslationControls) { _, available in
            if !available { aiController.dismiss(); screenshotCropMode = false }
            model.renderCurrentPage(controller: controller, screenSize: geometry.size, userConfig: userConfig)
        }
        .onChange(of: userConfig.mangaShowCopyButton) { _, _ in
            model.closePopups()
            model.renderCurrentPage(controller: controller, screenSize: lastSize, userConfig: userConfig)
        }
        .onChange(of: userConfig.mangaShowActionButtons) { _, _ in
            model.closePopups()
            model.renderCurrentPage(controller: controller, screenSize: geometry.size, userConfig: userConfig)
        }
    }

    /// Readiness, geometry and bookmark restoration can arrive in the same SwiftUI update.
    /// Coalesce that first document, but still replace it if a genuinely newer remote page
    /// arrives before WebKit finishes. A blank startup document is never a page-turn snapshot.
    private func renderInitialPageIfNeeded(size: CGSize) {
        guard model.isReady, size.width > 0, size.height > 0 else { return }
        if !controller.hasFinishedPage {
            guard initialRenderPage != model.pageIndex || initialRenderSize != size else { return }
            initialRenderPage = model.pageIndex
            initialRenderSize = size
        }
        model.renderCurrentPage(controller: controller, screenSize: size, userConfig: userConfig)
    }

    private func uiTestProbeLabel(for selection: SelectionData) -> String {
        let rect = selection.rect
        let vertical: String
        if let verticalBlock = selection.verticalBlock {
            vertical = verticalBlock ? "true" : "false"
        } else {
            vertical = "nil"
        }
        return String(
            format: "text=%@;x=%.1f;y=%.1f;width=%.1f;height=%.1f;vertical=%@;%@",
            selection.text,
            Double(rect.minX),
            Double(rect.minY),
            Double(rect.width),
            Double(rect.height),
            vertical,
            controller.uiTestViewportProbeLabel()
        )
    }

    // MARK: Page-turn slide

    /// Duration of the directional page-turn slide. Long enough to read as a page turn, not a jump.
    private let slideDuration = 0.32

    /// Starts a page turn: snapshots the outgoing page, then reloads to the new page. The slide
    /// itself only begins once the incoming page reports ready (`onPageReady`). Robust to fast
    /// repeat turns via `slideGeneration`, and to snapshot failure (falls back to an instant swap
    /// with a brief opacity dip — never a stuck state).
    private func beginPageTurn(from oldIndex: Int, to newIndex: Int) {
        model.startupTrace.mark("initial_page_change")
        model.closePopups()
        // Real page turn: this only fires on an actual page-index change (driven by
        // `onChange(of: model.pageIndex)`), so `.pageturn` autostart and the stats update happen
        // here — not in `renderCurrentPage`, which also runs on initial appear and on rotation.
        slideGeneration += 1
        let generation = slideGeneration
        let direction: NavigationDirection = newIndex >= oldIndex ? .forward : .backward

        // No laid-out size yet (first render) — just swap.
        guard controller.hasFinishedPage, !userConfig.disablePageTurnAnimation, lastSize.width > 0, lastSize.height > 0 else {
            clearSlide()
            model.renderCurrentPage(controller: controller, screenSize: lastSize, userConfig: userConfig)
            return
        }

        Task {
            // Snapshot the page *before* the reload swaps the HTML underneath.
            model.startupTrace.mark("snapshot_started")
            let snapshot = await controller.snapshotCurrentPage()
            model.startupTrace.mark("snapshot_finished")
            // A newer turn superseded this one while we were snapshotting — abandon it.
            guard generation == slideGeneration else { return }

            if let snapshot {
                slideDirection = direction
                slideProgress = 0
                slideSnapshot = snapshot
                pendingSlideIndex = newIndex
                pageOpacity = 1
                // Reload underneath the snapshot; the slide starts on this load's onPageReady.
                model.renderCurrentPage(
                    controller: controller,
                    screenSize: lastSize,
                    userConfig: userConfig,
                    onLoadToken: { token in
                        guard generation == slideGeneration, pendingSlideIndex == newIndex else { return }
                        pendingSlideLoadToken = token
                    }
                )
            } else {
                // No snapshot: instant swap with a brief opacity dip as a graceful fallback.
                clearSlide()
                withAnimation(.easeInOut(duration: 0.12)) { pageOpacity = 0 }
                model.renderCurrentPage(controller: controller, screenSize: lastSize, userConfig: userConfig)
            }
            // Guard against a page that never reports ready (failed image load, etc.): the snapshot
            // path holds the WebView off-screen until `onPageReady`, and the no-snapshot path leaves
            // `pageOpacity` at 0 — either would leave the page invisible/stuck without this timeout.
            schedulePageReadyTimeout(generation: generation)
        }
    }

    /// Backstop for a turn whose `onPageReady` never arrives: after a short delay, restore opacity
    /// and clear any pending slide so the page returns to a visible resting state. No-op if a newer
    /// turn has superseded this one (the slide generation moved on).
    private func schedulePageReadyTimeout(generation: Int) {
        pageReadyTimeoutTask?.cancel()
        pageReadyTimeoutTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return }
            guard generation == slideGeneration else { return }
            model.startupTrace.mark("page_ready_timeout")
            clearSlide()
            withAnimation(.easeInOut(duration: 0.18)) { pageOpacity = 1 }
        }
    }

    /// Invoked when the WebView finishes rendering a page. Drives the slide for a pending turn, or
    /// restores opacity for the no-snapshot fallback path.
    private func onPageReady(loadToken: Int) {
        if uiTestingEnabled {
            Task {
                uiTestActionProbe = await controller.uiTestActionLayoutProbeLabel()
            }
        }
        if let pending = pendingSlideIndex, slideSnapshot != nil {
            // The slide only starts once the page it is waiting on has actually drawn.
            guard pending == model.pageIndex else { return }
            guard let pendingLoadToken = pendingSlideLoadToken else { return }
            guard loadToken == pendingLoadToken else { return }
            // The expected page drew — the stuck-page backstop is no longer needed.
            pageReadyTimeoutTask?.cancel()
            pageReadyTimeoutTask = nil
            pendingSlideIndex = nil
            pendingSlideLoadToken = nil
            let generation = slideGeneration
            // Animate the WebView in / snapshot out, then drop the snapshot.
            withAnimation(.easeOut(duration: slideDuration)) {
                slideProgress = 1
            } completion: {
                // Only tear down if no newer turn has taken over since this slide started.
                if generation == slideGeneration { clearSlide() }
            }
        } else if slideSnapshot == nil {
            // The page drew — the stuck-page backstop is no longer needed.
            pageReadyTimeoutTask?.cancel()
            pageReadyTimeoutTask = nil
            // Fallback path (or first load): restore full opacity.
            withAnimation(.easeInOut(duration: 0.18)) { pageOpacity = 1 }
        }
        // If a snapshot is present but no pending index (slide already running), do nothing here;
        // the running slide's completion owns teardown.
    }

    /// Tears down all slide state and restores the page to a clean, centred, opaque resting state.
    private func clearSlide() {
        slideSnapshot = nil
        slideProgress = 0
        pendingSlideIndex = nil
        pendingSlideLoadToken = nil
        pageOpacity = 1
    }

    // MARK: Chrome

    private func dismissPageLookup() {
        model.closePopups()
        controller.clearWordSelection()
    }

    private var topBar: some View {
        HStack(alignment: .top) {
            Button {
                model.flushPendingBookmark()
                model.persistStatistics()
                dismissReader?()
            } label: {
                CircleButton(systemName: "chevron.left")
                    .background(Circle().fill(.black.opacity(0.28)).padding(6))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to library")
            .accessibilityIdentifier("manga-back")

            Spacer()
            // No book title in the manga top bar: with the full-bleed page it sat directly on
            // the artwork and read as clutter (user-reported).

            // Menu + (when a ChatGPT key is configured) a dedicated screenshot-translate button
            // stacked directly beneath it — matching the Android layout.
            VStack(spacing: 8) {
                if AiChatSettingsStore.shared.showsReaderTranslationControls {
                    TranslationHistoryButton(book: metadata) {
                        dismissPageLookup()
                        aiController.browseHistory()
                    }
                    .font(.title3)
                    .foregroundStyle(.white)
                    .padding(12)
                    .background(Circle().fill(.black.opacity(0.28)))
                }
                // A real Menu anchors the dropdown to this button. The old `.confirmationDialog`
                // presented detached (mid-screen / bottom), which is what looked wrong.
                Menu {
                    Button {
                        dismissPageLookup()
                        showTextPreview = true
                    } label: { Label("Preview text size", systemImage: "textformat.size") }
                    .disabled(textPreviewSource == nil)
                    .accessibilityIdentifier("manga-preview-text-size")
                    Button {
                        dismissPageLookup()
                        goToPageText = "\(model.pageIndex + 1)"
                        showGoToPageDialog = true
                    } label: { Label("Go to page", systemImage: "arrow.right.to.line") }
                    if AiChatSettingsStore.shared.showsReaderTranslationControls {
                        Button {
                            startScreenshotCrop()
                        } label: { Label("Screenshot translate", systemImage: "camera.viewfinder") }
                        Button {
                            dismissPageLookup()
                            aiController.browseHistory()
                        } label: { Label("Chat history", systemImage: "clock.arrow.circlepath") }
                    }
                    Button {
                        dismissPageLookup()
                        showStatisticsSheet = true
                    } label: { Label("Statistics", systemImage: "chart.bar") }
                    Button {
                        dismissPageLookup()
                        showMangaSettings = true
                    } label: { Label("Manga", systemImage: "gearshape") }
                    Divider()
                    Toggle(isOn: Binding(
                        get: { model.twoPageEnabled },
                        set: { model.twoPageEnabled = $0 }
                    )) {
                        Label("Two-page spread (landscape)", systemImage: "book.pages")
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(.black.opacity(0.28)))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("manga-options-menu")
                .accessibilityLabel("Manga options")

                // Quick screenshot-translate, only when a ChatGPT key is set (the crop feeds the
                // cloud translate path). Mirrors the menu's "Screenshot translate" item.
                if AiChatSettingsStore.shared.showsReaderTranslationControls {
                    CircleButton(systemName: "camera.viewfinder")
                        .background(Circle().fill(.black.opacity(0.28)).padding(6))
                        .contentShape(Circle())
                        .onTapGesture {
                            startScreenshotCrop()
                        }
                        .accessibilityIdentifier("manga-screenshot-button")
                        .accessibilityLabel("Screenshot translate")
                }
            }
        }
        // Hug the corners: the page is full-bleed, so every point of bar inset covers manga art.
        .padding(.horizontal, 6)
        .padding(.top, 0)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.frame(in: .global).maxY
        } action: { bottom in
            topBarBottom = bottom
        }
        // No full-width hit-testable background: with the full-bleed page, an (invisible)
        // bar background would swallow taps meant for bubbles under the strip. Only the
        // buttons themselves are tappable.
    }

    private func mangaActionTopInset(for geometry: GeometryProxy) -> CGFloat {
        let safeTop = geometry.safeAreaInsets.top.isFinite ? max(0, geometry.safeAreaInsets.top) : 0
        guard !focusMode, !screenshotCropMode else { return safeTop + 8 }
        // Convert the measured native chrome edge into the full-bleed WebView's coordinates.
        // History, options and the optional screenshot control all reserve their actual height.
        return max(safeTop, topBarBottom - geometry.frame(in: .global).minY) + 8
    }

    private var bottomBar: some View {
        HStack {
            Spacer()
            if !focusMode, !pageIndicator.isEmpty {
                Text(pageIndicator)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    // Focus mode is entered from the capsule only; the rest of the strip
                    // stays tap-transparent so bottom-of-page bubbles remain revealable.
                    // Exiting focus mode happens by tapping empty artwork (onTapOutside).
                    .contentShape(Capsule())
                    .onTapGesture {
                        withAnimation(.default.speed(2)) { focusMode.toggle() }
                    }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 36)
        // A small gap hugs the home indicator.
        .padding(.bottom, 6)
        .allowsHitTesting(!focusMode)
    }

    private var goToPageDialog: some View {
        ZStack {
            Color.black.opacity(0.4)
                .ignoresSafeArea()
                .onTapGesture { showGoToPageDialog = false }

            VStack(spacing: 16) {
                Text("Go to page")
                    .font(.headline)
                TextField("Page (1 - \(model.pageCount))", text: $goToPageText)
                    .accessibilityIdentifier("manga-go-to-page-field")
                    .keyboardType(.numbersAndPunctuation)
                    .submitLabel(.go)
                    .focused($goToPageFieldFocused)
                    .onSubmit(submitGoToPage)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                HStack {
                    Button("Cancel", role: .cancel) { showGoToPageDialog = false }
                    Spacer()
                    Button("Go", action: submitGoToPage)
                        .accessibilityIdentifier("manga-go-to-page-confirm")
                        .disabled(validGoToPage == nil)
                }
                .frame(width: 200)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .onAppear { goToPageFieldFocused = true }
            .onDisappear { goToPageFieldFocused = false }
        }
    }

    private var validGoToPage: Int? {
        guard let page = Int(goToPageText), page >= 1, page <= model.pageCount else { return nil }
        return page - 1
    }

    private func submitGoToPage() {
        guard let page = validGoToPage else { return }
        goToPageFieldFocused = false
        showGoToPageDialog = false
        model.goToPage(page)
    }

    // MARK: Screenshot crop

    private func startScreenshotCrop() {
        model.closePopups()
        controller.clearRevealedBubbles()
        screenshotCropMode = true
    }

    private func translateCrop(_ rect: MangaScreenshotCropRect) async {
        model.usage?.record(.screenshot, page: model.pageIndex + 1)
        controller.clearRevealedBubbles()
        guard let crop = await controller.imageCropRect(for: rect),
              let imageFile = model.imageFile(forPageIndex: crop.pageIndex) else {
            return
        }
        let png = await Task.detached(priority: .userInitiated) {
            cropMangaImageFilePng(imageFile: imageFile, crop: crop)
        }.value
        guard let png else { return }
        let image = mangaScreenshotAiImage(pngData: png)
        if uiTestingEnabled {
            uiTestCropProbe = uiTestCropProbeLabel(crop: crop, image: image)
            return
        }
        if let onTranslateCrop { onTranslateCrop(image) }
        else { aiController.translateCrop(image: image, book: metadata) }
    }

    private func uiTestCropProbeLabel(crop: MangaImageCropRect, image: AiChatImage) -> String {
        String(
            format: "mime=%@;base64=%d;left=%d;top=%d;width=%d;height=%d;page=%d;%@",
            image.mimeType,
            image.base64Data.count,
            crop.left,
            crop.top,
            crop.width,
            crop.height,
            crop.pageIndex,
            controller.uiTestViewportProbeLabel()
        )
    }
}
