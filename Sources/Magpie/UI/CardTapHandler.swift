import Foundation
import SwiftUI
import UniformTypeIdentifiers
import Observation

/// Per-layout state for manual double-click detection.
///
/// `class` (reference type) on purpose — SwiftUI's `@State` of a struct does
/// not always preserve mutations made through an `inout` parameter from a
/// closure (the closure may capture a stale snapshot). With a class, every
/// caller mutates the same instance, and SwiftUI doesn't need to publish
/// changes for our use (we don't read this from the body).
@MainActor
final class TapState {
    var lastTapAt: Date = .distantPast
    var lastTapIndex: Int = -1
}

/// Single-click vs double-click resolution without paying SwiftUI's
/// `onTapGesture(count: 2)` arbitration delay (which can take 250-500 ms,
/// far longer than the user's perception of "instant").
///
/// Strategy: every tap fires `.onTapGesture(count: 1)` immediately. We
/// remember `(time, index)` of the last tap. If the next tap on the same card
/// arrives within `doubleTapWindow`, it counts as a double click and we
/// trigger paste. Otherwise it's a single click — focus the card.
///
/// Side effect: the first click of a double-click sequence DOES fire the
/// single-click branch (focus shifts). Then paste happens. Visually fine.
@MainActor
func handleTap(
    index: Int,
    viewModel: ClipsViewModel,
    state: TapState
) {
    let doubleTapWindow: TimeInterval = 0.3
    let now = Date()

    // Same card tapped twice within the window → double click → paste.
    if state.lastTapIndex == index,
       now.timeIntervalSince(state.lastTapAt) < doubleTapWindow {
        NSLog("[tap] double click on index=%d → paste", index)
        viewModel.requestPaste(at: index)
        state.lastTapAt = .distantPast
        state.lastTapIndex = -1
        return
    }

    // Single click — focus immediately.
    NSLog("[tap] single click on index=%d", index)
    if viewModel.detailPaneVisible {
        viewModel.focusedIndex = index
    } else {
        withAnimation(.easeOut(duration: 0.18)) {
            viewModel.focusAndShowDetail(at: index)
        }
    }

    state.lastTapAt = now
    state.lastTapIndex = index
}

private extension UTType {
    static let magpiePinnedClip = UTType(exportedAs: "com.sanwan.magpie.pinned-clip")
}

private struct PinnedClipDragPayload: Codable {
    let id: String
    let session: String
}

enum PinnedDropZone: Equatable {
    case before, after, merge

    static func at(_ point: CGPoint, size: CGSize, horizontal: Bool) -> PinnedDropZone {
        let extent = max(1, horizontal ? size.width : size.height)
        let ratio = (horizontal ? point.x : point.y) / extent
        if ratio < 0.24 { return .before }
        if ratio > 0.76 { return .after }
        return .merge
    }
}

@MainActor @Observable
final class FavoriteDropState {
    private(set) var zone: PinnedDropZone?
    private(set) var mergeReady = false
    @ObservationIgnored private var dwell: Task<Void, Never>?

    func hover(_ zone: PinnedDropZone) {
        guard self.zone != zone else { return }
        clear()
        self.zone = zone
        if zone == .merge {
            dwell = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                guard !Task.isCancelled, self?.zone == .merge else { return }
                self?.mergeReady = true
            }
        }
    }

    func clear() { dwell?.cancel(); dwell = nil; zone = nil; mergeReady = false }
}

@MainActor
struct PinnedClipMergeInteraction: ViewModifier {
    let clip: ClipCardItem
    let viewModel: ClipsViewModel
    var cornerRadius: CGFloat = 10

    @State private var size: CGSize = .zero
    @State private var hover = FavoriteDropState()
    @Environment(\.colorScheme) private var colorScheme
    private let settings = SettingsStore.shared

    private var horizontal: Bool { viewModel.activeLayout != .stack }

    @ViewBuilder
    func body(content: Content) -> some View {
        if viewModel.pinnedOnly && clip.pinned {
            content
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius))
                .background {
                    GeometryReader { geometry in
                        Color.clear.onAppear { size = geometry.size }
                            .onChange(of: geometry.size) { _, value in size = value }
                    }.allowsHitTesting(false)
                }
                .onDrag {
                    guard !viewModel.isMergingClips else { return NSItemProvider() }
                    let session = viewModel.startPinnedDrag(clip.id)
                    let data = try? JSONEncoder().encode(PinnedClipDragPayload(id: clip.id, session: session))
                    let provider = NSItemProvider()
                    provider.registerDataRepresentation(forTypeIdentifier: UTType.magpiePinnedClip.identifier,
                                                        visibility: .ownProcess) { completion in
                        completion(data, nil)
                        return nil
                    }
                    return provider
                }
                .onDrop(of: [UTType.magpiePinnedClip.identifier], delegate: FavoriteDropDelegate(
                    targetID: clip.id, size: size, horizontal: horizontal, state: hover, viewModel: viewModel
                ))
                .overlay { dropIndicator.allowsHitTesting(false) }
                .contextMenu { FavoriteItemMenu(clip: clip, viewModel: viewModel) }
                .onDisappear { hover.clear() }
                .onChange(of: viewModel.dragSession) { _, session in if session == nil { hover.clear() } }
        } else {
            content
        }
    }

    @ViewBuilder
    private var dropIndicator: some View {
        let accent = settings.flavor.tokens(for: colorScheme).accent
        if let zone = hover.zone {
            if zone == .merge {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(accent.opacity(0.12))
                    .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(accent, lineWidth: 2))
                    .overlay {
                        Text(hover.mergeReady
                             ? settings.language.pick(zh: "松开合并 · 保留备注", en: "Release to merge · keep notes")
                             : settings.language.pick(zh: "稍停以合并", en: "Hold to merge"))
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                    }
            } else {
                let alignment: Alignment = horizontal
                    ? (zone == .before ? .leading : .trailing)
                    : (zone == .before ? .top : .bottom)
                Color.clear.overlay(alignment: alignment) {
                    Capsule().fill(accent)
                        .frame(width: horizontal ? 3 : nil, height: horizontal ? nil : 3)
                }
            }
        } else if viewModel.mergeSourceID == clip.id {
            RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(accent, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
    }
}

@MainActor
private struct FavoriteDropDelegate: DropDelegate {
    let targetID: String
    let size: CGSize
    let horizontal: Bool
    let state: FavoriteDropState
    let viewModel: ClipsViewModel

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [UTType.magpiePinnedClip.identifier])
            && viewModel.pinnedOnly && !viewModel.isMergingClips
            && viewModel.draggingClipID != nil && viewModel.draggingClipID != targetID
    }

    func dropEntered(info: DropInfo) { update(info) }
    func dropExited(info: DropInfo) { state.clear() }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: state.zone == nil ? .forbidden : .move)
    }

    private func update(_ info: DropInfo) {
        guard validateDrop(info: info), let source = viewModel.draggingClipID else { state.clear(); return }
        let zone = PinnedDropZone.at(info.location, size: size, horizontal: horizontal)
        if zone == .merge {
            guard viewModel.canMergePinnedClip(sourceID: source, into: targetID) else { state.clear(); return }
        } else if !viewModel.canReorderFavorites { state.clear(); return }
        state.hover(zone)
    }

    func performDrop(info: DropInfo) -> Bool {
        update(info)
        guard let zone = state.zone, zone != .merge || state.mergeReady,
              let sourceID = viewModel.draggingClipID, let session = viewModel.dragSession,
              let provider = info.itemProviders(for: [UTType.magpiePinnedClip.identifier]).first else {
            state.clear()
            return false
        }
        state.clear()
        provider.loadDataRepresentation(forTypeIdentifier: UTType.magpiePinnedClip.identifier) { data, _ in
            let payload = data.flatMap { try? JSONDecoder().decode(PinnedClipDragPayload.self, from: $0) }
            Task { @MainActor in
                guard payload?.id == sourceID, payload?.session == session, viewModel.dragSession == session else { return }
                if zone == .merge { viewModel.mergePinnedClip(sourceID: sourceID, into: targetID) }
                else { viewModel.movePinnedClip(sourceID: sourceID, relativeTo: targetID, after: zone == .after) }
                viewModel.cancelPinnedDrag()
            }
        }
        return true
    }
}

struct FavoriteItemMenu: View {
    let clip: ClipCardItem
    let viewModel: ClipsViewModel
    private let settings = SettingsStore.shared

    var body: some View {
        Button(settings.language.pick(zh: "上移", en: "Move up")) { viewModel.moveFavorite(clip.id, offset: -1) }
            .disabled(!viewModel.canReorderFavorites || viewModel.clips.first?.id == clip.id)
        Button(settings.language.pick(zh: "下移", en: "Move down")) { viewModel.moveFavorite(clip.id, offset: 1) }
            .disabled(!viewModel.canReorderFavorites || viewModel.clips.last?.id == clip.id)
        if clip.type == .text || clip.type == .code {
            Menu(settings.language.pick(zh: "合并到…", en: "Merge into…")) {
                ForEach(viewModel.mergeCandidates(excluding: clip.id)) { target in
                    Button(target.title ?? target.previewText.map { String($0.prefix(40)) } ?? target.type.rawValue) {
                        viewModel.mergePinnedClip(sourceID: clip.id, into: target.id)
                    }
                }
            }.disabled(viewModel.isMergingClips)
        }
        if clip.groupCount > 1 {
            Button(settings.language.pick(zh: "全部拆分", en: "Split all")) { viewModel.splitGroup(clip.id) }
                .disabled(viewModel.isMergingClips)
        }
    }
}
