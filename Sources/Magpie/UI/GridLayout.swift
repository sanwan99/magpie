import SwiftUI

/// Compact tile grid per spec §08.
/// `repeat(auto-fill, minmax(170px, 1fr))` — tiles flow to fill available width.
/// Best for visual content (images, folders) once those land in v0.3.
struct GridLayout: View {
    let viewModel: ClipsViewModel
    @State private var tapState = TapState()

    private static let minimumTileWidth: CGFloat = 170
    private static let maximumTileWidth: CGFloat = 220
    private static let columnSpacing: CGFloat = 8
    private static let horizontalPadding: CGFloat = 12

    private let columns = [
        GridItem(
            .adaptive(minimum: GridLayout.minimumTileWidth, maximum: GridLayout.maximumTileWidth),
            spacing: GridLayout.columnSpacing
        )
    ]

    var body: some View {
        GeometryReader { geometry in
            let columnCount = Self.columnCount(for: geometry.size.width)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVGrid(columns: columns, spacing: Self.columnSpacing) {
                        ForEach(Array(viewModel.clips.enumerated()), id: \.element.id) { index, clip in
                            GridTile(
                                clip: clip.card,
                                isFocused: index == viewModel.focusedIndex,
                                shortcutNumber: index < 9 ? index + 1 : nil
                            )
                                .id(clip.id)
                                .onTapGesture {
                                    handleTap(index: index, viewModel: viewModel, state: tapState)
                                }
                                .modifier(PinnedClipMergeInteraction(clip: clip.card, viewModel: viewModel))
                        }
                    }
                    .padding(Self.horizontalPadding)
                }
                .onAppear {
                    viewModel.updateGridColumnCount(columnCount)
                }
                .onChange(of: columnCount) { _, newColumnCount in
                    viewModel.updateGridColumnCount(newColumnCount)
                }
                .onChange(of: viewModel.focusedIndex) { _, newIndex in
                    guard let id = viewModel.clip(at: newIndex)?.id else { return }
                    proxy.scrollTo(id, anchor: nil)
                }
            }
        }
    }

    private static func columnCount(for width: CGFloat) -> Int {
        let contentWidth = max(0, width - horizontalPadding * 2)
        let count = Int((contentWidth + columnSpacing) / (minimumTileWidth + columnSpacing))
        return max(1, count)
    }
}

private struct GridTile: View {
    let clip: ClipCardItem
    let isFocused: Bool
    let shortcutNumber: Int?

    private let settings = SettingsStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let t = settings.flavor.tokens(for: colorScheme)
        let isSplat = settings.flavor == .splat
        VStack(alignment: .leading, spacing: 6) {
            header
            previewBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(10)
        .frame(height: 170, alignment: .topLeading)
        .modifier(GridTileChrome(tokens: t, isFocused: isFocused, isSplat: isSplat))
        .rotationEffect(isSplat ? splatRotation : .degrees(0))
        .environment(\.colorScheme, isSplat && isFocused ? .light : colorScheme)
    }

    private var header: some View {
        HStack(spacing: 5) {
            if let n = shortcutNumber {
                Text("⌘\(n)")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.72))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.primary.opacity(0.08))
                    )
            }
            Image(systemName: typeIcon)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            if clip.groupCount > 1 {
                Label(settings.language.pick(zh: "\(clip.groupCount) 项", en: "\(clip.groupCount) parts"), systemImage: "square.stack")
                    .font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
            }
            if clip.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var previewBody: some View {
        switch clip.preview {
        case .text:
            Text(clip.previewText ?? "")
                .font(.system(size: 11))
                .lineLimit(5)
                .lineSpacing(1)
        case .code:
            Text(clip.previewText ?? "")
                .font(.system(size: 10, design: .monospaced))
                .lineLimit(6)
        case .url(_, let host):
            VStack(alignment: .leading, spacing: 2) {
                Text(host ?? "")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                if let title = clip.title, title != host {
                    Text(title)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        case .folder(let path, let items):
            VStack(alignment: .leading, spacing: 2) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
                Text((path as NSString).lastPathComponent)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Text(itemCount(items))
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
        case .file(let path, let kind, let sizeKB):
            VStack(alignment: .leading, spacing: 2) {
                Image(systemName: "doc.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
                Text((path as NSString).lastPathComponent)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Text("\(kind.uppercased()) · \(sizeKB) KB")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
        case .image(let path, let w, let h, let sizeKB):
            VStack(alignment: .leading, spacing: 3) {
                AsyncImageThumbnail(path: path, maxPixelSize: 256) { phase in
                    switch phase {
                    case .loading:
                        Image(systemName: "photo")
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .loaded(let nsimg):
                        Image(nsImage: nsimg)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.black.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    case .failed(let reason):
                        ImageThumbnailPlaceholder(reason: reason, iconSize: 22, showLabel: false)
                    }
                }
                Text("\(w)×\(h) · \(sizeKB) KB")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

        case .unsupported:
            Text(localized(zh: "暂不支持", en: "(unsupported)"))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .italic()
        }
    }

    private var typeIcon: String {
        switch clip.type {
        case .text:   return "text.alignleft"
        case .code:   return "chevron.left.forwardslash.chevron.right"
        case .url:    return "link"
        case .image:  return "photo"
        case .file:   return "doc"
        case .folder: return "folder"
        }
    }

    private func localized(zh: String, en: String) -> String {
        settings.language.pick(zh: zh, en: en)
    }

    private func itemCount(_ count: Int) -> String {
        localized(zh: "\(count) 项", en: "\(count) item\(count == 1 ? "" : "s")")
    }

    private var splatRotation: Angle {
        if isFocused { return .degrees(-1.2) }
        guard let shortcutNumber else { return .degrees(0.4) }
        return .degrees(shortcutNumber.isMultiple(of: 2) ? 0.7 : -0.6)
    }
}

private struct GridTileChrome: ViewModifier {
    let tokens: FlavorTokens
    let isFocused: Bool
    let isSplat: Bool

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: tokens.tileCornerRadius)
                    .fill(isFocused ? tokens.focusBg : tokens.cardBgIdle)
            )
            .background {
                if isSplat { shadowShape }
            }
            .overlay(strokeShape)
            .shadow(
                color: isSplat ? .clear : Color.black.opacity(isFocused ? 0.10 : 0.03),
                radius: isFocused ? 5 : 1,
                x: 0,
                y: isFocused ? 2 : 1
            )
    }

    private var shadowShape: some View {
        RoundedRectangle(cornerRadius: tokens.tileCornerRadius)
            .fill(isSplat ? cardShadowColor : Color.clear)
            .offset(
                x: isSplat ? (isFocused ? 6 : 4) : 0,
                y: isSplat ? (isFocused ? 8 : 5) : 0
            )
    }

    private var strokeShape: some View {
        RoundedRectangle(cornerRadius: tokens.tileCornerRadius)
            .strokeBorder(
                isFocused
                    ? (tokens.focusStrokeColor ?? tokens.strokeColor).opacity(tokens.focusStrokeOpacity)
                    : tokens.strokeColor.opacity(tokens.strokeOpacity),
                lineWidth: isFocused ? tokens.focusStrokeWidth : tokens.strokeWidth
            )
    }

    private var cardShadowColor: Color {
        if isFocused {
            return (tokens.focusGlowColor ?? Color.black).opacity(0.95)
        }
        return Color.black.opacity(0.82)
    }
}
