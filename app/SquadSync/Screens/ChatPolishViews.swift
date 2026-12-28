import SwiftUI
import UIKit
import SafariServices

// Chat polish D: the typing line over the composer, tappable links (inline and
// as buttons under the bubble), the unsent placeholder, and the in-app Safari
// view. The rules are in Model/ChatTyping.swift, ChatLinks.swift, ChatUnsend.swift.

/// "Alex is typing…" with a small bubble of three dots. The dots pulse with full
/// motion and sit still with Reduce Motion (or `-reduceMotion`). VoiceOver reads
/// one element: "Alex is typing".
struct ChatTypingIndicator: View {
    let line: String
    let spoken: String
    let reduceMotion: Bool

    var body: some View {
        HStack(alignment: .center, spacing: SQSpace.s) {
            ChatTypingDots(animated: !reduceMotion)
            Text(line)
                .font(SQType.caption)
                .foregroundStyle(SQColor.subtle)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, SQSpace.xs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier(TypingCopy.identifier)
    }
}

/// Three dots in a bubble. Animated by a slow timeline (one step every 0.4 s,
/// no implicit animation), so nothing keeps the run loop busy between steps.
struct ChatTypingDots: View {
    let animated: Bool
    @ScaledMetric(relativeTo: .caption) private var dot: CGFloat = 6

    var body: some View {
        Group {
            if animated {
                TimelineView(.periodic(from: .now, by: 0.4)) { context in
                    let step = Int(context.date.timeIntervalSinceReferenceDate / 0.4) % 3
                    dots(lit: step)
                }
            } else {
                dots(lit: nil)
            }
        }
        .padding(.horizontal, SQSpace.s)
        .padding(.vertical, SQSpace.xs + 2)
        .background(SQColor.theirs, in: Capsule())
        .accessibilityHidden(true)
    }

    private func dots(lit: Int?) -> some View {
        HStack(spacing: dot * 0.6) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(SQColor.muted)
                    .frame(width: dot, height: dot)
                    .opacity(lit == nil || lit == index ? 1 : 0.35)
            }
        }
    }
}

/// A message body with its links underlined and tappable, and `@mentions` in
/// semibold. Taps go through the environment's openURL, which the chat points
/// at `LiveSessionModel.openLink`.
struct ChatLinkedText: View {
    let runs: [ChatBodyRun]
    let ink: Color
    /// Mention ink: white on your bubble, accent on theirs, so both stay readable.
    var mentionInk: Color? = nil

    var body: some View {
        Text(attributed)
    }

    private var attributed: AttributedString {
        var result = AttributedString()
        for run in runs {
            // Explicit keys: UIKit and SwiftUI both name foregroundColor and
            // underlineStyle, and the short forms are ambiguous with both imported.
            var piece = AttributedString(run.text)
            if run.mention != nil {
                piece[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = mentionInk ?? ink
                piece[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = SQType.body.weight(.semibold)
            } else {
                piece[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = ink
            }
            if let link = run.link {
                piece[AttributeScopes.FoundationAttributes.LinkAttribute.self] = link.url
                piece[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
            }
            result.append(piece)
        }
        return result
    }
}

/// Compact mention suggestions over the composer. Hidden (zero layout) when
/// no `@` query is active. Horizontal and capped so AX5 never squeezes the list.
struct ChatMentionPicker: View {
    let people: [ChatMentionPerson]
    let pick: (ChatMentionPerson) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: SQSpace.s) {
                ForEach(people) { person in
                    Button {
                        pick(person)
                    } label: {
                        Text(person.displayName)
                            .font(SQType.label)
                            .foregroundStyle(SQColor.ink)
                            .lineLimit(1)
                            .padding(.horizontal, SQSpace.m)
                            .padding(.vertical, SQSpace.xs)
                            .frame(minHeight: 44)
                            .background(SQColor.surface2, in: Capsule())
                            .overlay { Capsule().stroke(SQColor.hairline, lineWidth: 1) }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mention \(person.displayName)")
                    .accessibilityIdentifier(ChatMentions.optionIdentifier(for: person.id))
                }
            }
            .padding(.horizontal, SQSpace.xs)
        }
        .frame(maxHeight: typeSize.isAccessibilitySize ? 52 : 56)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ChatMentions.pickerIdentifier)
    }
}

/// One link under a bubble: an icon, the real host (or address, or number), and
/// for a web link the path. Drawn from the address alone: nothing is fetched, so
/// a sent link never learns who opened it. A button with the link trait.
struct ChatLinkCard: View {
    let link: ChatLink
    let mine: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: SQSpace.s) {
                Image(systemName: link.symbol)
                    .font(SQType.label)
                    .foregroundStyle(SQColor.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(link.display)
                        .font(SQType.label)
                        .foregroundStyle(SQColor.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = link.detail {
                        Text(detail)
                            .font(SQType.micro)
                            .foregroundStyle(SQColor.subtle)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, SQSpace.m)
            .padding(.vertical, SQSpace.s)
            .frame(minHeight: 44)
            .frame(maxWidth: 280, alignment: .leading)
            .background(SQColor.surface2, in: RoundedRectangle(cornerRadius: SQRadius.m, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: SQRadius.m, style: .continuous)
                    .stroke(SQColor.hairline, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: SQRadius.m, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(link.spoken)
        .accessibilityHint(link.hint)
        .accessibilityValue(link.url.absoluteString)
        .accessibilityAddTraits(.isLink)
        .accessibilityRemoveTraits(.isButton)
        .accessibilityIdentifier(ChatLinkCard.identifier)
    }

    static let identifier = "message-link"
}

/// What an unsent message leaves behind: "You unsent a message" or "Message
/// unsent", in a quiet outlined bubble on the sender's side.
struct ChatUnsentBubble: View {
    let text: String

    var body: some View {
        HStack(spacing: SQSpace.xs) {
            Image(systemName: "arrow.uturn.backward")
                .font(SQType.caption)
                .accessibilityHidden(true)
            Text(text)
                .font(SQType.body.italic())
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(SQColor.subtle)
        .padding(.horizontal, SQSpace.m)
        .padding(.vertical, SQSpace.s)
        .frame(minHeight: 44)
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(SQColor.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
    }
}

/// The in-app Safari view for a web link (Reader, share, Done), so a link never
/// takes you out of the chat.
struct ChatSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let configuration = SFSafariViewController.Configuration()
        configuration.entersReaderIfAvailable = false
        let controller = SFSafariViewController(url: url, configuration: configuration)
        controller.dismissButtonStyle = .done
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

/// The quiet time and delivery line a tap on a text bubble reveals, under the
/// bubble. One accessibility element of its own (static text, not a button), so the
/// bubble keeps its own frame. Rules and words are in Model/ChatBubbleTimestamp.swift.
struct ChatBubbleTimestampLine: View {
    let id: UUID
    let text: String

    var body: some View {
        Text(text)
            .font(SQType.micro.monospacedDigit())
            .foregroundStyle(SQColor.subtle)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, SQSpace.xs)
            .accessibilityLabel(ChatBubbleTimestamp.spoken(text))
            .accessibilityIdentifier(ChatBubbleTimestamp.identifier(for: id))
    }
}
