import SwiftUI
import UniformTypeIdentifiers
import Observation

struct FavoriteCollectionActions: View {
    let clip: ClipDisplayItem
    let viewModel: ClipsViewModel
    private let settings = SettingsStore.shared

    var body: some View {
        HStack(spacing: 8) {
            if clip.type == .text || clip.type == .code {
                Menu(settings.language.pick(zh: "合并到…", en: "Merge into…")) {
                    ForEach(viewModel.mergeCandidates(excluding: clip.id)) { target in
                        Button(target.title ?? target.type.rawValue) {
                            viewModel.mergePinnedClip(sourceID: clip.id, into: target.id)
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!viewModel.pinnedOnly || viewModel.mergeCandidates(excluding: clip.id).isEmpty)
            }
            if clip.isGroup {
                Button(settings.language.pick(zh: "全部拆分", en: "Split all")) { viewModel.splitGroup(clip.id) }
                    .help(settings.language.pick(zh: "恢复每部分正文和备注（⌘⇧U）", en: "Restore each part and its notes (⌘⇧U)"))
            }
            Spacer(minLength: 0)
            Button { viewModel.moveFavorite(clip.id, offset: -1) } label: { Image(systemName: "chevron.up") }
                .help(settings.language.pick(zh: "收藏上移（⌥↑）", en: "Move up (⌥↑)"))
                .disabled(!viewModel.canReorderFavorites || viewModel.clips.first?.id == clip.id)
            Button { viewModel.moveFavorite(clip.id, offset: 1) } label: { Image(systemName: "chevron.down") }
                .help(settings.language.pick(zh: "收藏下移（⌥↓）", en: "Move down (⌥↓)"))
                .disabled(!viewModel.canReorderFavorites || viewModel.clips.last?.id == clip.id)
        }
        .font(.system(size: 10.5))
        .buttonStyle(.borderless)
        .disabled(viewModel.isMergingClips)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }
}

struct FavoriteGroupPreview: View {
    let clip: ClipDisplayItem
    var viewModel: ClipsViewModel? = nil
    var onNoteEditingChanged: (Bool) -> Void = { _ in }
    @State private var combined = false
    @State private var editingPart: ClipGroupDisplayPart?
    @State private var noteDraft = ""
    @State private var partDrag = FavoritePartDragState()
    private let settings = SettingsStore.shared

    private var editable: Bool { clip.pinned && viewModel != nil && viewModel?.isMergingClips != true }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker(settings.language.pick(zh: "预览方式", en: "Preview"), selection: $combined) {
                    Text(settings.language.pick(zh: "分段与备注", en: "Parts & notes")).tag(false)
                    Text(settings.language.pick(zh: "合并正文", en: "Combined text")).tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                if editable {
                    Menu {
                        ForEach(Array(clip.parts.enumerated()), id: \.element.id) { index, part in
                            Menu(partTitle(part)) {
                                Button(settings.language.pick(zh: "编辑备注", en: "Edit note")) { edit(part) }
                                Button(settings.language.pick(zh: "移出此项", en: "Detach part")) { viewModel?.splitGroup(clip.id, partID: part.id) }
                                Button(settings.language.pick(zh: "向前移动", en: "Move earlier")) { move(part, index: index, offset: -1) }.disabled(index == 0)
                                Button(settings.language.pick(zh: "向后移动", en: "Move later")) { move(part, index: index, offset: 1) }.disabled(index == clip.parts.count - 1)
                            }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    .help(settings.language.pick(zh: "成员操作（⌘⇧I）", en: "Part actions (⌘⇧I)"))
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)

            if combined {
                DetailTextPreview(clipID: clip.id, source: fullText(clip))
                Text(settings.language.pick(zh: "备注单独保存，不混入复制的正文", en: "Notes stay separate from copied text"))
                    .font(.system(size: 10)).foregroundStyle(.secondary).padding(.bottom, 8)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(Array(clip.parts.enumerated()), id: \.element.id) { index, part in
                            FavoritePartView(part: part, number: index + 1, editable: editable,
                                             isFirst: index == 0, isLast: index == clip.parts.count - 1,
                                             onEdit: { edit(part) },
                                             onDetach: { viewModel?.splitGroup(clip.id, partID: part.id) },
                                             onMove: { move(part, index: index, offset: $0) })
                                .modifier(FavoritePartDragInteraction(groupID: clip.id, partID: part.id,
                                                                     state: partDrag, viewModel: viewModel,
                                                                     enabled: editable))
                            if index < clip.parts.count - 1 { Divider() }
                        }
                    }.padding(.horizontal, 16).padding(.vertical, 10)
                }
            }
        }
        .popover(item: $editingPart) { part in
            PinnedNoteEditor(note: $noteDraft, onCancel: { editingPart = nil }, onSave: {
                viewModel?.updateGroupPartNote(groupID: clip.id, partID: part.id, note: noteDraft)
                editingPart = nil
            }).frame(width: 280, height: 190)
        }
        .onChange(of: editingPart?.id) { _, id in onNoteEditingChanged(id != nil) }
        .onChange(of: clip.id) { _, _ in combined = false; editingPart = nil; partDrag.clear() }
        .onDisappear { onNoteEditingChanged(false); partDrag.clear() }
    }

    private func edit(_ part: ClipGroupDisplayPart) { noteDraft = part.clip.note; editingPart = part }

    private func move(_ part: ClipGroupDisplayPart, index: Int, offset: Int) {
        guard clip.parts.indices.contains(index + offset) else { return }
        viewModel?.moveGroupPart(groupID: clip.id, partID: part.id,
                                relativeTo: clip.parts[index + offset].id, after: offset > 0)
    }

    private func partTitle(_ part: ClipGroupDisplayPart) -> String {
        displayTitle(for: part.clip, language: settings.language)
    }
}

private struct FavoritePartView: View {
    let part: ClipGroupDisplayPart
    let number: Int
    let editable: Bool
    let isFirst: Bool
    let isLast: Bool
    let onEdit: () -> Void
    let onDetach: () -> Void
    let onMove: (Int) -> Void
    @State private var expanded = false
    @Environment(\.colorScheme) private var colorScheme
    private let settings = SettingsStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                Text(String(format: "%02d", number)).monospacedDigit().foregroundStyle(.secondary)
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    Text(displayTitle(for: part.clip, language: settings.language)).fontWeight(.medium).lineLimit(1)
                }
                .foregroundStyle(.primary)
                .help(settings.language.pick(zh: expanded ? "收起正文" : "展开完整正文", en: expanded ? "Collapse text" : "Expand full text"))
                Spacer(minLength: 0)
                if editable {
                    Button { onMove(-1) } label: { Image(systemName: "chevron.up") }.disabled(isFirst)
                        .help(settings.language.pick(zh: "组合内向前移动", en: "Move part earlier"))
                    Button { onMove(1) } label: { Image(systemName: "chevron.down") }.disabled(isLast)
                        .help(settings.language.pick(zh: "组合内向后移动", en: "Move part later"))
                    Button(action: onDetach) { Image(systemName: "arrow.up.right.square") }
                        .help(settings.language.pick(zh: "移出此项，正文和备注恢复到独立收藏", en: "Restore this part as an individual pinned clip"))
                }
            }.font(.system(size: 11))
            if expanded {
                DetailTextPreview(clipID: part.id, source: fullText(part.clip)).frame(height: 150)
                    .background(MagpieColors.blockBg(colorScheme)).clipShape(RoundedRectangle(cornerRadius: 6))
            }
            if !part.clip.note.isEmpty || editable {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "note.text").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(settings.language.pick(zh: "此项备注", en: "Part note") + (part.clip.app.map { " · " + shortAppLabel($0) } ?? ""))
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                        Text(part.clip.note.isEmpty ? settings.language.pick(zh: "暂无备注", en: "No note") : part.clip.note)
                            .font(.system(size: 11)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if editable {
                        Button(action: onEdit) { Image(systemName: "pencil") }
                            .help(settings.language.pick(zh: "编辑此项备注", en: "Edit this part's note"))
                    }
                }.padding(8).background(MagpieColors.blockBg(colorScheme)).clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }.buttonStyle(.borderless)
    }
}

private func fullText(_ clip: ClipDisplayItem) -> String {
    switch clip.preview {
    case .text(let body), .code(let body, _): return body
    default: return ""
    }
}

@MainActor @Observable
private final class FavoritePartDragState {
    var source: String?
    var session: String?
    func clear() { source = nil; session = nil }
}

private struct FavoritePartPayload: Codable {
    let groupID: String
    let partID: String
    let session: String
}

@MainActor
private struct FavoritePartDragInteraction: ViewModifier {
    let groupID: String
    let partID: String
    let state: FavoritePartDragState
    let viewModel: ClipsViewModel?
    let enabled: Bool
    @State private var size: CGSize = .zero
    @State private var after: Bool?
    private let typeID = "com.sanwan.magpie.pinned-clip"

    @ViewBuilder func body(content: Content) -> some View {
        if enabled, let viewModel {
            content.background {
                GeometryReader { g in Color.clear.onAppear { size = g.size }.onChange(of: g.size) { _, value in size = value } }
                    .allowsHitTesting(false)
            }
            .onDrag {
                viewModel.cancelPinnedDrag()
                let session = UUID().uuidString
                state.source = partID; state.session = session
                let data = try? JSONEncoder().encode(FavoritePartPayload(groupID: groupID, partID: partID, session: session))
                let provider = NSItemProvider()
                provider.registerDataRepresentation(forTypeIdentifier: typeID, visibility: .ownProcess) { completion in
                    completion(data, nil); return nil
                }
                return provider
            }
            .onDrop(of: [typeID], delegate: FavoritePartDropDelegate(groupID: groupID, targetID: partID,
                height: size.height, state: state, viewModel: viewModel, after: $after))
            .overlay(alignment: after == true ? .bottom : .top) {
                if after != nil { Capsule().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false) }
            }
        } else { content }
    }
}

@MainActor
private struct FavoritePartDropDelegate: DropDelegate {
    let groupID: String
    let targetID: String
    let height: CGFloat
    let state: FavoritePartDragState
    let viewModel: ClipsViewModel
    @Binding var after: Bool?
    private let typeID = "com.sanwan.magpie.pinned-clip"

    func validateDrop(info: DropInfo) -> Bool {
        !viewModel.isMergingClips && state.source != nil && state.source != targetID && info.hasItemsConforming(to: [typeID])
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else { after = nil; return DropProposal(operation: .forbidden) }
        after = info.location.y > height / 2
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { after = nil }
    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info), let source = state.source, let session = state.session,
              let provider = info.itemProviders(for: [typeID]).first else { return false }
        let insertAfter = info.location.y > height / 2
        after = nil
        provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
            let payload = data.flatMap { try? JSONDecoder().decode(FavoritePartPayload.self, from: $0) }
            Task { @MainActor in
                guard payload?.groupID == groupID, payload?.partID == source,
                      payload?.session == session, state.session == session else { return }
                viewModel.moveGroupPart(groupID: groupID, partID: source, relativeTo: targetID, after: insertAfter)
                state.clear()
            }
        }
        return true
    }
}
