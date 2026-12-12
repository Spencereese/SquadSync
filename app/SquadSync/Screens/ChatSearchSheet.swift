import SwiftUI

/// Search and Photos for this chat, in one sheet with two tabs. It works on the
/// messages already loaded: nothing here asks the server for anything.
///
/// A tapped result closes the sheet and hands its message id to `onJump`; the
/// chat then scrolls to it and outlines it, the same as a bump card's jump.
struct ChatToolsSheet: View {
    let entries: [ChatEntry]
    let name: (UUID) -> String
    let load: (String) async throws -> Data
    let onJump: (UUID) -> Void

    @State private var tab: ChatToolsTab
    @Environment(\.dismiss) private var dismiss

    init(
        initial: ChatToolsTab,
        entries: [ChatEntry],
        name: @escaping (UUID) -> String,
        load: @escaping (String) async throws -> Data,
        onJump: @escaping (UUID) -> Void
    ) {
        self.entries = entries
        self.name = name
        self.load = load
        self.onJump = onJump
        _tab = State(initialValue: initial)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: SQSpace.m) {
                Picker(ChatSearchCopy.sheetTitle, selection: $tab) {
                    ForEach(ChatToolsTab.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("chat-tools-tabs")
                Button(ChatSearchCopy.close) {
                    SQHaptics.play(.tap)
                    dismiss()
                }
                .font(SQType.label)
                .foregroundStyle(SQColor.signal)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("chat-tools-close")
            }
            .padding(.horizontal, SQSpace.l)
            .padding(.top, SQSpace.m)
            .padding(.bottom, SQSpace.s)
            switch tab {
            case .search:
                ChatSearchView(entries: entries, name: name) { id in
                    onJump(id)
                    dismiss()
                }
            case .photos:
                ChatMediaGalleryView(entries: entries, name: name, load: load)
            }
        }
        .background(SQColor.surface0.ignoresSafeArea())
    }
}

/// The search tab: a field, the match count, and a list of results.
struct ChatSearchView: View {
    let entries: [ChatEntry]
    let name: (UUID) -> String
    let onSelect: (UUID) -> Void

    @State private var query = ""
    @FocusState private var fieldFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let clock = ChatClock.current
        let now = Date()
        let results = ChatSearch.results(entries: entries, query: query, name: name)
        let searching = !ChatSearch.terms(query).isEmpty
        VStack(spacing: 0) {
            field
            if searching && !results.isEmpty {
                Text(ChatSearchCopy.matchCount(results.count))
                    .font(SQType.caption)
                    .foregroundStyle(SQColor.subtle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, SQSpace.l)
                    .padding(.bottom, SQSpace.xs)
                    .accessibilityIdentifier("chat-search-count")
            }
            if !searching {
                ChatToolsEmptyState(
                    symbol: "magnifyingglass",
                    title: ChatSearchCopy.idleTitle,
                    detail: ChatSearchCopy.idleDetail,
                    identifier: "chat-search-idle"
                )
            } else if results.isEmpty {
                ChatToolsEmptyState(
                    symbol: "text.magnifyingglass",
                    title: ChatSearchCopy.noMatchesTitle(query),
                    detail: ChatSearchCopy.noMatchesDetail,
                    identifier: "chat-search-empty"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(results) { result in
                            row(result, now: now, clock: clock)
                            Divider().overlay(SQColor.hairline)
                        }
                    }
                    .padding(.horizontal, SQSpace.l)
                }
                .scrollDismissesKeyboard(.interactively)
                .accessibilityIdentifier("chat-search-results")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { fieldFocused = true }
    }

    private var field: some View {
        HStack(spacing: SQSpace.s) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(SQColor.subtle)
                .accessibilityHidden(true)
            TextField(ChatSearchCopy.fieldPlaceholder, text: $query)
                .font(SQType.body)
                .focused($fieldFocused)
                .submitLabel(.search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("chat-search-field")
            if !query.isEmpty {
                Button {
                    SQHaptics.play(.tap)
                    query = ""
                    fieldFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(SQColor.subtle)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ChatSearchCopy.clear)
                .accessibilityIdentifier("chat-search-clear")
            }
        }
        .padding(.horizontal, SQSpace.m)
        .frame(minHeight: 44)
        .background(SQColor.surface2, in: RoundedRectangle(cornerRadius: SQRadius.m, style: .continuous))
        .padding(.horizontal, SQSpace.l)
        .padding(.bottom, SQSpace.s)
    }

    private func row(_ result: ChatSearchResult, now: Date, clock: ChatClock) -> some View {
        let time = ChatSearch.timeLabel(result.sentAt, now: now, clock: clock)
        return Button {
            SQHaptics.play(.tap)
            onSelect(result.id)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                if typeSize.isAccessibilitySize {
                    senderText(result)
                    timeText(time)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: SQSpace.s) {
                        senderText(result)
                        Spacer(minLength: SQSpace.s)
                        timeText(time)
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: SQSpace.xs) {
                    if result.isPhoto {
                        Image(systemName: "photo")
                            .font(SQType.detail)
                            .foregroundStyle(SQColor.subtle)
                            .accessibilityHidden(true)
                    }
                    Text(ChatSearchText.attributed(result.snippet.text, highlights: result.snippet.highlights))
                        .font(SQType.body)
                        .foregroundStyle(SQColor.muted)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, SQSpace.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ChatSearch.spoken(result, time: time))
        .accessibilityHint(ChatSearchCopy.resultHint)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("chat-search-result-\(result.id.uuidString.lowercased())")
    }

    private func senderText(_ result: ChatSearchResult) -> some View {
        Text(ChatSearchText.attributed(result.sender, highlights: result.senderHighlights))
            .font(SQType.label)
            .foregroundStyle(SQColor.ink)
            .lineLimit(1)
    }

    private func timeText(_ time: String) -> some View {
        Text(time)
            .font(SQType.caption)
            .foregroundStyle(SQColor.subtle)
            .lineLimit(1)
    }
}

/// A snippet's highlight ranges (Character offsets) as bold, tinted runs.
enum ChatSearchText {
    static func attributed(_ text: String, highlights: [Range<Int>]) -> AttributedString {
        var out = AttributedString(text)
        let characters = out.characters
        let total = characters.count
        for range in highlights where range.lowerBound >= 0 && range.lowerBound < range.upperBound && range.upperBound <= total {
            let lower = characters.index(characters.startIndex, offsetBy: range.lowerBound)
            let upper = characters.index(characters.startIndex, offsetBy: range.upperBound)
            out[lower..<upper].foregroundColor = SQColor.signal
            out[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        }
        return out
    }
}

/// An icon, a title and a line under it, centred. One accessibility element.
struct ChatToolsEmptyState: View {
    let symbol: String
    let title: String
    let detail: String
    let identifier: String

    var body: some View {
        VStack(spacing: SQSpace.s) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(SQColor.subtle)
                .accessibilityHidden(true)
            Text(title)
                .font(SQType.section)
                .foregroundStyle(SQColor.ink)
                .multilineTextAlignment(.center)
            Text(detail)
                .font(SQType.detail)
                .foregroundStyle(SQColor.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, SQSpace.xl)
        .padding(.top, SQSpace.xxxl)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title). \(detail)")
        .accessibilityIdentifier(identifier)
    }
}
