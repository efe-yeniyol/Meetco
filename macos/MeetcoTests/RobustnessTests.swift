import XCTest
@testable import Meetco

/// Probe/draft/screenshot interplay, Keychain read failures and cut-off streams.
final class RobustnessTests: XCTestCase {

    // MARK: Probes and the live draft

    @MainActor
    func testProbeDoesNotTakeOverAnAnswerBeingWritten() async throws {
        let assistant = GatedAssistant()
        let (engine, transcript) = try makeEngine(assistant)

        engine.whatShouldISay()
        try await waitUntil { engine.draft?.text == "Manual answer" }

        // A participant says something the local detector doesn't see as a question: a probe starts.
        engine.handleNewSegment(add("Sounds good to me", to: transcript), captureMode: .systemAndMicrophone)
        try await waitUntil { assistant.requests.count == 2 }
        try await waitUntil { assistant.probePartialSent }

        XCTAssertEqual(engine.draft?.kind, .whatToSay, "the manual answer keeps streaming")
        XCTAssertEqual(engine.draft?.text, "Manual answer")

        assistant.release()
        try await waitUntil { engine.draft == nil && engine.suggestions.count == 2 }
        XCTAssertTrue(engine.suggestions.contains { $0.kind == .whatToSay })
        XCTAssertTrue(engine.suggestions.contains { $0.kind == .answer }, "the confirmed probe still becomes a card")
    }

    @MainActor
    func testProbeStreamsWhenNothingElseIsBeingWritten() async throws {
        let assistant = GatedAssistant()
        let (engine, transcript) = try makeEngine(assistant)

        engine.handleNewSegment(add("Sounds good to me", to: transcript), captureMode: .systemAndMicrophone)
        try await waitUntil { engine.draft?.text == "Probe answer" }
        assistant.release()
        try await waitUntil { engine.draft == nil && engine.suggestions.count == 1 }
    }

    // MARK: Screenshot

    @MainActor
    func testScreenshotGoesOnceAndNeverWithAProbe() async throws {
        let assistant = GatedAssistant()
        assistant.release()
        let (engine, transcript) = try makeEngine(assistant)
        engine.pendingScreenContext = ScreenContext(jpegData: Data([1, 2, 3]), capturedAt: Date(), pixelWidth: 1, pixelHeight: 1)

        engine.handleNewSegment(add("Sounds good to me", to: transcript), captureMode: .systemAndMicrophone)
        try await waitUntil { assistant.requests.count == 1 }
        XCTAssertNil(assistant.requests[0].screenContext, "an invisible probe never carries the screenshot")
        XCTAssertNotNil(engine.pendingScreenContext, "and doesn't use it up")

        engine.whatShouldISay()
        engine.recap()
        try await waitUntil { assistant.requests.count == 3 }
        XCTAssertEqual(assistant.requests.filter { $0.screenContext != nil }.count, 1, "sent with exactly one request")
        XCTAssertNotNil(assistant.requests[1].screenContext, "the next visible request gets it")
        XCTAssertNil(engine.pendingScreenContext)
    }

    // MARK: API key

    func testFailedKeychainReadIsRetried() {
        let store = FlakyKeyStore()
        let clock = TestClock()
        let provider = APIKeyProvider(store: store, now: { clock.now })

        XCTAssertFalse(provider.hasKey)
        store.fails = false
        XCTAssertFalse(provider.hasKey, "waits before reading again")
        XCTAssertEqual(store.reads, 1)

        clock.now = clock.now.addingTimeInterval(APIKeyProvider.retryInterval + 1)
        XCTAssertTrue(provider.hasKey, "recovers without a relaunch")
        XCTAssertEqual(provider.currentKey(), "sk-test")
        XCTAssertEqual(store.reads, 2, "a successful read is cached")
    }

    // MARK: Streams

    func testOpenAIStreamCompletes() throws {
        var parser = ChatStreamParser()
        XCTAssertEqual(try parser.consume(#"data: {"choices":[{"delta":{"content":"Hi"},"finish_reason":null}]}"#), "Hi")
        XCTAssertNil(try parser.consume(#"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#))
        XCTAssertNil(try parser.consume("data: [DONE]"))
        XCTAssertTrue(parser.isComplete)
        XCTAssertNoThrow(try parser.finish())
    }

    func testOpenAIStreamCutOffIsAnError() throws {
        var dropped = ChatStreamParser()
        _ = try dropped.consume(#"data: {"choices":[{"delta":{"content":"Half a sen"},"finish_reason":null}]}"#)
        XCTAssertThrowsError(try dropped.finish()) { error in
            guard case .network = error as? OpenAIError else { return XCTFail("expected a network error, got \(error)") }
        }

        var limited = ChatStreamParser()
        _ = try limited.consume(#"data: {"choices":[{"delta":{"content":"Long"},"finish_reason":"length"}]}"#)
        _ = try limited.consume("data: [DONE]")
        XCTAssertThrowsError(try limited.finish()) { XCTAssertEqual($0 as? OpenAIError, .truncated) }
    }

    func testOpenAIStreamErrorEventIsReported() {
        var parser = ChatStreamParser()
        XCTAssertThrowsError(try parser.consume(#"data: {"error":{"message":"model not loaded","type":"invalid_request_error"}}"#)) { error in
            guard case .http(let status, let message, _, _) = error as? OpenAIError else { return XCTFail("got \(error)") }
            XCTAssertEqual(message, "model not loaded")
            XCTAssertFalse((error as? OpenAIError)?.isRetryable ?? true, "status \(status) is not retried")
        }
    }

    func testAnthropicStreamCompletesOrReportsCutOff() throws {
        var complete = AnthropicStreamParser()
        XCTAssertEqual(try complete.consume(#"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}"#), "Hi")
        _ = try complete.consume(#"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#)
        _ = try complete.consume(#"data: {"type":"message_stop"}"#)
        XCTAssertNoThrow(try complete.finish())

        var limited = AnthropicStreamParser()
        _ = try limited.consume(#"data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"}}"#)
        _ = try limited.consume(#"data: {"type":"message_stop"}"#)
        XCTAssertThrowsError(try limited.finish()) { XCTAssertEqual($0 as? OpenAIError, .truncated) }

        var dropped = AnthropicStreamParser()
        _ = try dropped.consume(#"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Half"}}"#)
        XCTAssertThrowsError(try dropped.finish())
    }

    // MARK: Helpers

    @MainActor
    private func makeEngine(_ assistant: GatedAssistant) throws -> (SuggestionEngine, TranscriptStore) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RobustnessTests-\(UUID().uuidString)"))
        let settings = SettingsStore(defaults: defaults)
        settings.meetingMemoryEnabled = false
        let transcript = TranscriptStore()
        let keys = APIKeyRegistry(openAI: APIKeyProvider(store: FixedKeyStore(key: "sk-test"))) { _ in FixedKeyStore(key: nil) }
        let engine = SuggestionEngine(assistant: assistant, screenCapture: NoScreen(), transcript: transcript,
                                      settings: settings, keys: keys)
        return (engine, transcript)
    }

    @MainActor
    private func add(_ text: String, to transcript: TranscriptStore) -> TranscriptSegment {
        let segment = TranscriptSegment(source: .system, text: text, languageCode: "en", startedAt: Date(),
                                        endedAt: Date().addingTimeInterval(1), isQuestion: false)
        transcript.insert(segment)
        return segment
    }

    @MainActor
    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Streams one partial per request, then holds every request open until `release()`.
private final class GatedAssistant: MeetingAssisting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [AssistantRequest] = []
    private var released = false
    private var probeSent = false

    var requests: [AssistantRequest] { lock.withLock { recorded } }
    var probePartialSent: Bool { lock.withLock { probeSent } }
    func release() { lock.withLock { released = true } }

    func generate(
        _ request: AssistantRequest,
        onPartial: @escaping @MainActor @Sendable (AssistantPartial) -> Void
    ) async throws -> AssistantOutput {
        lock.withLock { recorded.append(request) }
        let isProbe = request.kind == .answer
        let text = isProbe ? "Probe answer" : "Manual answer"
        if request.kind == .answer || request.kind == .whatToSay {
            await onPartial(AssistantPartial(questionDetected: true, question: nil, answer: text))
            if isProbe { lock.withLock { probeSent = true } }
        }
        while !lock.withLock({ released }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        return AssistantOutput(questionDetected: true, text: text)
    }
}

private struct NoScreen: ScreenContextCapturing {
    func captureMainDisplay() async throws -> ScreenContext { throw CancellationError() }
}

private struct FixedKeyStore: APIKeyStoring {
    var key: String?
    func loadAPIKey() throws -> String? { key }
    func saveAPIKey(_ key: String) throws {}
    func deleteAPIKey() throws {}
}

private final class FlakyKeyStore: APIKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var failing = true
    private var count = 0
    var fails: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    var reads: Int { lock.withLock { count } }

    func loadAPIKey() throws -> String? {
        try lock.withLock {
            count += 1
            if failing { throw KeychainError.unexpectedStatus(-25308) }
            return "sk-test"
        }
    }
    func saveAPIKey(_ key: String) throws {}
    func deleteAPIKey() throws {}
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}
