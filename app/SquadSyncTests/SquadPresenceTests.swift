import XCTest
@testable import SquadSync

/// Foundation-only presence: Game on / voice ranking and the honest spoken labels.
final class SquadPresenceTests: XCTestCase {
    private let viewer = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let riley = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
    private let alex = UUID(uuidString: "00000000-0000-0000-0000-00000000B011")!
    private let squadId = UUID(uuidString: "00000000-0000-0000-0000-000000000010")!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func member(_ id: UUID, _ name: String, game: String = "", owner: Bool = false) -> SquadMemberRecord {
        SquadMemberRecord(id: id, displayName: name, defaultGame: game, isOwner: owner)
    }

    private func gameOn(seats: [UUID], status: GameOnStatus = .open, game: String = "Warzone") -> GameOn {
        GameOn(
            id: UUID(uuidString: "00000000-0000-0000-0000-00000000C0A1")!,
            squadId: squadId,
            callerId: seats.first ?? alex,
            game: game,
            calledAt: now.addingTimeInterval(-60),
            idleUntil: now.addingTimeInterval(3600),
            seatTarget: 4,
            status: status,
            closedAt: nil,
            seats: seats.enumerated().map { index, id in
                GameOnSeat(userId: id, isIn: true, starter: index == 0, ready: false, updatedAt: now)
            }
        )
    }

    func testInVoiceRanksAheadOfGameOnAndCheckIns() {
        XCTAssertLessThan(SquadPresenceStatus.inVoice.rank, SquadPresenceStatus.locked.rank)
        XCTAssertLessThan(SquadPresenceStatus.locked.rank, SquadPresenceStatus.inSpot.rank)
        XCTAssertLessThan(SquadPresenceStatus.inSpot.rank, SquadPresenceStatus.availableNow.rank)
        XCTAssertEqual(SquadPresenceStatus.inVoice.shortLabel, "In voice")
        XCTAssertEqual(SquadPresenceStatus.inVoice.spoken, "in the voice room")
        XCTAssertEqual(SquadPresenceStatus.inSpot.shortLabel, "Game on")
        XCTAssertEqual(SquadPresenceStatus.inSpot.spoken, "in a game")
    }

    func testVoiceBeatsAGameOnSeat() {
        let call = gameOn(seats: [alex])
        XCTAssertEqual(
            SquadPresence.status(memberId: alex, viewerId: viewer, spot: nil, now: now, inVoice: true, gameOns: [call]),
            .inVoice
        )
        XCTAssertEqual(
            SquadPresence.status(memberId: alex, viewerId: viewer, spot: nil, now: now, gameOns: [call]),
            .inSpot
        )
    }

    func testStripPutsVoiceFirstThenGameOn() {
        let members = [
            member(riley, "Riley"),
            member(alex, "Alex", game: "Warzone"),
            member(viewer, "You", owner: true)
        ]
        let entries = SquadPresence.entries(
            members: members,
            ownerId: viewer,
            viewerId: viewer,
            spot: nil,
            now: now,
            voiceIds: [riley],
            gameOns: [gameOn(seats: [alex])]
        )
        XCTAssertEqual(entries.map(\.name), ["Riley", "Alex", "You"])
        XCTAssertEqual(entries.map(\.status), [.inVoice, .inSpot, .you])
        XCTAssertEqual(entries[0].spokenLabel, "Riley, in the voice room")
        XCTAssertEqual(entries[1].spokenLabel, "Alex, in a game, playing Warzone")
        XCTAssertEqual(SquadPresence.onCount(entries), 2)
    }

    func testSpokenGameOnCopyNeverSaysSpot() {
        let members = [member(viewer, "Grok Test", game: "Call of Duty", owner: true)]
        let entries = SquadPresence.entries(
            members: members,
            ownerId: viewer,
            viewerId: viewer,
            spot: nil,
            now: now,
            gameOns: [gameOn(seats: [viewer])]
        )
        let spoken = entries.first?.spokenLabel ?? ""
        XCTAssertEqual(spoken, "Grok Test, you, owner, in a game, playing Warzone")
        XCTAssertFalse(spoken.lowercased().contains("spot"))
        for status in SquadPresenceStatus.allCases {
            XCTAssertFalse(status.shortLabel.lowercased().contains("spot"), "\(status)")
            XCTAssertFalse(status.spoken.lowercased().contains("spot"), "\(status)")
            XCTAssertFalse(status.shortLabel.lowercased().contains("online"), "\(status)")
        }
    }

    func testAnIdleGameOnDoesNotCount() {
        var stale = gameOn(seats: [alex])
        stale.idleUntil = now.addingTimeInterval(-1)
        XCTAssertEqual(
            SquadPresence.status(memberId: alex, viewerId: viewer, spot: nil, now: now, gameOns: [stale]),
            .unknown
        )
    }
}
