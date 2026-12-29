import SwiftUI

/// Compact inline voice controls pinned under the group chat header while you
/// are in the room. Idle / not joined draws nothing, so the chat keeps its
/// height. Type size is capped so AX5 never squeezes the list or the composer.
struct VoiceRoomBar: View {
    let title: String
    let names: String
    let muted: Bool
    let speakerOn: Bool
    let onOpen: () -> Void
    let onMute: () -> Void
    let onSpeaker: () -> Void
    let onLeave: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: SQSpace.xs) {
            Button(action: onOpen) {
                HStack(spacing: SQSpace.xs) {
                    Image(systemName: muted ? "mic.slash.fill" : "waveform")
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title)
                            .font(SQType.label.weight(.semibold))
                            .foregroundStyle(SQColor.ink)
                            .lineLimit(1)
                        if !typeSize.isAccessibilitySize, !names.isEmpty {
                            Text(names)
                                .font(SQType.caption)
                                .foregroundStyle(SQColor.subtle)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(openSpoken)
            .accessibilityHint("Opens the voice room")
            .accessibilityIdentifier("voice-bar-open")

            barButton(
                muted ? "mic.slash.fill" : "mic.fill",
                label: muted ? "Unmute" : "Mute",
                spoken: muted ? "Unmute your mic" : "Mute your mic",
                identifier: "voice-bar-mute",
                action: onMute
            )
            barButton(
                speakerOn ? "speaker.wave.2.fill" : "ear",
                label: speakerOn ? "Speaker" : "Earpiece",
                spoken: speakerOn ? "Speaker on. Double tap for earpiece." : "Earpiece. Double tap for speaker.",
                identifier: "voice-bar-speaker",
                action: onSpeaker
            )
            barButton(
                "phone.down.fill",
                label: "Leave",
                spoken: "Leave voice",
                identifier: "voice-bar-leave",
                destructive: true,
                action: onLeave
            )
        }
        .padding(.horizontal, SQSpace.s)
        .padding(.vertical, SQSpace.xs)
        .frame(maxWidth: .infinity)
        .frame(maxHeight: typeSize.isAccessibilitySize ? 56 : 64)
        .background(SQColor.surface2, in: RoundedRectangle(cornerRadius: SQRadius.m, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SQRadius.m, style: .continuous)
                .stroke(SQColor.hairline, lineWidth: 1)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-bar")
    }

    private var openSpoken: String {
        var bits = [title]
        if !names.isEmpty { bits.append(names) }
        if muted { bits.append("muted") }
        bits.append(speakerOn ? "speaker" : "earpiece")
        return bits.joined(separator: ", ")
    }

    private func barButton(
        _ symbol: String,
        label: String,
        spoken: String,
        identifier: String,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 0) {
                Image(systemName: symbol)
                    .font(.body.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityHidden(true)
                if !typeSize.isAccessibilitySize {
                    Text(label)
                        .font(SQType.micro)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(destructive ? SQColor.danger : SQColor.ink)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spoken)
        .accessibilityIdentifier(identifier)
    }
}
