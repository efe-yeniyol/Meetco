import XCTest
@testable import Meetco

final class SessionRobustnessTests: XCTestCase {
    private let memory = MeetingMemory(
        userName: "Efe",
        participants: [MeetingParticipant(name: "Ayşe", role: "Product manager", organization: "Acme", notes: nil)],
        facts: ["Ayşe: budget is €50k"],
        summary: "Pricing call."
    )

    // MARK: Meeting memory can't be wiped

    func testMemoryResponseWithoutMemoryFieldsIsInvalid() {
        XCTAssertThrowsError(try ResponseParser.parse(#"{"error": "something went wrong"}"#, kind: .memory)) { error in
            guard case AssistantError.invalidResponse = error else { return XCTFail("unexpected \(error)") }
        }
        XCTAssertThrowsError(try ResponseParser.parse(#"{"meeting_topic": "Pricing"}"#, kind: .memory))
        XCTAssertNoThrow(try ResponseParser.parse(#"{"participants": []}"#, kind: .memory), "an empty but well-formed memory parses")
    }

    func testEmptyUpdateOnlyWipesANonEmptyMemory() {
        XCTAssertTrue(MeetingMemoryEngine.wipes(memory, with: MeetingMemory()))
        XCTAssertTrue(MeetingMemoryEngine.wipes(memory, with: MeetingMemory(summary: "Something")), "no people and no facts left")
        XCTAssertFalse(MeetingMemoryEngine.wipes(MeetingMemory(), with: MeetingMemory()))
        XCTAssertFalse(MeetingMemoryEngine.wipes(memory, with: MeetingMemory(facts: ["Budget is €50k"])))
    }

    @MainActor
    func testEmptyUpdateKeepsMemoryAndRetriesTheLines() async throws {
        let assistant = FixedMemoryAssistant()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SessionRobustnessTests-\(UUID().uuidString)"))
        let settings = SettingsStore(defaults: defaults)
        let transcript = TranscriptStore()
        let engine = MeetingMemoryEngine(assistant: assistant, transcript: transcript, settings: settings)
        engine.restore(memory, processing: [])

        assistant.result = MeetingMemory()
        transcript.insert(TranscriptSegment(source: .system, text: String(repeating: "We talked about rollout timing. ", count: 15),
                                            languageCode: "en", startedAt: Date(), endedAt: Date(), isQuestion: false))
        engine.segmentAdded()
        await engine.waitForUpdate()
        XCTAssertEqual(engine.memory, memory, "the empty update is rejected")

        engine.segmentAdded()
        XCTAssertEqual(assistant.count, 1, "backs off like a failed update")

        assistant.result = MeetingMemory(participants: memory.participants, facts: memory.facts + ["Rollout takes 6 weeks"])
        engine.segmentAdded(now: Date().addingTimeInterval(MeetingMemoryEngine.retryDelay + 1))
        await engine.waitForUpdate()
        XCTAssertEqual(assistant.count, 2)
        XCTAssertEqual(assistant.lastLineCount, 1, "the lines were not marked processed by the rejected update")
        XCTAssertEqual(engine.memory.facts.count, 2)
    }

    // MARK: Realtime errors

    func testErrorFailsOnlyTheCommitThatCausedIt() {
        var tracker = RealtimeCommitTracker()
        let first = UUID(), second = UUID()
        let firstEvent = tracker.commitSent(first)
        let secondEvent = tracker.commitSent(second)
        XCTAssertNotEqual(firstEvent, secondEvent)
        XCTAssertTrue(firstEvent.hasPrefix("commit_"))

        XCTAssertNil(tracker.chunk(forErrorEvent: nil), "an error without an event fails nothing")
        XCTAssertNil(tracker.chunk(forErrorEvent: "evt_append_1"), "an error about another event fails nothing")
        XCTAssertEqual(tracker.chunk(forErrorEvent: secondEvent), second)

        // The first commit is still matched to the next acknowledged item.
        tracker.committed(itemID: "item_1")
        XCTAssertEqual(tracker.chunk(forItem: "item_1"), first)
        XCTAssertTrue(tracker.isEmpty)
    }

    func testPendingCommitsAreAllReturnedOnDisconnect() {
        var tracker = RealtimeCommitTracker()
        let first = UUID(), second = UUID()
        _ = tracker.commitSent(first)
        _ = tracker.commitSent(second)
        tracker.committed(itemID: "item_1")
        XCTAssertEqual(Set(tracker.removeAll()), [first, second])
        XCTAssertTrue(tracker.isEmpty)
    }

    // MARK: Bounded per-chunk state

    func testExpiringChunkMapDropsOldAndExcessEntries() {
        var map = ExpiringChunkMap<Int>(lifetime: 60, capacity: 3)
        let start = Date()
        let old = UUID()
        map.insert(1, for: old, now: start)
        map.insert(2, for: UUID(), now: start.addingTimeInterval(61))
        XCTAssertNil(map.removeValue(forKey: old), "older than the lifetime")

        var ids: [UUID] = []
        for index in 0..<5 {
            let id = UUID()
            ids.append(id)
            map.insert(index, for: id, now: start.addingTimeInterval(62 + Double(index)))
        }
        XCTAssertEqual(map.count, 3)
        XCTAssertNil(map.removeValue(forKey: ids[0]))
        XCTAssertEqual(map.removeValue(forKey: ids[4]), 4)
    }

    // MARK: System audio reconnects

    func testReconnectAttemptsResetAfterAStableMinute() {
        let start = Date()
        let limit = MeetingSessionController.systemRestartResetInterval
        XCTAssertEqual(MeetingSessionController.restartAttempts(3, lastStart: start, now: start.addingTimeInterval(5)), 3, "flapping still gives up")
        XCTAssertEqual(MeetingSessionController.restartAttempts(3, lastStart: start, now: start.addingTimeInterval(limit + 1)), 0)
        XCTAssertEqual(MeetingSessionController.restartAttempts(2, lastStart: nil, now: start), 2)
    }

    // MARK: Logs

    func testErrorKindHasNoMessageText() {
        XCTAssertEqual(Log.kind(OpenAIError.http(status: 400, message: "secret server text", code: "bad_request", retryAfter: nil)),
                       "OpenAIError.http(400, bad_request)")
        XCTAssertEqual(Log.kind(AssistantError.refused("I can't help with that")), "AssistantError.refused")
        XCTAssertEqual(Log.kind(AssistantError.emptyResponse), "AssistantError.emptyResponse")
        XCTAssertEqual(Log.kind(URLError(.timedOut)), "NSURLErrorDomain -1001")
    }
}

/// Returns `result` for every memory request.
private final class FixedMemoryAssistant: MeetingAssisting, @unchecked Sendable {
    private let lock = NSLock()
    private var memory = MeetingMemory()
    private var requests: [AssistantRequest] = []

    var result: MeetingMemory {
        get { lock.withLock { memory } }
        set { lock.withLock { memory = newValue } }
    }
    var count: Int { lock.withLock { requests.count } }
    var lastLineCount: Int? { lock.withLock { requests.last?.transcript.count } }

    func generate(
        _ request: AssistantRequest,
        onPartial: @escaping @MainActor @Sendable (AssistantPartial) -> Void
    ) async throws -> AssistantOutput {
        lock.withLock { requests.append(request) }
        var output = AssistantOutput()
        output.memory = result
        return output
    }
}
