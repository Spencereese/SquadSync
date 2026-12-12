import SwiftUI

/// The Photos tab: every photo shared in this chat, newest first, in a
/// three-column grid grouped by month. A tap opens the full-screen viewer with
/// who sent it and its caption. It uses the same photo loading and cache as the
/// chat's own bubbles.
struct ChatMediaGalleryView: View {
    let entries: [ChatEntry]
    let name: (UUID) -> String
    let load: (String) async throws -> Data

    @State private var viewing: ChatGalleryItem?
    @State private var toast = ""

    private static let gap: CGFloat = 2

    var body: some View {
        let clock = ChatClock.current
        let now = Date()
        let items = ChatMediaGallery.items(entries: entries, name: name)
        Group {
            if items.isEmpty {
                ChatToolsEmptyState(
                    symbol: "photo.on.rectangle",
                    title: ChatSearchCopy.photosEmptyTitle,
                    detail: ChatSearchCopy.photosEmptyDetail,
                    identifier: "chat-gallery-empty"
                )
                .frame(maxHeight: .infinity, alignment: .top)
            } else {
                grid(items: items, now: now, clock: clock)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .fullScreenCover(item: $viewing) { item in
            viewer(item, now: now, clock: clock)
        }
    }

    private func grid(items: [ChatGalleryItem], now: Date, clock: ChatClock) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: Self.gap), count: ChatMediaGallery.columns)
        let sections = ChatMediaGallery.sections(items, now: now, clock: clock)
        return VStack(spacing: 0) {
            Text(ChatSearchCopy.photoCount(items.count))
                .font(SQType.caption)
                .foregroundStyle(SQColor.subtle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, SQSpace.l)
                .padding(.bottom, SQSpace.xs)
                .accessibilityIdentifier("chat-gallery-count")
            ScrollView {
                LazyVGrid(columns: columns, spacing: Self.gap, pinnedViews: [.sectionHeaders]) {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.items) { item in
                                cell(item, now: now, clock: clock)
                            }
                        } header: {
                            Text(section.title)
                                .font(SQType.label)
                                .foregroundStyle(SQColor.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, SQSpace.l)
                                .padding(.vertical, SQSpace.xs)
                                .background(SQColor.surface0)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                }
            }
            .accessibilityIdentifier("chat-gallery-grid")
        }
    }

    /// The tile's layout box is the grid column's square. The photo is laid out
    /// inside a GeometryReader, which takes exactly the size it's offered and never
    /// passes its content's size up, so a wide photo can't widen the tile's layout
    /// or accessibility frame (a 16:9 photo scaled to fill a square is 1.78x wide,
    /// which pushed the last row's tile off the left edge at large text).
    private func cell(_ item: ChatGalleryItem, now: Date, clock: ChatClock) -> some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    ChatPhotoThumb(
                        path: item.path,
                        pixels: 400,
                        load: load,
                        report: { _ in },
                        onOpen: { open(item) }
                    )
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ChatMediaGallery.spoken(item, now: now, clock: clock))
            .accessibilityHint(ChatSearchCopy.photoHint)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open(item) }
            .accessibilityIdentifier("chat-gallery-photo-\(item.id)")
    }

    private func open(_ item: ChatGalleryItem) {
        SQHaptics.play(.tap)
        viewing = item
    }

    private func viewer(_ item: ChatGalleryItem, now: Date, clock: ChatClock) -> some View {
        ChatPhotoViewer(
            target: ChatMediaGallery.viewerTarget(for: item),
            load: load,
            onClose: { viewing = nil },
            onToast: { show($0) }
        )
        .overlay(alignment: .bottom) {
            VStack(spacing: SQSpace.s) {
                if !toast.isEmpty {
                    Text(toast)
                        .font(SQType.label)
                        .foregroundStyle(.white)
                        .padding(SQSpace.m)
                        .background(.black.opacity(0.7), in: Capsule())
                        .accessibilityIdentifier("photo-viewer-toast")
                }
                credit(item, now: now, clock: clock)
            }
            .padding(.bottom, item.messagePaths.count > 1 ? SQSpace.xxxl : SQSpace.xl)
        }
        .adoptingLaunchDynamicType()
    }

    /// Who sent the photo, when, and its caption, over the bottom of the viewer.
    private func credit(_ item: ChatGalleryItem, now: Date, clock: ChatClock) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(ChatMediaGallery.credit(item, now: now, clock: clock))
                .font(SQType.label)
                .foregroundStyle(.white)
            if let caption = item.caption {
                Text(caption)
                    .font(SQType.detail)
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(3)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(SQSpace.m)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: SQRadius.m, style: .continuous))
        .padding(.horizontal, SQSpace.m)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ChatMediaGallery.credit(item, now: now, clock: clock) + (item.caption.map { ", \($0)" } ?? ""))
        .accessibilityIdentifier("chat-gallery-credit")
    }

    private func show(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if toast == text { toast = "" }
        }
    }
}
