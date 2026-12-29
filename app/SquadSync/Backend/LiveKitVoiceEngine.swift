#if canImport(LiveKit)
import Foundation
import LiveKit

// The real group voice engine, on the LiveKit Swift SDK (pinned in the
// Xcode project; see "Voice" in app/README.md). Written against the public API
// of client-sdk-swift 2.21.0: `Room(delegate:)`, `Room.connect(url:token:)`,
// `Room.add(delegate:)`, `LocalParticipant.setMicrophone(enabled:)`,
// `Room.disconnect()`, and `RoomDelegate` participant / speaking / mute /
// disconnect callbacks.
//
// Audio only: this engine never calls `setCamera` or screen share. The token
// grant is `canPublishSources: ["microphone"]`.
//
// Only built where the SDK can be imported (the Xcode app). The Linux harness
// never sees this file; the pure parts it uses live in SquadVoice.swift
// (`SquadVoiceRoster`, `SquadVoiceJoinFailure`) and are tested there.

final class LiveKitVoiceEngine: NSObject, SquadVoiceEngine, RoomDelegate, @unchecked Sendable {
    let isLinked = true
    var onMembers: (([SquadVoiceMember]) -> Void)?
    var onDropped: ((String) -> Void)?

    private var room: Room?
    private var identity = ""
    /// True while `leave()` is disconnecting, so that drop is not reported as a failure.
    private var leaving = false

    /// How many have been made in this process (tests prove the mock makes none).
    private(set) static var made = 0

    /// Touches nothing in the SDK: the LiveKit room is only built in `connect`.
    override init() {
        super.init()
        Self.made += 1
    }

    func connect(_ grant: SquadVoiceGrant, name: String, muted: Bool) async throws -> [SquadVoiceMember] {
        await leave()
        leaving = false
        _ = name
        guard SquadVoiceRoster.squadId(fromRoom: grant.room) != nil else {
            throw SquadVoiceProblem.failed(SquadVoiceJoinFailure.message(statusCode: nil))
        }
        let room = Room(delegate: self)
        self.room = room
        self.identity = grant.identity
        do {
            try await room.connect(url: grant.url, token: grant.token)
            try await room.localParticipant.setMicrophone(enabled: !muted)
        } catch {
            await leave()
            if RequestNoise.isCancellation(error) { throw error }
            throw SquadVoiceProblem.failed(SquadVoiceJoinFailure.message(statusCode: Self.statusCode(of: error)))
        }
        // A leave while this join was finishing already cleared the room.
        guard self.room === room else {
            throw SquadVoiceProblem.failed(SquadVoiceJoinFailure.dropped)
        }
        return members(of: room)
    }

    func setMuted(_ muted: Bool) async throws {
        guard let room else { throw SquadVoiceProblem.failed(SquadVoiceJoinFailure.dropped) }
        do {
            try await room.localParticipant.setMicrophone(enabled: !muted)
        } catch {
            if RequestNoise.isCancellation(error) { throw error }
            throw SquadVoiceProblem.failed(SquadVoiceJoinFailure.message(statusCode: Self.statusCode(of: error)))
        }
        publishMembers()
    }

    func leave() async {
        leaving = true
        let room = self.room
        self.room = nil
        identity = ""
        if let room {
            room.remove(delegate: self)
            await room.disconnect()
        }
        leaving = false
    }

    // MARK: RoomDelegate (callbacks are not guaranteed on the main thread)

    func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        publishMembers()
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        publishMembers()
    }

    func room(_ room: Room, didUpdateSpeakingParticipants participants: [Participant]) {
        publishMembers()
    }

    func room(_ room: Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
        publishMembers()
    }

    func room(_ room: Room, participant: Participant, didUpdateName name: String) {
        publishMembers()
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        guard !leaving, self.room === room else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.leaving else { return }
            self.onDropped?(SquadVoiceJoinFailure.dropped)
        }
        Task { await self.leave() }
    }

    /// LiveKit's public error type, mapped onto the same 401/403 wording as before.
    private static func statusCode(of error: Error) -> Int? {
        guard let live = error as? LiveKitError else { return nil }
        switch live.type {
        case .insufficientPermissions:
            return 403
        case .validation:
            return 401
        default:
            return nil
        }
    }

    private func publishMembers() {
        guard let room else { return }
        let list = members(of: room)
        DispatchQueue.main.async { [weak self] in
            self?.onMembers?(list)
        }
    }

    private func members(of room: Room) -> [SquadVoiceMember] {
        var participants: [Participant] = [room.localParticipant]
        participants.append(contentsOf: room.remoteParticipants.values.map { $0 as Participant })
        let you = identity
        return SquadVoiceRoster.members(
            participants.map { participant in
                let userId = participant.identity?.stringValue ?? ""
                let sid = participant.sid?.stringValue ?? userId
                return SquadVoiceRoster.Entry(
                    id: sid.isEmpty ? userId : sid,
                    userId: userId,
                    name: participant.name ?? "",
                    hasAudio: participant.isMicrophoneEnabled(),
                    isSpeaking: participant.isSpeaking
                )
            },
            you: you
        )
    }
}
#endif
