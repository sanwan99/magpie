import Foundation
import Observation
import SwiftUI

/// View-side representation of a clip — one row in the panel layouts.
struct ClipDisplayItem: Identifiable, Equatable, Sendable {
    let id: String
    let type: ClipType
    let app: String?
    let createdAt: Date
    let pinned: Bool
    let note: String
    let title: String?
    let preview: PreviewContent
    let card: ClipCardItem
    let textCharacterCount: Int
    let codeLineCount: Int
    let parts: [ClipGroupDisplayPart]
    var isGroup: Bool { parts.count > 1 }

    var previewText: String? { card.previewText }

    init(id: String, type: ClipType, app: String?, createdAt: Date, pinned: Bool,
         note: String, title: String?, preview: PreviewContent, parts: [ClipGroupDisplayPart] = []) {
        self.id = id
        self.type = type
        self.app = app
        self.createdAt = createdAt
        self.pinned = pinned
        self.note = note
        self.title = title
        self.preview = preview
        self.parts = parts
        card = ClipCardItem(id: id, type: type, app: app, createdAt: createdAt, pinned: pinned,
                            hasNote: !note.isEmpty, title: title, preview: preview, groupCount: parts.count)
        switch preview {
        case .text(let body):
            textCharacterCount = body.count
            codeLineCount = 0
        case .code(let body, _):
            textCharacterCount = 0
            codeLineCount = Self.countCodeLines(in: body)
        default:
            textCharacterCount = 0
            codeLineCount = 0
        }
    }

    private static func countCodeLines(in body: String) -> Int {
        // Match the preview's Character("\n") separator. Swift treats CRLF as one distinct character.
        var lines = 1
        var previous: UInt8 = 0
        for byte in body.utf8 {
            if byte == UInt8(ascii: "\n"), previous != UInt8(ascii: "\r") { lines += 1 }
            previous = byte
        }
        return lines
    }

    enum PreviewContent: Equatable, Sendable {
        case text(String)
        case code(body: String, lang: String?)
        case url(URL, host: String?)
        case folder(path: String, items: Int)
        case file(path: String, kind: String, sizeKB: Int)
        case image(path: String, width: Int, height: Int, sizeKB: Int)
        case unsupported
    }
}

/// 卡片只持有有限长度的正文，减少滚动时的比较和排版开销。
struct ClipCardItem: Identifiable, Equatable, Sendable {
    private static let textLimit = 512
    let id: String
    let type: ClipType
    let app: String?
    let createdAt: Date
    let pinned: Bool
    let hasNote: Bool
    let groupCount: Int
    let title: String?
    let preview: ClipDisplayItem.PreviewContent

    init(id: String, type: ClipType, app: String?, createdAt: Date, pinned: Bool,
         hasNote: Bool, title: String?, preview: ClipDisplayItem.PreviewContent, groupCount: Int = 0) {
        self.id = id
        self.type = type
        self.app = app
        self.createdAt = createdAt
        self.pinned = pinned
        self.hasNote = hasNote
        self.groupCount = groupCount
        self.title = title
        switch preview {
        case .text(let body):
            self.preview = .text(String(body.prefix(Self.textLimit)))
        case .code(let body, let lang):
            self.preview = .code(body: String(body.prefix(Self.textLimit)), lang: lang)
        default:
            self.preview = preview
        }
    }

    var previewText: String? {
        switch preview {
        case .text(let body), .code(let body, _): return body
        default: return nil
        }
    }
}

struct ClipGroupDisplayPart: Identifiable, Equatable, Sendable {
    let id: String
    let clip: ClipDisplayItem
}

enum FocusNavigationDirection: Sendable {
    case left
    case right
    case up
    case down
}

extension ClipDisplayItem {
    init?(record: ClipRecord) {
        guard let type = ClipType(rawValue: record.type) else { return nil }
        let decoder = JSONDecoder()
        let preview: PreviewContent
        switch type {
        case .text:
            guard let p = try? decoder.decode(TextPayload.self, from: record.payload) else { return nil }
            preview = .text(p.body)
        case .code:
            guard let p = try? decoder.decode(CodePayload.self, from: record.payload) else { return nil }
            preview = .code(body: p.body, lang: p.lang)
        case .url:
            guard let p = try? decoder.decode(URLPayload.self, from: record.payload),
                  let url = URL(string: p.url) else { return nil }
            preview = .url(url, host: p.host)
        case .folder:
            guard let p = try? decoder.decode(FolderPayload.self, from: record.payload) else { return nil }
            preview = .folder(path: p.path, items: p.items)
        case .file:
            guard let p = try? decoder.decode(FilePayload.self, from: record.payload) else { return nil }
            preview = .file(path: p.path, kind: p.kind, sizeKB: p.sizeKB)
        case .image:
            guard let p = try? decoder.decode(ImagePayload.self, from: record.payload) else { return nil }
            preview = .image(path: p.path, width: p.width, height: p.height, sizeKB: p.sizeKB)
        }
        let members = record.groupParts.flatMap { try? decoder.decode([ClipGroupPart].self, from: $0) } ?? []
        let parts = members.compactMap { part -> ClipGroupDisplayPart? in
            guard part.original.groupParts == nil, let item = ClipDisplayItem(record: part.original) else { return nil }
            return ClipGroupDisplayPart(id: part.id, clip: item)
        }
        self.init(id: record.id, type: type, app: record.app, createdAt: record.createdAtDate,
                  pinned: record.pinned, note: record.note, title: record.title, preview: preview, parts: parts)
    }
}

/// MainActor-isolated `@Observable` view model.
///
/// Uses the macOS 14+ Observation framework instead of `ObservableObject` +
/// `@Published`. The key practical difference: SwiftUI tracks property access
/// per-keypath, so changing `focusedIndex` no longer invalidates the SearchField
/// or FilterRail — only views that actually read `focusedIndex` re-diff.
@MainActor
@Observable
final class ClipsViewModel {
    // MARK: - Filtered results (read-only externally)

    private(set) var clips: [ClipDisplayItem] = []
    private(set) var totalClipCount: Int = 0

    // MARK: - Interactive state

    /// Free-text search. Each keystroke schedules a debounced apply (default 100 ms)
    /// to avoid hammering SQLite + re-rendering on every character.
    var searchInput: String = "" {
        didSet { scheduleDebouncedApply() }
    }
    /// Type pill selection. Applied immediately (single click, no debounce needed).
    var typeFilter: ClipType? = nil {
        didSet { refresh() }
    }
    /// Pinned-only toggle.
    var pinnedOnly: Bool = false {
        didSet {
            if !pinnedOnly { cancelPendingMerge() }
            refresh()
        }
    }

    private(set) var mergeSourceID: String?
    private(set) var isMergingClips = false
    var mergeError: String?
    private var lastCollectionChange: PinnedCollectionChange?
    private var lastCollectionFocusID: String?
    private(set) var draggingClipID: String?
    private(set) var dragSession: String?
    var collectionMessage: String?

    var canReorderFavorites: Bool {
        pinnedOnly && !isMergingClips && typeFilter == nil && searchInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canSplitFocused: Bool { !isMergingClips && focusedClip?.pinned == true && focusedClip?.isGroup == true }

    var canStartMerge: Bool {
        pinnedOnly && !isMergingClips && focusedClip.map(Self.isMergeable) == true
    }

    var canUndoMerge: Bool { lastCollectionChange != nil && !isMergingClips }

    // MARK: - Focus

    var focusedIndex: Int = 0

    /// Queue Mode — when ON, paste auto-advances focus to the next clip,
    /// matching prototype spec §05. Per-session (does not persist).
    var queueMode: Bool = false

    func toggleQueueMode() {
        queueMode.toggle()
    }

    /// Advance focus toward newer clips by one. Called after paste in Queue Mode.
    func advanceFocusForQueue() {
        guard !clips.isEmpty else { return }
        focusedIndex = min(clips.count - 1, focusedIndex + 1)
    }

    // MARK: - Layout preferences (persisted)

    /// The currently active panel layout. ⌘\ cycles. Persisted to UserDefaults.
    var activeLayout: ActiveLayout = .stripe {
        didSet {
            UserDefaults.standard.set(activeLayout.rawValue, forKey: Self.activeLayoutKey)
        }
    }

    /// Whether the right-side detail pane is shown. Space toggles.
    /// **不持久化** —— 每次启动默认关闭，让卡片 stripe 占满 body 宽度；
    /// 想看 detail 时按 Space 临时打开，关闭面板后状态丢弃。
    /// （之前持久化导致用户开过一次后每次启动都自动展开。）
    var detailPaneVisible: Bool = false

    /// Owned by `PanelController`. Called when the UI requests a paste.
    @ObservationIgnored
    var onPasteRequest: (() -> Void)?

    @ObservationIgnored
    private var debounceTask: Task<Void, Never>?
    @ObservationIgnored
    private var refreshTask: Task<Void, Never>?
    @ObservationIgnored
    private var lastSearchRevision: ClipRepository.SearchRevision?
    @ObservationIgnored
    private let debounceInterval: Duration = .milliseconds(100)
    @ObservationIgnored
    private let repository: ClipRepository
    @ObservationIgnored
    private let limit: Int

    @ObservationIgnored
    private static let activeLayoutKey = "magpie.activeLayout"

    @ObservationIgnored
    private var gridColumnCount: Int = 1

    init(repository: ClipRepository, limit: Int = 200) {
        self.repository = repository
        self.limit = limit

        // Restore persisted layout preferences before refresh — so initial
        // render uses the user's last choice instead of the default.
        // detailPaneVisible 故意不恢复：每次启动都从 false 开始。
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: Self.activeLayoutKey),
           let restored = ActiveLayout(rawValue: raw) {
            self.activeLayout = restored
        }
        // 清掉历史 key（之前版本写入过的用户重启后还会被恢复 true）。
        defaults.removeObject(forKey: "magpie.detailPaneVisible")

        refresh()
    }

    // MARK: - Layout actions

    func cycleLayout() {
        activeLayout = activeLayout.next
    }

    func toggleDetailPane() {
        detailPaneVisible.toggle()
    }

    // MARK: - Refresh

    func refresh() {
        refresh(preferredFocusID: nil, preserveFocus: true)
    }

    /// Refresh used when the panel is summoned. A newly copied clip should be
    /// the visible/focused default instead of leaving the user at an old
    /// scroll position from a previous panel session.
    func refreshForPanelShow() {
        refresh(preferredFocusID: nil, preserveFocus: false)
    }

    private struct RefreshUpdate: Sendable {
        let revision: ClipRepository.SearchRevision?
        let totalCount: Int
        let changedClips: [ClipDisplayItem]?
    }

    private func refresh(preferredFocusID: String?, preserveFocus: Bool) {
        refreshTask?.cancel()

        let query = currentQuery()
        let focusID = preferredFocusID ?? (preserveFocus ? focusedClip?.id : nil)
        let previousItems = clips
        let previousRevision = lastSearchRevision
        let repository = self.repository
        let limit = self.limit

        refreshTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try Task.checkCancellation()
                let page = try repository.searchIfChanged(query, limit: limit, since: previousRevision)
                let update = try page.map { page in
                    let items = try page.records.compactMap { record in
                        try Task.checkCancellation()
                        return ClipDisplayItem(record: record)
                    }
                    return RefreshUpdate(revision: page.totalCount == nil ? nil : page.revision,
                                         totalCount: page.totalCount ?? items.count,
                                         changedClips: items == previousItems ? nil : items)
                }
                await self?.applyRefresh(update, focusID: focusID, preserveFocus: preserveFocus)
            } catch is CancellationError {
                return
            } catch {
                DiagnosticLog.failure("ui.refresh", error: error)
            }
        }
    }

    private func applyRefresh(_ update: RefreshUpdate?, focusID: String?, preserveFocus: Bool) {
        guard !Task.isCancelled else { return }
        if let update {
            lastSearchRevision = update.revision
            if let items = update.changedClips { clips = items }
            if totalClipCount != update.totalCount { totalClipCount = update.totalCount }
        }
        if let sourceID = mergeSourceID, !clips.contains(where: { $0.id == sourceID && Self.isMergeable($0) }) {
            cancelPendingMerge()
        }
        if preserveFocus, let focusID, let index = clips.firstIndex(where: { $0.id == focusID }) {
            if focusedIndex != index { focusedIndex = index }
        } else if !preserveFocus || focusedIndex >= clips.count {
            if focusedIndex != 0 { focusedIndex = 0 }
        }
    }

    private func scheduleDebouncedApply() {
        debounceTask?.cancel()
        refreshTask?.cancel() // Do not publish old results during the debounce window.
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: self?.debounceInterval ?? .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.refresh()
        }
    }

    /// Reset to "no filter, no search" — Esc cascade calls this.
    func clearFiltersAndSearch() {
        debounceTask?.cancel()
        searchInput = ""
        typeFilter = nil
        pinnedOnly = false
    }

    private func currentQuery() -> SearchQuery {
        var query = SearchQueryParser.parse(searchInput, pinnedOnly: pinnedOnly)
        if let t = typeFilter {
            query.typeFilters.append(t)
        }
        return query
    }

    // MARK: - Pin toggle

    func toggleFocusedPin() {
        guard !isMergingClips, let clip = focusedClip else { return }
        let targetId = clip.id
        let repository = self.repository
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result<Void, Error> {
                    try repository.togglePin(clipId: targetId)
                }
            }.value

            guard let self else { return }
            switch result {
            case .success:
                self.refresh(preferredFocusID: targetId, preserveFocus: true)
            case .failure(let error):
                DiagnosticLog.failure("ui.togglePin", error: error)
            }
        }
    }

    func updateFocusedNote(_ note: String) {
        guard !isMergingClips, let clip = focusedClip else { return }
        let targetId = clip.id
        guard !clip.isGroup else { return }
        let repository = self.repository
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result<Void, Error> {
                    try repository.updateNote(clipId: targetId, note: note)
                }
            }.value

            guard let self else { return }
            switch result {
            case .success:
                self.refresh(preferredFocusID: targetId, preserveFocus: true)
            case .failure(let error):
                DiagnosticLog.failure("ui.updateNote", error: error)
            }
        }
    }

    // MARK: - Merge pinned clips

    private static func isMergeable(_ clip: ClipDisplayItem) -> Bool {
        clip.pinned && (clip.type == .text || clip.type == .code)
    }

    func canMergePinnedClip(sourceID: String, into targetID: String) -> Bool {
        guard pinnedOnly, !isMergingClips, sourceID != targetID,
              let source = clips.first(where: { $0.id == sourceID }),
              let target = clips.first(where: { $0.id == targetID }) else { return false }
        return Self.isMergeable(source) && Self.isMergeable(target)
    }

    func handleMergeShortcut() {
        guard canStartMerge, let targetID = focusedClip?.id else { return }
        if let sourceID = mergeSourceID {
            if sourceID == targetID {
                cancelPendingMerge()
            } else {
                mergePinnedClip(sourceID: sourceID, into: targetID)
            }
        } else {
            mergeSourceID = targetID
        }
    }

    func cancelPendingMerge() {
        mergeSourceID = nil
    }

    func prepareMerge(sourceID: String) {
        guard pinnedOnly, !isMergingClips, clips.contains(where: { $0.id == sourceID && Self.isMergeable($0) }) else { return }
        mergeSourceID = sourceID
    }

    func mergeCandidates(excluding id: String) -> [ClipCardItem] {
        clips.filter { $0.id != id && Self.isMergeable($0) }.map(\.card)
    }

    @discardableResult
    func mergePinnedClip(sourceID: String, into targetID: String) -> Bool {
        guard canMergePinnedClip(sourceID: sourceID, into: targetID) else { return false }
        let repository = self.repository
        performCollectionChange(message: localized("已合并，正文和备注均已保留", "Merged with all notes preserved")) {
            try repository.mergePinned(sourceID: sourceID, into: targetID).change
        }
        return true
    }

    func splitGroup(_ id: String, partID: String? = nil) {
        guard !isMergingClips, clips.contains(where: { $0.id == id && $0.pinned && $0.isGroup }) else { return }
        let repository = self.repository
        performCollectionChange(message: localized("已恢复为独立收藏，备注一并保留", "Restored as individual pinned clips, with notes")) {
            try repository.splitPinnedGroup(groupID: id, partID: partID)
        }
    }

    func splitFocusedGroup() {
        guard canSplitFocused, let id = focusedClip?.id else { return }
        splitGroup(id)
    }

    @discardableResult
    func movePinnedClip(sourceID: String, relativeTo targetID: String, after: Bool) -> Bool {
        guard canReorderFavorites, sourceID != targetID,
              clips.contains(where: { $0.id == sourceID && $0.pinned }),
              clips.contains(where: { $0.id == targetID && $0.pinned }) else { return false }
        let repository = self.repository
        performCollectionChange(message: localized("收藏顺序已保存", "Pinned order saved")) {
            try repository.movePinned(sourceID: sourceID, relativeTo: targetID, after: after)
        }
        return true
    }

    func moveFavorite(_ id: String, offset: Int) {
        guard canReorderFavorites, let index = clips.firstIndex(where: { $0.id == id }),
              clips.indices.contains(index + offset) else { return }
        movePinnedClip(sourceID: id, relativeTo: clips[index + offset].id, after: offset > 0)
    }

    func moveFocusedFavorite(offset: Int) {
        guard let id = focusedClip?.id else { return }
        moveFavorite(id, offset: offset)
    }

    func updateGroupPartNote(groupID: String, partID: String, note: String) {
        guard !isMergingClips else { return }
        let repository = self.repository
        performCollectionChange(message: localized("此项备注已保存", "Part note saved")) {
            try repository.updatePinnedPartNote(groupID: groupID, partID: partID, note: note)
        }
    }

    func moveGroupPart(groupID: String, partID: String, relativeTo targetPartID: String, after: Bool) {
        guard !isMergingClips else { return }
        let repository = self.repository
        performCollectionChange(message: localized("组合内顺序已保存", "Part order saved")) {
            try repository.movePinnedPart(groupID: groupID, partID: partID, relativeTo: targetPartID, after: after)
        }
    }

    func startPinnedDrag(_ id: String) -> String {
        draggingClipID = id
        let session = UUID().uuidString
        dragSession = session
        return session
    }

    func cancelPinnedDrag() { draggingClipID = nil; dragSession = nil }

    private func performCollectionChange(message: String,
                                         action: @escaping @Sendable () throws -> PinnedCollectionChange) {
        guard !isMergingClips else { return }
        isMergingClips = true
        mergeError = nil
        refreshTask?.cancel()
        let previousFocusID = focusedClip?.id
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try action() } }.value
            guard let self else { return }
            self.isMergingClips = false
            self.cancelPinnedDrag()
            switch result {
            case .success(let change):
                self.lastCollectionChange = change
                self.lastCollectionFocusID = previousFocusID
                self.collectionMessage = message
                self.cancelPendingMerge()
                self.detailPaneVisible = true
                self.refresh(preferredFocusID: change.focusID, preserveFocus: true)
            case .failure(let error):
                DiagnosticLog.failure("ui.collectionChange", error: error)
                self.mergeError = self.localized("操作未完成。条目可能已改变，请刷新后重试。", "Could not complete the operation. Refresh the changed clips and try again.")
                self.refresh()
            }
        }
    }

    func undoLastMerge() {
        guard canUndoMerge, let change = lastCollectionChange else { return }
        isMergingClips = true
        mergeError = nil
        refreshTask?.cancel()
        let repository = self.repository
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try repository.undoCollectionChange(change) } }.value
            guard let self else { return }
            self.isMergingClips = false
            switch result {
            case .success:
                self.lastCollectionChange = nil
                self.collectionMessage = self.localized("已撤销上一步", "Last action undone")
                self.cancelPendingMerge()
                self.refresh(preferredFocusID: self.lastCollectionFocusID ?? change.focusID, preserveFocus: true)
            case .failure(let error):
                if error as? PinnedClipMergeError == .changedSinceMerge { self.lastCollectionChange = nil }
                self.mergeError = self.localized("记录已改变，无法撤销。当前内容保持不变。", "The clips have changed. Their current content was kept.")
                self.refresh()
            }
        }
    }

    private func localized(_ zh: String, _ en: String) -> String {
        SettingsStore.shared.language.pick(zh: zh, en: en)
    }

    // MARK: - Focus navigation

    func moveBack() {
        guard !clips.isEmpty else { return }
        focusedIndex = max(0, focusedIndex - 1)
    }

    func moveForward() {
        guard !clips.isEmpty else { return }
        focusedIndex = min(clips.count - 1, focusedIndex + 1)
    }

    func updateGridColumnCount(_ count: Int) {
        gridColumnCount = max(1, count)
    }

    func moveFocus(_ direction: FocusNavigationDirection) {
        guard !clips.isEmpty else { return }

        switch activeLayout {
        case .grid:
            moveGridFocus(direction)
        case .stripe, .stack:
            switch direction {
            case .left, .up:
                moveBack()
            case .right, .down:
                moveForward()
            }
        }
    }

    private func moveGridFocus(_ direction: FocusNavigationDirection) {
        switch direction {
        case .left:
            moveBack()
        case .right:
            moveForward()
        case .up:
            moveGridFocusVertically(rowDelta: -1)
        case .down:
            moveGridFocusVertically(rowDelta: 1)
        }
    }

    private func moveGridFocusVertically(rowDelta: Int) {
        let columns = max(1, gridColumnCount)
        let target = focusedIndex + rowDelta * columns
        guard target >= 0 else { return }

        if clips.indices.contains(target) {
            focusedIndex = target
            return
        }

        guard rowDelta > 0 else { return }
        let lastRowStart = ((clips.count - 1) / columns) * columns
        let sameColumnInLastRow = lastRowStart + (focusedIndex % columns)
        let clamped = min(sameColumnInLastRow, clips.count - 1)
        if clamped > focusedIndex {
            focusedIndex = clamped
        }
    }

    var focusedClip: ClipDisplayItem? {
        clips.indices.contains(focusedIndex) ? clips[focusedIndex] : nil
    }

    func clip(at index: Int) -> ClipDisplayItem? {
        clips.indices.contains(index) ? clips[index] : nil
    }

    func requestPaste(at index: Int) {
        guard clips.indices.contains(index) else { return }
        focusedIndex = index
        onPasteRequest?()
    }

    /// Single-click on a card: focus it AND open the detail pane (auto-show
    /// the user's intent). Arrow-key navigation deliberately does NOT do
    /// this — that path is for browsing without committing to detail view.
    func focusAndShowDetail(at index: Int) {
        guard clips.indices.contains(index) else { return }
        focusedIndex = index
        if !detailPaneVisible {
            detailPaneVisible = true
        }
    }
}
