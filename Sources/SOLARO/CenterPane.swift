// ============================================================
// CenterPane.swift
// SOLARO — center pane dispatcher (Phase 7 onwards)
// ============================================================
//
// Dispatches the right view for the current pane mode. Phase 7
// ships the Text mode (CodeEditor); Phases 8/10 add Canvas, Split,
// and Map. The shared empty-state UI lives here so each mode's
// view can stay focused.

import SwiftUI
import AppKit
import AROParser
import Yams

struct CenterPaneView: View {
    @Bindable var controller: WorkspaceController
    /// Workspace-scoped UndoManager pulled from the environment so
    /// every node-edit Apply registers an undo step. ⌘Z then walks
    /// the .aro file back through the edit history.
    @Environment(\.solaroUndoManager) private var undoManager

    var body: some View {
        // NB: we used to read `controller.openAPIDocument?.root
        // .count` here to subscribe the whole center pane to the
        // document's @Observable. That re-rendered the entire pane
        // on every YAML keystroke (the editableBinding setter
        // writes back to `document.root` whenever the parse
        // succeeds), and the rebuild kept feeding new sizes into
        // `NSHostingView.SizeConstraints` →
        // `SplitViewChildController` → invalidateLayout → render
        // again — the macOS 26 constraint-loop crash we kept
        // hitting. The canvas/openAPI subview that actually cares
        // about `root` subscribes on its own when it reads it.
        Group {
            if controller.currentFile == nil, controller.paneMode != .map {
                emptyPane("Select a file from the sidebar.")
            } else if let url = controller.currentFile, ReplFile.isNotebook(url) {
                // A notebook is a notebook in every pane mode —
                // Canvas / Split / Map have nothing to add over the
                // cells themselves.
                ReplNotebookView(notebook: controller.replNotebook(for: url))
                    .id(url.standardizedFileURL)
            } else {
                switch controller.paneMode {
                case .text:   textMode
                case .canvas: canvasMode
                case .split:  splitMode
                case .map:    mapMode
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SolaroColor.backdrop)
        // Hand the Snippets panel a way into the editor buffer
        // (#242). Same shape as `nodeEditApply` below: the panel
        // lives in the right rail and has no access to the caret,
        // so the pane that owns it publishes the insert.
        .onAppear {
            controller.insertSnippetAtCaret = { [controller = controller] snippet in
                guard let url = controller.currentFile else { return }
                CenterPaneView.insertSnippet(
                    snippet, into: url, replacingTrigger: nil,
                    controller: controller)
            }
        }
        // Run → Auto Layout Canvas menu item posts this so we can
        // wipe the saved positions in the project's layout store
        // from outside the canvas's right-click context menu.
        .onReceive(
            NotificationCenter.default.publisher(for: .solaroResetCanvasLayout)
        ) { _ in
            resetLayoutSidecar()
        }
        .task(id: FileLoadKey(url: controller.currentFile,
                              tick: controller.fileReloadTick)) {
            await loadCurrentFileIntoCache()
        }
        // "Edit Breakpoint…" sheet (#259) — opened by right-clicking a
        // gutter line. Only meaningful for a line that already carries a
        // breakpoint marker.
        .sheet(item: $editingBreakpoint) { editing in
            EditBreakpointSheet(
                line: editing.id,
                config: breakpointConfigsBinding.wrappedValue[editing.id]
                    ?? .init(),
                hasBreakpoint: breakpointsBinding.wrappedValue.contains(editing.id),
                onSave: { newConfig in
                    applyBreakpointEdit(line: editing.id, config: newConfig)
                    editingBreakpoint = nil
                },
                onCancel: { editingBreakpoint = nil }
            )
        }
    }

    /// Line currently being edited in the "Edit Breakpoint…" sheet.
    /// Wrapped so it is `Identifiable` for `.sheet(item:)`.
    private struct EditingBreakpoint: Identifiable { let id: Int }
    @State private var editingBreakpoint: EditingBreakpoint? = nil

    /// Persist an edit from the sheet: writes the per-line config and
    /// ensures the line has a breakpoint marker (editing implies the
    /// user wants one there).
    private func applyBreakpointEdit(line: Int,
                                     config: LayoutSidecar.BreakpointConfig) {
        guard let url = controller.currentFile else { return }
        var sidecar = LayoutSidecar.load(for: url)
        sidecar.breakpoints.insert(line)
        sidecar.setBreakpointConfig(config, forLine: line)
        do {
            try sidecar.save(for: url)
        } catch {
            // A failed layout save loses node positions, breakpoints and
            // the pane mode without a word (#755).
            SolaroDiagnostics.shared.report("the canvas layout", error: error)
        }
        controller.noteSidecarWritten()
        // The caller clears `editingBreakpoint` right after this, which
        // re-evaluates the pane body → the editor re-reads the config
        // binding (fresh from disk) → `updateNSView` re-stamps the
        // gutter for the changed line.
    }

    /// Composite id for the text-cache load task: reload when the
    /// active file changes OR when the AI co-pilot rewrote the same
    /// file on disk (fileReloadTick bump).
    private struct FileLoadKey: Equatable {
        let url: URL?
        let tick: Int
    }

    /// Load the current file into `fileText` when the active file
    /// changes. Subsequent reads in the view body hit `fileText`
    /// instead of round-tripping through Foundation.
    ///
    /// Both branches read off the main thread (#487). Small files
    /// arrive in one hop; large ones show their head immediately and
    /// stream the rest in batches, so the window keeps drawing and
    /// accepting input while a multi-hundred-MB file loads. The
    /// enclosing `.task(id:)` cancels this when the user switches
    /// files, and the loop checks for that between batches — an
    /// abandoned open stops reading instead of finishing in the
    /// background.
    private func loadCurrentFileIntoCache() async {
        guard let url = controller.currentFile else {
            fileText = ""
            fileTextURL = nil
            streamingProgress = nil
            return
        }
        // A notebook has no text buffer. Filling one meant the cache
        // held its JSON (or, mid-load, an empty string) under the
        // notebook's own URL — which is what any text write path then
        // put back on disk.
        guard !ReplFile.isNotebook(url) else {
            fileText = ""
            fileTextURL = nil
            streamingProgress = nil
            return
        }
        let size = StreamReader.byteSize(of: url) ?? 0

        // A cancelled streaming load re-keys this task; keep what
        // was already streamed rather than starting the read again.
        if streamingLoadCancelled {
            streamingLoadCancelled = false
            streamingProgress = nil
            return
        }

        guard size >= LargeFilePolicy.parseThreshold else {
            // Small file: one background read, no streaming ceremony.
            let text = await Task.detached(priority: .userInitiated) {
                StreamReader(url: url).readAll()
            }.value
            guard !Task.isCancelled, controller.currentFile == url else { return }
            // Publish the URL and its text TOGETHER — the URL never
            // goes live before the text it names. `cachedText(for:)`
            // keys off `fileTextURL`: pointing it at `url` while
            // `fileText` still held the *previous* file's buffer (or
            // "") handed the editor text that was not this file's, and
            // the editor mirrors its STTextView through the change
            // delegate — so that text went straight back to disk and
            // truncated the project's source files the moment a
            // project was opened or a tab was switched. Until the pair
            // lands below, `cachedText` falls through to a disk read,
            // which is the correct content for this file.
            fileText = text
            fileTextURL = url
            streamingProgress = nil
            // Mirror into the controller so the AI co-pilot's context
            // reads the live buffer for this file (see
            // WorkspaceController.liveText).
            controller.liveEditorText[url.standardizedFileURL] = text
            return
        }

        // Large file. Drop any stale mirror first: `liveEditorText`
        // is a second full copy of the buffer, and for a file this
        // size that doubles peak memory for a co-pilot context we
        // would refuse to send anyway.
        // The streaming path may only publish the URL up front when
        // this file's binding is write-blocked (`!allowsWriteBack` —
        // at or above `guardThreshold`): a partial buffer then can
        // never reach disk, and the batches below need `fileTextURL`
        // to attribute the text they append. Files between
        // `parseThreshold` and `guardThreshold` still carry a
        // writable binding, so publishing the URL while `fileText`
        // holds a partial buffer would let the editor's change
        // delegate autosave it over the file — the very truncation
        // the small-file path avoids by pairing the two. Those files
        // publish once, after the full text is in hand below;
        // `cachedText` falls through to a disk read until then,
        // which is the correct content.
        if !LargeFilePolicy.allowsWriteBack(url) {
            fileTextURL = url
        }
        controller.liveEditorText.removeValue(forKey: url.standardizedFileURL)
        fileText = ""
        streamingProgress = .init(loadedBytes: 0, totalBytes: size)

        var loadedScalars = 0
        for await batch in fileBatches(of: url) {
            guard !Task.isCancelled, controller.currentFile == url else { return }
            fileText += batch
            loadedScalars += batch.unicodeScalars.count
            streamingProgress = .init(loadedBytes: loadedScalars,
                                      totalBytes: size)
        }
        guard !Task.isCancelled, controller.currentFile == url else { return }
        fileTextURL = url
        streamingProgress = nil
    }

    /// Batches of decoded text for `url`, produced on a background
    /// task. Cancelling the consuming loop terminates the stream,
    /// which cancels the producer — the reader checks between
    /// batches and stops mid-file.
    private func fileBatches(of url: URL) -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                let reader = StreamReader(url: url)
                // The first batch is the head: small enough to
                // decode and hand over immediately, big enough to
                // fill any window several times.
                reader.streamBatches(
                    batchBytes: LargeFilePolicy.streamBatchBytes
                ) { batch in
                    continuation.yield(batch)
                    return !Task.isCancelled
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Progress of an in-flight streaming load, or nil when the file
    /// is fully present. Drives the banner over the editor.
    struct StreamingProgress: Equatable {
        let loadedBytes: Int
        let totalBytes: Int
        var fraction: Double {
            totalBytes > 0
                ? min(1, Double(loadedBytes) / Double(totalBytes))
                : 0
        }
    }
    @State private var streamingProgress: StreamingProgress? = nil

    /// Return the cached content for `url` when it matches the
    /// active file, falling back to a one-off disk read otherwise
    /// (e.g. when a closure outside the current-file flow asks
    /// for arbitrary file text — saveAndReparse's pre-write diff,
    /// the find-bar's per-file scan, …).
    ///
    /// The fallback goes through `StreamReader` rather than
    /// `String(contentsOf:)` so it doesn't hold a full `Data` copy
    /// alongside the `String`, and it refuses outright above the
    /// large-file guard — a synchronous whole-file read of a
    /// gigabyte from inside a view body is the freeze this issue is
    /// about.
    private func cachedText(for url: URL) -> String {
        if fileTextURL == url { return fileText }
        // A debounced autosave is newer than the file (#748).
        if let pending = EditorWriteQueue.shared.pendingText(for: url) {
            return pending
        }
        guard !LargeFilePolicy.isLarge(url) else { return "" }
        return StreamReader(url: url).readAll()
    }

    // MARK: - Text

    @State private var showConflictResolver: Bool = false
    @State private var showCreateFeatureSetSheet: Bool = false
    /// Debounce handle for openapi.yaml parse. The editor's
    /// binding setter fires on every keystroke; running
    /// `Yams.load` synchronously on the main thread per keystroke
    /// blocks interactivity for large specs. Coalesce ~200ms of
    /// edits into a single parse on a background task (#302).
    @State private var yamlParseTask: Task<Void, Never>? = nil

    /// Cached contents of `controller.currentFile`. The conflict
    /// banner, diff renderer, editor minimap, and the editable
    /// binding all used to read the file from disk inside the
    /// view body — multiple reads per render cycle, on every
    /// keystroke. The cache is refreshed via `.task(id:)` when the
    /// active file changes and updated inline when the binding
    /// setter / saveAndReparse mutates the file (#298).
    @State private var fileText: String = ""
    @State private var fileTextURL: URL? = nil

    /// Left-pane width in split mode. We hand-roll the splitter
    /// instead of using `HSplitView` because the legacy split-view
    /// API drives `_layoutMetricsInvalidatedForHostedView` cycles on
    /// macOS 26 even after every defense we could apply to
    /// AROCodeEditor + STTextView. An HStack with an explicit
    /// width + a draggable divider sidesteps the SplitView host
    /// machinery entirely.
    @State private var splitLeftWidth: CGFloat = 480
    @State private var splitDragStartWidth: CGFloat? = nil
    private let splitLeftMin: CGFloat = 200
    private let splitLeftMax: CGFloat = 1200

    @ViewBuilder
    private var textMode: some View {
        if let url = controller.currentFile {
            if isDiffFile(url) {
                diffView(for: url)
            } else if MarkdownFile.isMarkdown(url), !markdownRawSource {
                markdownView(for: url)
            } else {
                editorView(for: url)
            }
        }
    }

    /// Rendered markdown with a block-level inline editor (#488).
    /// The `.id(url)` rebuilds the editor's model when the active
    /// file changes — its block list and caret belong to one file.
    @ViewBuilder
    private func markdownView(for url: URL) -> some View {
        MarkdownInlineEditor(
            text: editableBinding(for: url),
            fontSize: CGFloat(editorFontSize)
        )
        .id(url.standardizedFileURL)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @AppStorage(SolaroPrefs.editorFontSize.rawValue)
    private var editorFontSize: Double = 13

    /// Per-file "show raw markdown" flag, persisted in the file's
    /// layout sidecar so the choice survives a relaunch. Toggled
    /// from the toolbar, the View menu, and ⌘⇧P.
    private var markdownRawSource: Bool {
        guard let url = controller.currentFile else { return false }
        _ = controller.markdownModeTick   // re-render on toggle
        return LayoutSidecar.load(for: url).markdownRawSource
    }

    @ViewBuilder
    private func diffView(for url: URL) -> some View {
        DiffRendererView(source: cachedText(for: url))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func editorView(for url: URL) -> some View {
        VStack(spacing: 0) {
            externalChangeBanner(for: url)
            saveFailureBanner(for: url)
            conflictBanner(for: url)
            largeFileBanner(for: url)
            editorWithGutters(for: url)
        }
        .sheet(isPresented: $showConflictResolver) {
            MergeConflictResolverSheet(
                fileURL: url,
                onComplete: { showConflictResolver = false }
            )
        }
        .sheet(isPresented: $showCreateFeatureSetSheet) {
            CreateFeatureSetSheet(
                onCancel: { showCreateFeatureSetSheet = false },
                onCreate: { draft in
                    appendNewFeatureSet(draft, to: url)
                    showCreateFeatureSetSheet = false
                }
            )
        }
    }

    /// This file changed on disk while the buffer held unsaved work
    /// (GitLab #536) — after a `git checkout`, a pull, or an edit in
    /// another editor. Autosave is suspended for the file until the
    /// user picks a side; without that the next keystroke wrote the
    /// stale buffer straight over the new checkout.
    @ViewBuilder
    private func externalChangeBanner(for url: URL) -> some View {
        if controller.isConflicted(url) {
            HStack(spacing: SolaroSpace.s) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(SolaroColor.stateWarn)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Changed on disk")
                        .font(SolaroFont.bodyBold)
                        .foregroundStyle(SolaroColor.textPrimary)
                    Text("\(url.lastPathComponent) was modified outside SOLARO and this buffer has unsaved changes. Autosave is paused until you choose.")
                        .font(SolaroFont.caption)
                        .foregroundStyle(SolaroColor.textSecondary)
                }
                Spacer(minLength: 0)
                Button("Reload") {
                    controller.resolveConflictByReloading(url)
                }
                .buttonStyle(.plain)
                .font(SolaroFont.caption)
                .foregroundStyle(SolaroColor.accent)
                Button("Keep mine") {
                    controller.resolveConflictByKeepingBuffer(url)
                }
                .buttonStyle(.plain)
                .font(SolaroFont.caption)
                .foregroundStyle(SolaroColor.accent)
            }
            .padding(.horizontal, SolaroSpace.m)
            .padding(.vertical, SolaroSpace.s)
            .background(SolaroColor.stateWarn.opacity(0.16))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(SolaroColor.divider)
                    .frame(height: 1)
            }
        }
    }

    /// Standing autosave failure for this file (GitLab #532). The
    /// editor's save model is per-keystroke autosave, so there is no
    /// dirty dot and no ⌘S to retry with — without this the user has
    /// no signal at all that the file on disk stopped tracking the
    /// buffer. Deliberately a banner and not an alert: autosave
    /// retries on every keystroke, and a modal per keystroke would be
    /// unusable. Every retry that lands takes the banner down.
    @ViewBuilder
    private func saveFailureBanner(for url: URL) -> some View {
        if let failure = controller.saveState.failure(for: url) {
            HStack(spacing: SolaroSpace.s) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(SolaroColor.stateError)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not saved to disk")
                        .font(SolaroFont.bodyBold)
                        .foregroundStyle(SolaroColor.textPrimary)
                    Text(EditorSaveState.bannerMessage(
                        fileName: url.lastPathComponent,
                        failure: failure))
                        .font(SolaroFont.caption)
                        .foregroundStyle(SolaroColor.textSecondary)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
                Button("Retry") {
                    if controller.writeToDisk(cachedText(for: url), to: url) {
                        reparse(url: url)
                    }
                }
                .buttonStyle(.plain)
                .font(SolaroFont.caption)
                .foregroundStyle(SolaroColor.accent)
                Button("Save As…") { saveACopy(of: url) }
                    .buttonStyle(.plain)
                    .font(SolaroFont.caption)
                    .foregroundStyle(SolaroColor.accent)
            }
            .padding(.horizontal, SolaroSpace.m)
            .padding(.vertical, SolaroSpace.s)
            .background(SolaroColor.stateError.opacity(0.14))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(SolaroColor.divider)
                    .frame(height: 1)
            }
        }
    }

    /// Escape hatch from a standing save failure: write the in-memory
    /// buffer somewhere the user *can* write. The original file (and
    /// its failure banner) stay as they are — this is a rescue, not a
    /// "Save As" that re-points the tab.
    private func saveACopy(of url: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let target = panel.url else { return }
        controller.writeToDisk(cachedText(for: url), to: target)
    }

    /// Notice shown for files opened under the large-file guard
    /// (#487): says why the buffer is read-only and un-highlighted,
    /// and shows streaming progress while the rest of the file
    /// arrives. Cancel stops the read and drops back to the head
    /// that is already on screen.
    @ViewBuilder
    private func largeFileBanner(for url: URL) -> some View {
        if LargeFilePolicy.isLarge(url) {
            HStack(spacing: SolaroSpace.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(SolaroColor.stateWarn)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Large file · \(LargeFilePolicy.describeSize(url))")
                        .font(SolaroFont.bodyBold)
                        .foregroundStyle(SolaroColor.textPrimary)
                    Text(streamingProgress == nil
                         ? "Opened read-only. Syntax highlighting and parsing are off at this size."
                         : "Streaming… the rest of the file is loading in the background.")
                        .font(SolaroFont.caption)
                        .foregroundStyle(SolaroColor.textSecondary)
                }
                Spacer(minLength: 0)
                if let progress = streamingProgress {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                        .frame(width: 120)
                    Button("Cancel") { cancelStreamingLoad() }
                        .buttonStyle(.plain)
                        .font(SolaroFont.caption)
                        .foregroundStyle(SolaroColor.accent)
                }
            }
            .padding(.horizontal, SolaroSpace.m)
            .padding(.vertical, SolaroSpace.s)
            .background(SolaroColor.surfaceRaised.opacity(0.6))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(SolaroColor.divider)
                    .frame(height: 1)
            }
        }
    }

    /// Stop an in-flight streaming load. Bumping the reload tick
    /// re-keys the `.task(id:)`, which cancels the current task; the
    /// text already streamed in stays on screen.
    private func cancelStreamingLoad() {
        streamingLoadCancelled = true
        streamingProgress = nil
        controller.fileReloadTick &+= 1
    }

    /// Set by Cancel so the re-keyed load task knows to leave the
    /// partial buffer alone instead of starting over.
    @State private var streamingLoadCancelled: Bool = false

    @ViewBuilder
    private func conflictBanner(for url: URL) -> some View {
        let conflicts = currentFileConflicts(url)
        if !conflicts.isEmpty {
            MergeConflictBanner(count: conflicts.count) {
                showConflictResolver = true
            }
        }
    }

    /// Render the draft into source and append it to `url`'s
    /// current contents. A blank line separator keeps the file
    /// readable when there are already feature sets defined; if
    /// the file ends mid-line we add a leading newline too.
    /// `saveAndReparse` handles the LSP sync + undo registration
    /// downstream, so a fresh FS reparses without further work.
    private func appendNewFeatureSet(_ draft: NewFeatureSetDraft,
                                     to url: URL) {
        let block = FeatureSetTemplate.render(draft)
        let existing = (controller.liveText(for: url)) ?? ""
        let glue: String
        if existing.isEmpty {
            glue = ""
        } else if existing.hasSuffix("\n\n") {
            glue = ""
        } else if existing.hasSuffix("\n") {
            glue = "\n"
        } else {
            glue = "\n\n"
        }
        saveAndReparse(text: existing + glue + block + "\n", url: url)
    }

    /// Cheap scan of the current file's text for git conflict
    /// markers — called from the view body, so it's bounded by
    /// SwiftUI's render frequency and we read straight from disk
    /// once per render (small cost, no caching needed for the MVP).
    private func currentFileConflicts(_ url: URL) -> [MergeConflict] {
        MergeConflictScanner.scan(cachedText(for: url))
    }

    @AppStorage(SolaroPrefs.editorFolded.rawValue)
    private var folded: Bool = false
    @AppStorage(SolaroPrefs.editorMinimap.rawValue)
    private var minimap: Bool = false

    /// Composite view: optional folded-source pane, the main
    /// editor, and the minimap column on the right. The two flags
    /// come from @AppStorage so the toolbar toggles cause an
    /// immediate re-render — reading UserDefaults directly in the
    /// view body wouldn't pick up changes.
    @ViewBuilder
    private func editorWithGutters(for url: URL) -> some View {
        let text = cachedText(for: url)
        HStack(spacing: 0) {
            if folded, let program = controller.programs[url] {
                FoldedSourceView(
                    source: text,
                    program: program,
                    onJumpToLine: { line in
                        folded = false
                        controller.currentLine = line
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AROCodeEditor(
                    text: editableBinding(for: url),
                    currentLine: currentLineBinding,
                    currentColumn: currentColumnBinding,
                    breakpoints: breakpointsBinding,
                    breakpointConfigs: breakpointConfigsBinding.wrappedValue,
                    onEditBreakpoint: { editingBreakpoint = EditingBreakpoint(id: $0) },
                    pausedLine: controller.pausedLine,
                    pauseSymbols: controller.pauseSymbols,
                    language: editorLanguage(for: url),
                    isEditable: !LargeFilePolicy.isLarge(url),
                    onSave: { saveAndReparse(text: $0, url: url) },
                    requestGhost: ghostRequest(for: url),
                    requestAI: aiRequest(for: url),
                    acceptGhost: ghostAccept(for: url),
                    expandSnippet: snippetExpand(for: url),
                    caretMoveTick: controller.caretMoveTick,
                    findSelection: controller.editorFindSelection,
                    findSelectionTick: controller.editorFindSelectionTick,
                    lastExecutedAt: controller.lastExecutedAt.inFile(url),
                    executionTick: controller.executionTick,
                    testMarkers: testGutterMarkers(for: url),
                    bufferEdit: controller.pendingBufferEdit.flatMap {
                        $0.url == url.standardizedFileURL ? $0 : nil
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topTrailing) {
                    if controller.editorFindActive {
                        EditorFindBar(
                            controller: controller,
                            fileText: {
                                // Live buffer, not disk (GitLab #535)
                                // — find has to match what's on
                                // screen.
                                controller.liveText(for: url) ?? ""
                            }
                        )
                        .padding(.top, SolaroSpace.s)
                        .padding(.trailing, SolaroSpace.m)
                        .transition(.move(edge: .top)
                                    .combined(with: .opacity))
                    }
                }
            }
            if minimap && !folded {
                MinimapView(
                    text: text,
                    currentLine: controller.currentLine,
                    onJumpToLine: { line in controller.currentLine = line }
                )
            }
        }
    }

    /// Diff / patch files render through DiffRendererView instead
    /// of the regular code editor — they're read-only and benefit
    /// from a structured viewer that tints adds / removes.
    private func isDiffFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".diff") || name.hasSuffix(".patch")
    }

    /// Binding mediating the editor cursor's line ↔ canvas node
    /// highlight. Both views read + write to the same controller
    /// property, which avoids feedback loops as long as we only
    /// emit when the value actually changes.
    private var currentLineBinding: Binding<Int?> {
        Binding(
            get: { controller.currentLine },
            set: { newValue in
                if controller.currentLine != newValue {
                    controller.currentLine = newValue
                }
            }
        )
    }

    private var currentColumnBinding: Binding<Int?> {
        Binding(
            get: { controller.currentColumn },
            set: { newValue in
                if controller.currentColumn != newValue {
                    controller.currentColumn = newValue
                }
            }
        )
    }

    /// Pick the syntax highlighter mode for the editor based on
    /// the file extension. ARO sources get the Lexer-driven
    /// coloring; openapi.yaml gets the lightweight YAML pass;
    /// everything else stays uncoloured.
    private func editorLanguage(for url: URL) -> AROCodeEditor.Language {
        // Above the parse threshold the Lexer-driven highlighter is
        // the single most expensive thing the editor does per
        // keystroke, and it re-lexes the whole document. Plain text
        // keeps the pane responsive (#487).
        guard LargeFilePolicy.shouldParse(url) else { return .plain }
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".aro") { return .aro }
        if name.hasSuffix(".yaml") || name.hasSuffix(".yml")
            || name.hasSuffix(".aroproject") { return .yaml }
        return .plain
    }

    /// Binding to the current file's breakpoints (1-indexed lines).
    /// Reads from the per-file LayoutSidecar; mutations write back
    /// to disk so the set survives a relaunch.
    private var breakpointsBinding: Binding<Set<Int>> {
        Binding(
            get: {
                guard let url = controller.currentFile else { return [] }
                return LayoutSidecar.load(for: url).breakpoints
            },
            set: { newValue in
                guard let url = controller.currentFile else { return }
                var sidecar = LayoutSidecar.load(for: url)
                sidecar.breakpoints = newValue
                do {
            try sidecar.save(for: url)
        } catch {
            // A failed layout save loses node positions, breakpoints and
            // the pane mode without a word (#755).
            SolaroDiagnostics.shared.report("the canvas layout", error: error)
        }
                controller.noteSidecarWritten()
            }
        )
    }

    /// Binding to the current file's per-line breakpoint refinements
    /// (conditions / logpoints, #259), keyed by 1-indexed line. Reads
    /// from the same sidecar as `breakpointsBinding`; the editor uses
    /// it to pick each gutter marker's style.
    private var breakpointConfigsBinding: Binding<[Int: LayoutSidecar.BreakpointConfig]> {
        Binding(
            get: {
                guard let url = controller.currentFile else { return [:] }
                let sidecar = LayoutSidecar.load(for: url)
                var out: [Int: LayoutSidecar.BreakpointConfig] = [:]
                for (key, config) in sidecar.breakpointConfigs {
                    if let line = Int(key) { out[line] = config }
                }
                return out
            },
            set: { newValue in
                guard let url = controller.currentFile else { return }
                var sidecar = LayoutSidecar.load(for: url)
                var configs: [String: LayoutSidecar.BreakpointConfig] = [:]
                for (line, config) in newValue where !config.isPlainRegular {
                    configs[String(line)] = config
                }
                sidecar.breakpointConfigs = configs
                do {
            try sidecar.save(for: url)
        } catch {
            // A failed layout save loses node positions, breakpoints and
            // the pane mode without a word (#755).
            SolaroDiagnostics.shared.report("the canvas layout", error: error)
        }
                controller.noteSidecarWritten()
            }
        )
    }

    /// Lightweight whitespace cleanup applied on save when the
    /// "Format on save" preference is enabled. Strips trailing
    /// whitespace from every line and ensures exactly one trailing
    /// newline. Full AST round-trip pretty-printing is a follow-up.
    private func formatIfEnabled(_ text: String, for url: URL) -> String {
        let enabled = Preferences.formatOnSave
        guard enabled else { return text }
        let suffix = url.lastPathComponent.lowercased()
        if !(suffix.hasSuffix(".aro")
             || suffix.hasSuffix(".yaml")
             || suffix.hasSuffix(".yml")
             || suffix.hasSuffix(".store"))
        {
            return text
        }
        let trimmedLines = text
            .components(separatedBy: "\n")
            .map { line -> String in
                if let lastNonSpace = line.lastIndex(where: { !$0.isWhitespace || $0 == "\t" })
                    .map({ line.index(after: $0) }) ?? (line.isEmpty ? nil : line.startIndex)
                {
                    return String(line[..<lastNonSpace])
                }
                return ""
            }
        var joined = trimmedLines.joined(separator: "\n")
        while joined.hasSuffix("\n\n") { joined.removeLast() }
        if !joined.hasSuffix("\n") { joined += "\n" }
        return joined
    }

    /// Coalesce rapid keystrokes into a single YAML parse run off
    /// the main thread. Each call cancels the in-flight task and
    /// arms a fresh ~200ms timer; the parse + the OpenAPIDocument
    /// update only happen if the user stops typing for that window.
    /// Transient invalid YAML is silently ignored, exactly like the
    /// previous inline path.
    private func scheduleOpenAPIParse(for url: URL, yaml: String) {
        yamlParseTask?.cancel()
        yamlParseTask = Task { @MainActor in
            // A cancelled sleep is the point of the debounce: the next
            // keystroke arrived, and the check below returns.
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
            let box = await Task.detached(priority: .utility) {
                // Invalid YAML mid-keystroke is the normal state of a
                // file being typed into. `root` is left alone rather
                // than being blanked, so the canvas does not flicker
                // between every two valid states.
                YAMLDictBox(value: try? Yams.load(yaml: yaml) as? [String: Any])
            }.value
            if Task.isCancelled { return }
            guard let parsed = box.value,
                  let doc = controller.openAPIDocument,
                  doc.url == url
            else { return }
            doc.root = parsed
            doc.markDirty()
        }
    }

    /// Sendable carrier for the YAML parse result. `[String: Any]`
    /// isn't Sendable (Yams returns NSString/NSNumber/etc.), but
    /// the dict is built fresh inside the detached task and read
    /// once on the MainActor — there's no concurrent access in
    /// practice. `@unchecked` is the smallest concession that
    /// keeps the parse off the main thread.
    private struct YAMLDictBox: @unchecked Sendable {
        let value: [String: Any]?
    }

    private func editableBinding(for url: URL) -> Binding<String> {
        // Read directly from / write directly to disk. We used to
        // route `openapi.yaml` through `OpenAPIDocument.root`'s
        // parsed dictionary so canvas-side mutations (add route
        // etc.) would flow back into the editor, but that path
        // dropped every keystroke that produced transient invalid
        // YAML (`Yams.load(...) as? [String: Any]` returned nil →
        // setter no-op → getter re-emitted the old dict and the
        // text snapped back), and `Yams.dump` re-formatted valid
        // edits (sorted keys, changed quoting).
        // A file opened under the large-file guard gets a
        // write-blocking binding (#487). This is not belt-and-braces
        // on top of the read-only text view — it is load-bearing.
        // The streaming load fills `fileText` batch by batch, and
        // every push into the text view makes its delegate report
        // the new contents back through this setter. With the
        // ordinary setter that writes a *partial* buffer straight to
        // disk, mid-stream, over the file still being read: the file
        // ends up truncated to however much had streamed. Observed
        // on the 1 GB fixture, which came back as 18 MB.
        guard LargeFilePolicy.allowsWriteBack(url) else {
            return Binding(get: { fileText }, set: { _ in })
        }
        return Binding(
            get: { cachedText(for: url) },
            set: { newValue in
                // NB: do *not* run formatIfEnabled here — this
                // setter fires on every keystroke, and the trailing-
                // whitespace strip + final-newline injection would
                // erase the space the user just typed and shift the
                // caret onto the next line. Formatting runs only on
                // explicit save (saveAndReparse) where the user
                // actually meant to clean up the file.
                //
                // A failed write no longer disappears: `writeToDisk`
                // records it, the editor grows a banner, and the next
                // keystroke retries (GitLab #532). We still take the
                // text into the in-memory caches — throwing away what
                // the user typed because the disk said no would be a
                // worse bug than the one being fixed.
                //
                // A file that changed on disk under a dirty buffer is
                // the one case we refuse to write (GitLab #536):
                // autosaving here is what overwrote a fresh `git
                // checkout` with the pre-checkout text. Keep typing,
                // keep the caches current, write nothing until the
                // conflict bar is answered.
                //
                // The write itself is debounced (#748): `autosave` takes the
                // text into the live buffer synchronously and lets the bytes
                // reach disk when the typing pauses. An atomic write per
                // character re-installed the kqueue watcher on every rename
                // and refreshed git behind it, per character.
                if !controller.isConflicted(url) {
                    controller.autosave(newValue, to: url)
                } else {
                    // Conflicted: still mirror the buffer, just never write.
                    controller.liveEditorText[url.standardizedFileURL] = newValue
                }
                if fileTextURL == url { fileText = newValue }

                // openapi.yaml: keep the canvas in sync with the
                // text editor by pushing the parsed YAML into
                // `OpenAPIDocument.root`. The previous comment here
                // disabled this path because the resulting
                // @Observable re-render storm tripped the macOS-26
                // layout-cycle abort. That hazard is now absorbed by
                // the layout-cycle defenses (sizeThatFits +
                // layout/needsLayout/invalidateIntrinsicContentSize
                // guards on STTextView, plus Color.clear.overlay
                // wraps on the split-view columns + inspector), so
                // the cascade no longer reaches the cycle guard.
                //
                // Transient invalid YAML mid-keystroke is fine:
                // `Yams.load` returns nil, we leave `root` alone,
                // and the getter still reads the latest text from
                // disk — no snap-back. `lsp.didChange` and
                // `Parser.parse` are still skipped because they're
                // heavy and irrelevant to a YAML file.
                if isOpenAPIFile(url) {
                    scheduleOpenAPIParse(for: url, yaml: newValue)
                    return
                }

                // ARO source files (and anything else): keep LSP
                // and the cached AST in sync per keystroke.
                // Push the fresh text into the LSP server —
                // otherwise its view of the document is stuck on
                // whatever was last opened/saved, and
                // textDocument/completion prefix-filters against
                // stale content (the bug behind the alphabetical
                // "Accept, Aggregate…" dump even after typing "Lo").
                controller.lsp.didChange(url: url, text: newValue)
                // Parse what the user typed rather than re-reading the file
                // we were about to write (#748). The old path did a
                // `String(contentsOf:)` here, which on the debounced write
                // path would also have read the *previous* contents.
                reparse(url: url, text: newValue)
            }
        )
    }

    /// Build the line→TestNodeResult map the editor's gutter
    /// markers consume. Only the test feature set's header line
    /// (the `(name: ... Test) {` row) gets a chip — running every
    /// `Given`/`When`/`Then` row would clutter the gutter, and the
    /// FS name on the header is what the runner's PASS / FAIL line
    /// references anyway.
    private func testGutterMarkers(for url: URL) -> [Int: TestNodeResult] {
        guard !controller.testResults.isEmpty,
              let program = controller.programs[url] else { return [:] }
        var out: [Int: TestNodeResult] = [:]
        for fs in program.featureSets {
            guard let result = controller.testResults[fs.name] else {
                continue
            }
            let header = fs.span.start.line
            guard header > 0 else { continue }
            out[header] = result
        }
        return out
    }

    /// Write a structural edit — a canvas or inspector change — back to a
    /// file, mirror it into the live buffer, and reparse.
    ///
    /// The conflict guard is the point (#754). `saveAndReparse` has always
    /// had one; the two paths that wrote directly did not, so a canvas edit
    /// made while the conflict bar was up went to disk and overwrote
    /// whatever had changed underneath. The buffer is updated either way:
    /// refusing the write is not a reason to throw away the edit, and
    /// answering the conflict bar is what sends it on.
    private func applyStructuralEdit(_ text: String, to url: URL) {
        guard LargeFilePolicy.allowsWriteBack(url) else { return }
        if !controller.isConflicted(url) {
            controller.writeToDisk(text, to: url)
        }
        controller.liveEditorText[url.standardizedFileURL] = text
        if fileTextURL == url { fileText = text }
        controller.lsp.didChange(url: url, text: text)
        reparse(url: url, text: text)
    }

    private func saveAndReparse(text: String, url: URL) {
        // Never write back a buffer that may still be streaming in
        // (#487) — the same truncation hazard as `editableBinding`.
        guard LargeFilePolicy.allowsWriteBack(url) else { return }
        let oldText = cachedText(for: url)
        let formatted = formatIfEnabled(text, for: url)
        // Same conflict guard as the keystroke path (GitLab #536).
        guard !controller.isConflicted(url) else { return }
        // Drop any debounced copy of this file first (#748) — it holds the
        // unformatted text and would land after us, undoing the formatter.
        EditorWriteQueue.shared.cancel(url)
        controller.writeToDisk(formatted, to: url)
        if fileTextURL == url { fileText = formatted }
        controller.liveEditorText[url.standardizedFileURL] = formatted
        // Keep the LSP server's view of the document in sync so
        // diagnostics + go-to-definition pick up edits without
        // requiring a restart.
        controller.lsp.didChange(url: url, text: formatted)
        reparse(url: url)
        // Register an undo step that snaps the file back to its
        // pre-save contents. STTextView already gives you
        // character-level undo *inside the editor* via the first-
        // responder UndoManager; this complements that by making
        // saved revisions (including formatter rewrites) reversible
        // from the canvas-side undo stack.
        registerSourceEditUndo(url: url, oldText: oldText,
                               newText: formatted)
    }

    private func registerSourceEditUndo(
        url: URL,
        oldText: String,
        newText: String
    ) {
        guard let mgr = undoManager, oldText != newText else { return }
        mgr.setActionName("Edit \(url.lastPathComponent)")
        mgr.registerUndo(withTarget: controller) { _ in
            saveAndReparse(text: oldText, url: url)
        }
        WorkspaceUndoRegistry.shared.noteUndoChange()
    }

    // MARK: - Ghost text (#272)

    /// Build the ghost-fetch closure bound to a specific file URL.
    /// Calls `aro lsp`'s textDocument/completion and returns the
    /// first item's insertText (or nil) on the main actor.
    /// Reference-typed wrapper around the editor's non-Sendable
    /// completion closure. Lets us hand a Sendable callback to the
    /// AI fallback while still delivering the result on the main
    /// actor where the editor expects it.
    private final class GhostCompletionBridge: @unchecked Sendable {
        private let onResult: (String?) -> Void
        init(_ onResult: @escaping (String?) -> Void) {
            self.onResult = onResult
        }
        func deliver(_ suggestion: String?) {
            DispatchQueue.main.async { [onResult] in
                onResult(suggestion)
            }
        }
    }

    /// LSP-only fetch — returns the full list. The popover handles
    /// presentation + navigation. AI fallback now lives in
    /// `aiRequest(for:)` and runs on its own 1s timer inside the
    /// popover, *additive* to the LSP results instead of replacing
    /// them.
    private func ghostRequest(for url: URL)
        -> ((Int, Int, @escaping ([AROLSPClient.CompletionItem]) -> Void) -> Void)
    {
        { [controller = controller] line0, char0, completion in
            controller.lsp.completion(
                url: url, line0: line0, character0: char0, limit: 30
            ) { items in
                completion(items)
            }
        }
    }

    /// AI fallback wired up so the popover can fire it on its own
    /// 1-second timer (only when `editorAIFallback` is on, which
    /// the popover also checks before calling).
    private func aiRequest(for url: URL)
        -> ((Int, Int, @escaping (String?) -> Void) -> Void)
    {
        { [controller = controller] line0, char0, completion in
            guard let project = controller.model?.root else {
                completion(nil)
                return
            }
            let bridge = GhostCompletionBridge(completion)
            AICompletionFallback.predictNext(
                sourceURL: url,
                project: project,
                line: line0,
                column: char0
            ) { suggestion in
                bridge.deliver(suggestion)
            }
        }
    }

    /// Build the ghost-accept closure bound to a specific file URL.
    /// Splices the accepted text at the current caret position and
    /// writes the buffer back through the save-and-reparse path so
    /// the canvas + LSP both see the change.
    /// Tab-trigger snippet expansion (#242). Handed to the editor,
    /// which calls it with the word before the caret; returning
    /// false leaves Tab alone.
    private func snippetExpand(for url: URL) -> ((String) -> Bool) {
        { [controller = controller] trigger in
            guard let snippet = controller.snippets.snippet(forTrigger: trigger)
            else { return false }
            return CenterPaneView.insertSnippet(
                snippet, into: url, replacingTrigger: trigger,
                controller: controller)
        }
    }

    /// Splice a snippet into `url` at the caret and select its first
    /// placeholder. Shared by the Tab trigger and the Snippets
    /// panel's insert button — both want the same indentation,
    /// reparse, and cursor behaviour.
    ///
    /// Static because both callers are escaping closures that should
    /// capture the controller, not a copy of the whole view.
    @discardableResult
    static func insertSnippet(
        _ snippet: AROSnippet,
        into url: URL,
        replacingTrigger trigger: String?,
        controller: WorkspaceController
    ) -> Bool {
        guard
            let source = controller.liveText(for: url),
            let line = controller.currentLine,
            let result = SnippetSplice.apply(
                body: snippet.body,
                to: source,
                line: line,
                column: controller.currentColumn ?? 0,
                replacingTrigger: trigger)
        else { return false }

        guard controller.writeToDisk(result.text, to: url) else { return false }
        controller.liveEditorText[url.standardizedFileURL] = result.text
        controller.lsp.didChange(url: url, text: result.text)
        controller.openFile(url)

        // Placeholder → select it so the first thing the user types
        // replaces the label. No placeholder → park the caret just
        // past what we inserted.
        if let selection = result.selection {
            controller.requestEditorFindSelection(selection)
        } else {
            let ns = result.text as NSString
            var lineNumber = 1
            var lastNewline = -1
            for i in 0..<min(result.caretOffset, ns.length)
                where ns.character(at: i) == 0x0A
            {
                lineNumber += 1
                lastNewline = i
            }
            controller.requestCaretMove(
                line: lineNumber,
                column: result.caretOffset - lastNewline - 1)
        }
        return true
    }

    private func ghostAccept(for url: URL) -> ((String) -> Void) {
        { [controller = controller] text in
            guard
                let lineNumber = controller.currentLine,
                let source = controller.liveText(for: url)
            else { return }
            let ns = source as NSString
            // Recompute the line offsets so we don't rely on a stale
            // currentColumn that might point past the current line.
            var lineStarts: [Int] = [0]
            for i in 0..<ns.length where ns.character(at: i) == 0x0A {
                lineStarts.append(i + 1)
            }
            guard lineNumber - 1 < lineStarts.count else { return }
            let lineStart = lineStarts[lineNumber - 1]
            let column = controller.currentColumn ?? 0
            let insertOffset = min(lineStart + column, ns.length)

            // If the user has already typed part of the word (e.g.
            // `Lo`) and the chosen suggestion begins with that
            // prefix (e.g. `Log`), replace the typed prefix instead
            // of inserting on top of it — without this, accepting
            // `Log` after typing `Lo` produces `LoLog`.
            let beforeCursor = insertOffset > lineStart
                ? ns.substring(with: NSRange(
                    location: lineStart,
                    length: insertOffset - lineStart))
                : ""
            var prefixLen = 0
            for ch in beforeCursor.reversed() {
                if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" {
                    prefixLen += 1
                } else {
                    break
                }
            }
            let typedPrefix = String(beforeCursor.suffix(prefixLen))
            let replaceRange: NSRange
            if !typedPrefix.isEmpty,
               text.lowercased().hasPrefix(typedPrefix.lowercased())
            {
                let prefixNSLen = (typedPrefix as NSString).length
                replaceRange = NSRange(
                    location: insertOffset - prefixNSLen,
                    length: prefixNSLen
                )
            } else {
                replaceRange = NSRange(location: insertOffset, length: 0)
            }

            // Append a trailing space so the caret lands one column
            // beyond the inserted word and the user can keep typing
            // the next token without having to hit space themselves.
            // Skip if the suggestion already ends with whitespace.
            let textWithSpace = text.hasSuffix(" ") ? text : text + " "
            let updated = ns.replacingCharacters(
                in: replaceRange, with: textWithSpace
            )
            controller.writeToDisk(updated, to: url)
            controller.liveEditorText[url.standardizedFileURL] = updated
            controller.lsp.didChange(url: url, text: updated)
            controller.openFile(url)
            // Park the caret at the END of the current line in the
            // *updated* buffer. The user explicitly asked for
            // end-of-line after each acceptance — it works whether
            // the line has trailing content or not, and avoids the
            // column-math drift that a "right after the inserted
            // word" target would suffer from. We recompute line
            // offsets against `updated` (not the pre-insert source)
            // so the column reflects the spliced text.
            let updatedNS = updated as NSString
            var updatedLineStarts: [Int] = [0]
            for i in 0..<updatedNS.length
                where updatedNS.character(at: i) == 0x0A
            {
                updatedLineStarts.append(i + 1)
            }
            let safeLineIdx = max(0, min(lineNumber - 1,
                                         updatedLineStarts.count - 1))
            let newLineStart = updatedLineStarts[safeLineIdx]
            let newLineEnd: Int = (safeLineIdx + 1 < updatedLineStarts.count)
                ? updatedLineStarts[safeLineIdx + 1] - 1  // before '\n'
                : updatedNS.length
            controller.requestCaretMove(
                line: lineNumber,
                column: newLineEnd - newLineStart
            )
        }
    }

    /// Reparse `url` from disk. For callers that did not do the edit
    /// themselves — a git checkout, an external change, a reload.
    private func reparse(url: URL) {
        // Skip entirely above the parse threshold: lexing a
        // multi-MB buffer on the main thread is the freeze in #487,
        // and the canvas/inspector that consume `programs` are not
        // useful at that size anyway.
        guard LargeFilePolicy.shouldParse(url) else {
            controller.programs.removeValue(forKey: url)
            controller.parseErrors.removeValue(forKey: url)
            return
        }
        // A pending autosave is newer than the file (#748), so prefer it —
        // otherwise a reparse during the debounce window would resurrect the
        // pre-edit program and blank the canvas for a moment.
        let pending = EditorWriteQueue.shared.pendingText(for: url)
        guard let text = pending
                ?? (try? String(contentsOf: url, encoding: .utf8))
        else {
            // The read failed: the file was deleted or renamed under us, or
            // it is not UTF-8. Either way there is no AST to show, and the
            // banner says so rather than leaving the last one stale.
            controller.parseErrors[url] = "Could not read file."
            controller.programs.removeValue(forKey: url)
            return
        }
        reparse(url: url, text: text)
        // Git status may have changed when the file's bytes changed
        // — refresh the cached status so the sidebar + branch chip
        // catch the update. The keystroke path does not come through
        // here; its refresh rides the debounced write instead.
        controller.gitMonitor.refresh(for: controller.project)
    }

    /// Reparse `url` from text already in hand — the editor buffer.
    ///
    /// No disk read and no git refresh: the caller has the bytes, and the
    /// write that would change git status has not necessarily happened yet.
    private func reparse(url: URL, text: String) {
        guard LargeFilePolicy.shouldParse(url) else {
            controller.programs.removeValue(forKey: url)
            controller.parseErrors.removeValue(forKey: url)
            return
        }
        do {
            controller.programs[url] = try Parser.parse(text)
            controller.parseErrors.removeValue(forKey: url)
        } catch {
            controller.parseErrors[url] = "\(error)"
        }
    }

    // MARK: - Canvas

    @ViewBuilder
    private var canvasMode: some View {
        if let url = controller.currentFile, isOpenAPIFile(url) {
            openAPICanvas(for: url)
        } else if let url = controller.currentFile,
                  StoreFile.isStoreFile(url) {
            // A store file is a table (#766). Editing ARO-0073 seed
            // data by hand in a YAML pane is the pre-IDE experience.
            StoreFileView(url: url, text: editableBinding(for: url))
        } else {
            CanvasView(
                controller: controller,
                graph: canvasGraph,
                persistPosition: persistNodePosition(_:to:),
                currentLine: currentLineBinding,
                pausedLine: controller.pausedLine,
                pauseSymbols: controller.pauseSymbols,
                lastExecutedAt:
                    controller.lastExecutedAt.inFile(controller.currentFile),
                lastExecutedAtPerFeatureSet:
                    controller.lastExecutedAtPerFeatureSet,
                errorLines:
                    controller.errorLines.inFile(controller.currentFile),
                repositoryValues: controller.repositoryValues,
                repositoryHistory: controller.repositoryHistory,
                repositoryRecords: controller.repositoryRecords,
                breakpointLines: breakpointsBinding.wrappedValue,
                onActionDrop: { template, point in
                    insertDroppedAction(template: template, at: point)
                },
                onNodeContextAction: { action, node in
                    handleNodeContextAction(action, node: node)
                },
                resetLayout: { resetLayoutSidecar() },
                requestCreateFeatureSet: { showCreateFeatureSetSheet = true },
                applyNodeEdit: { nodeID, newStatementText in
                    applyNodeEdit(nodeID: nodeID,
                                  newStatementText: newStatementText)
                },
                onReorderStatement: { source, target, half in
                    moveStatement(source: source, target: target,
                                  before: half == .above)
                }
            )
            .onAppear {
                // Hand the same write-back path to the Inspector
                // so its editable "Selected Statement" form can
                // save through the canvas's apply pipeline.
                controller.nodeEditApply = { nodeID, text in
                    applyNodeEdit(nodeID: nodeID,
                                  newStatementText: text)
                }
            }
        }
    }

    @ViewBuilder
    private func openAPICanvas(for url: URL) -> some View {
        let document = controller.openAPIDocument
        // Snapshot the dictionary so changes in `document.root`
        // (Yams.dump's input) bypass the disk → SwiftUI re-render
        // is driven by the @Observable's didSet.
        let yaml = document.flatMap { d in
            // A dictionary Yams cannot serialise falls through to the
            // buffer's own text, which is what the user typed and is a
            // better answer than nothing.
            try? Yams.dump(object: d.root, sortKeys: false)
        } ?? (controller.liveText(for: url)) ?? ""
        let graph = OpenAPIGraphBuilder.build(yaml: yaml)
        let warnings: [OpenAPILintWarning] = {
            guard let document else { return [] }
            return OpenAPILinter.lint(graph: graph, document: document)
        }()
        OpenAPIGraphView(
            yaml: yaml,
            warnings: warnings,
            onSelect: { node in
                controller.openAPISelectedNodeID = node?.id
            },
            onAddRoute: document.map { d in
                {
                    // `addRoute` auto-saves so the code panel
                    // (reads-from-disk) stays in sync.
                    let added = d.addRoute()
                    controller.openAPISelectedNodeID =
                        "route:\(added.method) \(added.path)"
                }
            },
            onAddSchema: document.map { d in
                {
                    let name = d.addSchema()
                    controller.openAPISelectedNodeID = "schema:\(name)"
                }
            },
            onJumpToCode: { node in
                jumpToYAMLDefinition(of: node, in: url, yaml: yaml)
            }
        )
        // Anchor the graph to the available frame and clip
        // overflow so its intrinsic content size can't leak back
        // up through `NSHostingView.SizeConstraints` into
        // `SplitViewChildController` on macOS 26 — that pipe was
        // the crash trigger when we just clicked openapi.yaml.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    /// Double-clicking an OpenAPI node should drop the editor's
    /// caret on the route's `<method>:` line (or the schema's
    /// declaration line). We do a forgiving textual scan rather
    /// than tracking source positions through Yams round-trip,
    /// which is plenty for the casual editor jump.
    private func jumpToYAMLDefinition(
        of node: OpenAPINode,
        in url: URL,
        yaml: String
    ) {
        guard let line = OpenAPISourceMap.line(for: node.id, in: yaml) else {
            return
        }
        // Make sure we're actually editing the YAML, then drop the
        // caret on the target line. paneMode stays as the user set
        // it — split mode shows graph + code side-by-side already;
        // canvas-only mode flips to text so the user actually sees
        // the jump land somewhere.
        if controller.paneMode == .canvas {
            controller.setPaneMode(.text)
        }
        controller.currentLine = line
    }

    /// The canvas graph for the active file.
    ///
    /// Read from the canvas body, which re-evaluates on `executionTick` —
    /// once per live event batch — so this used to rebuild the whole graph
    /// and re-read `.layout.json` many times a second during a run (#749).
    /// The controller now caches it against the program and the sidecar,
    /// and the closure below runs only when one of them has changed.
    private var canvasGraph: CanvasGraph {
        guard
            let url = controller.currentFile,
            let program = controller.programs[url]
        else {
            return CanvasGraph(nodes: [], edges: [])
        }
        return controller.canvasGraph(for: url) {
            let sidecar = LayoutSidecar.load(for: url)
            // Build one graph spanning every feature set in the file —
            // statements are tagged with their parent feature-set name
            // so the canvas can group them in colored containers.
            let built = CanvasGraph.build(program: program, fileKey: url.path)
                .withPositions(from: sidecar)
            return StackLayout.place(built)
        }
    }

    /// Insert a dropped Actions-tab template into the source file.
    /// Pick the feature set whose laid-out bounding box contains
    /// the drop point (or the first feature set if the drop is
    /// outside every box) and splice the template in just before
    /// the feature set's closing `}`.
    private func insertDroppedAction(template: String, at point: CGPoint) {
        guard
            let url = controller.currentFile,
            let program = controller.programs[url]
        else { return }
        let graph = canvasGraph
        let target = featureSetAtPoint(point, in: graph)
            ?? program.featureSets.first?.name
        guard
            let name = target,
            let fs = program.featureSets.first(where: { $0.name == name }),
            let text = controller.liveText(for: url)
        else { return }

        let nsText = text as NSString
        let endOffset = fs.span.end.offset
        // The feature set's span.end points at the byte *after*
        // the closing `}`. Walk back to the `}` itself so we
        // insert above it, not after.
        var insertAt = min(endOffset, nsText.length)
        while insertAt > 0, nsText.character(at: insertAt - 1) != 0x7D /* } */ {
            insertAt -= 1
        }
        if insertAt > 0 { insertAt -= 1 }  // sit just before the `}`

        // A dropped payload that declares its own feature sets (a
        // Snippets-tab pattern, #242) can't go *inside* one —
        // append it at the end of the file instead.
        if SourceMutations.declaresFeatureSet(template) {
            applyStructuralEdit(SourceMutations.appending(template, to: text),
                                to: url)
            return
        }

        // Indenting every line, not just the first: the Snippets tab
        // drops multi-line statement groups through this same path.
        guard let updated = SourceMutations.inserting(template, at: insertAt,
                                                      in: text)
        else { return }
        applyStructuralEdit(updated, to: url)
    }

    /// True when a dropped payload opens a feature set of its own —
    /// `(Name: Business Activity) {` at the start of some line.
    private func declaresFeatureSet(_ text: String) -> Bool {
        SourceMutations.declaresFeatureSet(text)
    }

    /// Find the feature set whose laid-out node bounding box
    /// contains `point` in canvas coordinates. Returns nil when
    /// the drop is on empty space.
    private func featureSetAtPoint(_ point: CGPoint, in graph: CanvasGraph) -> String? {
        let nodeW: CGFloat = 240
        let nodeH: CGFloat = 64
        var bounds: [String: CGRect] = [:]
        for node in graph.nodes {
            let rect = CGRect(x: node.x, y: node.y, width: nodeW, height: nodeH)
            let inset = rect.insetBy(dx: -16, dy: -32)  // include FS container chrome
            if let existing = bounds[node.featureSetName] {
                bounds[node.featureSetName] = existing.union(inset)
            } else {
                bounds[node.featureSetName] = inset
            }
        }
        return bounds.first(where: { $0.value.contains(point) })?.key
    }


    /// Right-click context-menu dispatcher on a canvas node card.
    /// Reveal jumps the caret to the statement's line; duplicate
    /// copies the underlying source text just below the statement;
    /// delete excises the statement's source range and reparses.
    private func handleNodeContextAction(
        _ action: CanvasNodeContextAction,
        node: CanvasNode
    ) {
        switch action {
        case .revealInEditor:
            controller.currentLine = node.lineHint
            controller.setPaneMode(.text)
        case .duplicate:
            mutateStatement(node: node, mode: .duplicate)
        case .delete:
            mutateStatement(node: node, mode: .delete)
        case .extractAsAction:
            controller.requestExtractAction(node: node)
        case .explainWithAsk:
            guard let project = controller.model?.root else { return }
            controller.askToExplain(node: node, in: project)
        case .copyAsAROSelection:
            copySelectionAsARO()
        case .deleteSelection:
            deleteSelection()
        }
    }

    /// Joins the raw source text of every statement in
    /// `controller.selectedNodeIDs` (newline-separated) and writes
    /// it to the general pasteboard. Order follows source order
    /// across the program, not the click order.
    private func copySelectionAsARO() {
        // Grouped by file, because the spans are offsets into a
        // particular text and mixing two files' offsets is the bug
        // this extraction exists to make impossible (#773).
        var perFile: [URL: (text: String, spans: [Range<Int>])] = [:]
        for hit in collectSelectedSpans() {
            perFile[hit.url, default: (hit.text, [])]
                .spans.append(hit.start ..< hit.end)
        }
        let chunks = perFile.values.flatMap { entry in
            SourceMutations.extracting(from: entry.text, spans: entry.spans)
        }
        guard !chunks.isEmpty else { return }
        let joined = chunks.joined(separator: "\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(joined, forType: .string)
    }

    /// Removes every selected statement's source span from its file
    /// in a single saveAndReparse pass per file. Spans are deleted
    /// in descending offset order so earlier offsets stay valid
    /// while we walk the list.
    private func deleteSelection() {
        var perFile: [URL: [(start: Int, end: Int)]] = [:]
        for hit in collectSelectedSpans() {
            perFile[hit.url, default: []].append((hit.start, hit.end))
        }
        for (url, spans) in perFile {
            guard let text = controller.liveText(for: url) else { continue }
            let updated = SourceMutations.deletingStatements(
                in: text, spans: spans.map { $0.start ..< $0.end })
            saveAndReparse(text: updated, url: url)
        }
        controller.selectedNodeIDs.removeAll()
    }

    /// Resolves every selected node ID to its file URL, byte span,
    /// and the file's current text snapshot. Returns an empty list
    /// when nothing's selected or when programs hasn't loaded.
    private func collectSelectedSpans()
    -> [(url: URL, text: String, start: Int, end: Int)] {
        var out: [(URL, String, Int, Int)] = []
        for id in controller.selectedNodeIDs {
            // `<file>:<offset>` per CanvasNode.id construction in
            // CanvasGraph.swift — the file part may include colons
            // on Windows but on macOS we just split on the final ':'.
            guard let colon = id.lastIndex(of: ":") else { continue }
            let path = String(id[..<colon])
            let offsetStr = String(id[id.index(after: colon)...])
            guard let startOffset = Int(offsetStr) else { continue }
            let url = URL(fileURLWithPath: path)
            guard let program = controller.programs[url],
                  let text = controller.liveText(for: url)
            else { continue }
            for fs in program.featureSets {
                for s in fs.statements {
                    if s.span.start.offset == startOffset {
                        out.append((url, text,
                                    s.span.start.offset,
                                    s.span.end.offset))
                    }
                }
            }
        }
        return out.sorted { $0.2 < $1.2 }
    }

    private enum StatementMutation { case duplicate, delete }

    /// Splice a statement out of the source file (delete) or
    /// re-emit it just below (duplicate) by finding the line
    /// covering `node.lineHint` and operating on the matching
    /// AST statement's source span.
    private func mutateStatement(node: CanvasNode, mode: StatementMutation) {
        guard
            let url = controller.currentFile,
            let program = controller.programs[url],
            let text = controller.liveText(for: url)
        else { return }

        guard let span = SourceMutations.span(startingOnLine: node.lineHint,
                                              in: program)
        else { return }
        let range = span.start.offset ..< span.end.offset
        let updated: String?
        switch mode {
        case .delete:
            updated = SourceMutations.deletingStatement(in: text, span: range)
        case .duplicate:
            updated = SourceMutations.duplicatingStatement(in: text, span: range)
        }
        guard let updated else { return }
        applyStructuralEdit(updated, to: url)
    }

    /// Drag-end callback: persist this node's new `(x, y)` to the
    /// per-file `.aro.layout.json` sidecar so it survives a reload.
    private func persistNodePosition(_ id: CanvasNode.ID, to point: CGPoint) {
        guard let url = controller.currentFile else { return }
        var sidecar = LayoutSidecar.load(for: url)
        sidecar.nodes[id] = LayoutSidecar.NodePosition(
            x: Double(point.x), y: Double(point.y)
        )
        do {
            try sidecar.save(for: url)
        } catch {
            // A failed layout save loses node positions, breakpoints and
            // the pane mode without a word (#755).
            SolaroDiagnostics.shared.report("the canvas layout", error: error)
        }
        controller.noteSidecarWritten()
    }

    /// Apply an inline-editor edit by replacing the AROStatement's
    /// source span with `newStatementText`. The canvas node ID
    /// encodes the start offset (`"\(fileKey):\(offset)"`); we find
    /// the AST statement by matching that offset, then rewrite the
    /// file in place. SOLARO's existing file-change watcher picks
    /// the new content up and re-parses.
    private func applyNodeEdit(
        nodeID: CanvasNode.ID,
        newStatementText: String
    ) {
        guard let url = controller.currentFile,
              let program = controller.programs[url],
              let span = span(forNodeID: nodeID, in: program)
        else { return }
        guard let source = controller.liveText(for: url)
        else { return }
        let newSource = replacingStatement(
            in: source,
            byteRange: span.start.offset ..< span.end.offset,
            with: newStatementText
        )
        // saveAndReparse handles both the disk write and the undo
        // registration via its own setActionName — overriding it
        // here so the menu item reads "Undo Edit Statement" instead
        // of "Undo Edit <file>.aro" when the trigger was a canvas
        // apply rather than a free-form editor save.
        saveAndReparse(text: newSource, url: url)
        undoManager?.setActionName("Edit Statement")
        WorkspaceUndoRegistry.shared.noteUndoChange()
    }

    /// Resolve a canvas node ID (`"<file>:<offset>"`) to the AST
    /// statement span starting at that offset. Shared by the inline
    /// editor's apply path and the drag-reorder drop path.
    private func span(forNodeID nodeID: CanvasNode.ID,
                      in program: Program) -> SourceSpan? {
        SourceMutations.span(forNodeID: nodeID, in: program)
    }

    /// Drag-reorder drop (#376): move `source`'s statement so its
    /// lines sit immediately before / after `target`'s statement.
    /// The canvas already filters drops to same-FS siblings, but
    /// re-validate here so a stray call can't teleport a statement
    /// across feature sets. The whole rewrite lands as one undo
    /// step named "Move Action".
    private func moveStatement(source: CanvasNode,
                               target: CanvasNode,
                               before: Bool) {
        guard source.id != target.id,
              source.featureSetName == target.featureSetName,
              let url = controller.currentFile,
              let program = controller.programs[url],
              let text = controller.liveText(for: url),
              let sourceSpan = span(forNodeID: source.id, in: program),
              let targetSpan = span(forNodeID: target.id, in: program)
        else { return }
        guard let updated = StatementReorder.movingStatement(
            in: text,
            source: sourceSpan.start.offset ..< sourceSpan.end.offset,
            target: targetSpan.start.offset ..< targetSpan.end.offset,
            insertBefore: before
        ), updated != text else { return }
        // saveAndReparse registers the undo with its generic
        // "Edit <file>" name — override it so the Edit menu reads
        // "Undo Move Action" (same trick as applyNodeEdit).
        saveAndReparse(text: updated, url: url)
        undoManager?.setActionName("Move Action")
        WorkspaceUndoRegistry.shared.noteUndoChange()
    }

    /// Depth-first search for the statement whose `span.start.offset`
    /// matches. Handles AROStatement directly, plus recurses into
    /// ForEachLoop and RangeLoop bodies because their nested
    /// statements have spans of their own. Match suffixes (`:foreach`,
    /// `:range`) on the node ID would be needed to edit the *loop*
    /// header itself; for now those nodes don't render as
    /// directly-editable cards (the bracket pill is decorative).
    private func locateStatement(
        inStatements statements: [Statement],
        matching offset: Int
    ) -> SourceSpan? {
        SourceMutations.locateStatement(in: statements, matching: offset)
    }

    /// "Auto Layout" callback fired by the canvas's right-click
    /// menu — wipes every persisted node position from the sidecar
    /// so the next `canvasGraph` rebuild falls back to
    /// `StackLayout.place()` defaults. The CanvasView additionally
    /// clears its live drag state, so the user sees the re-flow
    /// immediately without a reload.
    private func resetLayoutSidecar() {
        guard let url = controller.currentFile else { return }
        var sidecar = LayoutSidecar.load(for: url)
        sidecar.nodes.removeAll()
        do {
            try sidecar.save(for: url)
        } catch {
            // A failed layout save loses node positions, breakpoints and
            // the pane mode without a word (#755).
            SolaroDiagnostics.shared.report("the canvas layout", error: error)
        }
        controller.noteSidecarWritten()
    }

    // MARK: - Split

    @ViewBuilder
    private var splitMode: some View {
        HStack(spacing: 0) {
            splitLeftPane
                .frame(width: splitLeftWidth)
                .clipped()
            splitDivider
            if let url = controller.currentFile {
                AROCodeEditor(
                    text: editableBinding(for: url),
                    currentLine: currentLineBinding,
                    currentColumn: currentColumnBinding,
                    breakpoints: breakpointsBinding,
                    breakpointConfigs: breakpointConfigsBinding.wrappedValue,
                    onEditBreakpoint: { editingBreakpoint = EditingBreakpoint(id: $0) },
                    pausedLine: controller.pausedLine,
                    pauseSymbols: controller.pauseSymbols,
                    language: editorLanguage(for: url),
                    isEditable: !LargeFilePolicy.isLarge(url),
                    onSave: { saveAndReparse(text: $0, url: url) },
                    requestGhost: ghostRequest(for: url),
                    requestAI: aiRequest(for: url),
                    acceptGhost: ghostAccept(for: url),
                    expandSnippet: snippetExpand(for: url),
                    caretMoveTick: controller.caretMoveTick,
                    findSelection: controller.editorFindSelection,
                    findSelectionTick: controller.editorFindSelectionTick,
                    lastExecutedAt: controller.lastExecutedAt.inFile(url),
                    executionTick: controller.executionTick,
                    testMarkers: testGutterMarkers(for: url),
                    bufferEdit: controller.pendingBufferEdit.flatMap {
                        $0.url == url.standardizedFileURL ? $0 : nil
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topTrailing) {
                    if controller.editorFindActive {
                        EditorFindBar(
                            controller: controller,
                            fileText: {
                                // Live buffer, not disk (GitLab #535)
                                // — find has to match what's on
                                // screen.
                                controller.liveText(for: url) ?? ""
                            }
                        )
                        .padding(.top, SolaroSpace.s)
                        .padding(.trailing, SolaroSpace.m)
                        .transition(.move(edge: .top)
                                    .combined(with: .opacity))
                    }
                }
            }
        }
    }

    /// Vertical drag handle between the canvas and editor in split
    /// mode. Replaces `HSplitView`'s built-in divider — see the
    /// `splitLeftWidth` comment for why.
    private var splitDivider: some View {
        Rectangle()
            .fill(SolaroColor.divider)
            .frame(width: 1)
            .overlay {
                // Wider invisible hit target so the user doesn't
                // have to land the cursor on a 1pt line.
                Color.clear
                    .frame(width: 6)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            NSCursor.resizeLeftRight.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if splitDragStartWidth == nil {
                                    splitDragStartWidth = splitLeftWidth
                                }
                                let start = splitDragStartWidth ?? splitLeftWidth
                                let proposed = start + value.translation.width
                                splitLeftWidth = min(
                                    splitLeftMax,
                                    max(splitLeftMin, proposed)
                                )
                            }
                            .onEnded { _ in
                                splitDragStartWidth = nil
                            }
                    )
            }
    }

    /// Picks the canvas-side view for split mode based on the
    /// current file: OpenAPI graph for openapi.yaml, ARO action
    /// graph otherwise. Previously this hardcoded `CanvasView`,
    /// which left the OpenAPI graph reachable only in canvas-only
    /// mode and broke split editing on openapi.yaml.
    @ViewBuilder
    private var splitLeftPane: some View {
        if let url = controller.currentFile, isOpenAPIFile(url) {
            openAPICanvas(for: url)
        } else if let url = controller.currentFile,
                  StoreFile.isStoreFile(url) {
            // A store file is a table (#766). Editing ARO-0073 seed
            // data by hand in a YAML pane is the pre-IDE experience.
            StoreFileView(url: url, text: editableBinding(for: url))
        } else {
            CanvasView(
                controller: controller,
                graph: canvasGraph,
                persistPosition: persistNodePosition(_:to:),
                currentLine: currentLineBinding,
                pausedLine: controller.pausedLine,
                pauseSymbols: controller.pauseSymbols,
                lastExecutedAt:
                    controller.lastExecutedAt.inFile(controller.currentFile),
                lastExecutedAtPerFeatureSet:
                    controller.lastExecutedAtPerFeatureSet,
                errorLines:
                    controller.errorLines.inFile(controller.currentFile),
                repositoryValues: controller.repositoryValues,
                repositoryHistory: controller.repositoryHistory,
                repositoryRecords: controller.repositoryRecords,
                breakpointLines: breakpointsBinding.wrappedValue,
                onActionDrop: { template, point in
                    insertDroppedAction(template: template, at: point)
                },
                onNodeContextAction: { action, node in
                    handleNodeContextAction(action, node: node)
                },
                resetLayout: { resetLayoutSidecar() },
                requestCreateFeatureSet: { showCreateFeatureSetSheet = true },
                applyNodeEdit: { nodeID, newStatementText in
                    applyNodeEdit(nodeID: nodeID,
                                  newStatementText: newStatementText)
                },
                onReorderStatement: { source, target, half in
                    moveStatement(source: source, target: target,
                                  before: half == .above)
                }
            )
            .onAppear {
                // Hand the same write-back path to the Inspector
                // so its editable "Selected Statement" form can
                // save through the canvas's apply pipeline.
                controller.nodeEditApply = { nodeID, text in
                    applyNodeEdit(nodeID: nodeID,
                                  newStatementText: text)
                }
            }
        }
    }

    private func isOpenAPIFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name == "openapi.yaml" || name == "openapi.yml"
    }

    @ViewBuilder
    private var mapMode: some View {
        let map = ProjectMap.build(from: controller.allPrograms)
        ProjectMapView(
            map: map,
            testResults: controller.testResults,
            activity: controller.projectMapActivity
        ) { node in
            // Phase 10: locate which source file declares this
            // feature set and switch to it. The text editor's
            // scroll-to-feature-set position lands as a follow-up.
            if let url = sourceURL(for: node.featureSetName) {
                controller.openFile(url)
                controller.setPaneMode(.text)
            }
        }
    }

    private func sourceURL(for featureSetName: String) -> URL? {
        guard let model = controller.model else { return nil }
        for url in model.sourceFiles {
            if let program = controller.programs[url],
               program.featureSets.contains(where: { $0.name == featureSetName }) {
                return url
            }
        }
        return nil
    }

    // MARK: - Helpers

    private func emptyPane(_ text: String) -> some View {
        VStack(spacing: SolaroSpace.s) {
            Image(systemName: controller.paneMode.symbol)
                .font(.system(size: 56, weight: .ultraLight))
                .foregroundStyle(SolaroColor.textTertiary)
            Text(controller.paneMode.label)
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(SolaroColor.textSecondary)
            Text(text)
                .font(SolaroFont.caption)
                .foregroundStyle(SolaroColor.textTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
