import Foundation

/// Abstraction over the OpenAI REST API so services can be tested with fakes.
protocol OpenAIClientProtocol: ModelListing {
    func createChatCompletion(_ request: ChatCompletionRequest) async throws -> ChatCompletionResponse
    /// Streams content deltas of a chat completion (server-sent events).
    func streamChatCompletion(_ request: ChatCompletionRequest) -> AsyncThrowingStream<String, Error>
    func createTranscription(audio: Data, filename: String, options: TranscriptionOptions, verbose: Bool) async throws -> TranscriptionResponse
    func listModels(apiKeyOverride: String?) async throws -> [String]
}

/// Thin, dependency-free OpenAI client built on URLSession.
///
/// - Uses the user's own API key from the Keychain (via `APIKeyProvider`).
/// - Retries transient failures (429, 5xx, network) with exponential backoff.
/// - Never logs credentials or request bodies.
final class OpenAIClient: OpenAIClientProtocol {
    struct RetryPolicy: Sendable {
        var maxRetries = 2
        var baseDelay: TimeInterval = 0.8
        var maxDelay: TimeInterval = 8
    }

    private let keyProvider: APIKeyProvider
    private let session: URLSession
    private let configuration: @Sendable () -> OpenAIConfiguration
    private let retryPolicy: RetryPolicy
    private let requiresAPIKey: Bool

    /// - Parameter requiresAPIKey: false for local servers (Ollama, LM Studio) that accept requests without a key.
    init(
        keyProvider: APIKeyProvider,
        configuration: @escaping @Sendable () -> OpenAIConfiguration = { OpenAIConfiguration.current() },
        requiresAPIKey: Bool = true,
        retryPolicy: RetryPolicy = RetryPolicy()
    ) {
        self.keyProvider = keyProvider
        self.configuration = configuration
        self.requiresAPIKey = requiresAPIKey
        self.retryPolicy = retryPolicy
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = 120
        sessionConfiguration.timeoutIntervalForResource = 300
        sessionConfiguration.httpAdditionalHeaders = ["User-Agent": "Meetco/1.0 (macOS)"]
        sessionConfiguration.urlCache = nil
        self.session = URLSession(configuration: sessionConfiguration)
    }

    // MARK: Endpoints

    func createChatCompletion(_ request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        let body = try request.encodedBody()
        return try await send(path: "chat/completions", method: "POST", body: body, contentType: "application/json")
    }

    func streamChatCompletion(_ request: ChatCompletionRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var streamingRequest = request
                    streamingRequest.stream = true
                    let urlRequest = try self.makeRequest(
                        path: "chat/completions",
                        method: "POST",
                        body: try streamingRequest.encodedBody(),
                        contentType: "application/json",
                        apiKeyOverride: nil
                    )
                    try await self.streamEvents(urlRequest, continuation: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Opens a connection to the API host ahead of time so the first real request is faster.
    func warmUp() async {
        guard keyProvider.hasKey || !requiresAPIKey else { return }
        _ = try? await listModels(apiKeyOverride: nil)
    }

    func createTranscription(
        audio: Data,
        filename: String,
        options: TranscriptionOptions,
        verbose: Bool
    ) async throws -> TranscriptionResponse {
        var form = MultipartFormData()
        form.addFile(name: "file", filename: filename, mimeType: "audio/wav", data: audio)
        form.addField(name: "model", value: options.model)
        if ModelCatalog.usesLegacyTranscriptionParameters(options.model) {
            form.addField(name: "response_format", value: verbose ? "verbose_json" : "json")
            form.addField(name: "temperature", value: "0")
            if let language = options.languageCode { form.addField(name: "language", value: language) }
        } else if let language = options.languageCode {
            form.addField(name: "languages[]", value: language)
        }
        if let prompt = options.prompt, !prompt.isEmpty { form.addField(name: "prompt", value: prompt) }
        return try await send(
            path: "audio/transcriptions",
            method: "POST",
            body: form.finalized(),
            contentType: form.contentType
        )
    }

    func listModels(apiKeyOverride: String? = nil) async throws -> [String] {
        let response: ModelListResponse = try await send(
            path: "models",
            method: "GET",
            body: nil,
            contentType: nil,
            apiKeyOverride: apiKeyOverride,
            retry: false
        )
        return response.data.map(\.id).sorted()
    }

    // MARK: Transport

    private func makeRequest(
        path: String,
        method: String,
        body: Data?,
        contentType: String?,
        apiKeyOverride: String?
    ) throws -> URLRequest {
        let apiKey = (apiKeyOverride ?? keyProvider.currentKey())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if apiKey.isEmpty && requiresAPIKey { throw OpenAIError.missingAPIKey }
        let config = configuration()
        var request = URLRequest(url: config.baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = config.requestTimeout
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.httpBody = body
        return request
    }

    /// Reads server-sent events and yields content deltas. Retries only before any content arrived.
    private func streamEvents(_ request: URLRequest, continuation: AsyncThrowingStream<String, Error>.Continuation) async throws {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            var yieldedContent = false
            do {
                let (bytes, response): (URLSession.AsyncBytes, URLResponse)
                do {
                    (bytes, response) = try await session.bytes(for: request)
                } catch let error as URLError {
                    if error.code == .cancelled { throw CancellationError() }
                    throw OpenAIError.network(error.localizedDescription)
                }
                guard let http = response as? HTTPURLResponse else { throw OpenAIError.network("Invalid response") }
                guard (200..<300).contains(http.statusCode) else {
                    var data = Data()
                    for try await byte in bytes {
                        data.append(byte)
                        if data.count > 65_536 { break }
                    }
                    throw Self.httpError(http, data: data, path: request.url?.path ?? "")
                }
                var parser = ChatStreamParser()
                for try await line in bytes.lines {
                    if let content = try parser.consume(line) {
                        yieldedContent = true
                        continuation.yield(content)
                    }
                    if parser.isComplete { break }
                }
                try parser.finish()
                return
            } catch let error as OpenAIError where error.isRetryable && !yieldedContent && attempt < retryPolicy.maxRetries {
                attempt += 1
                let delay = error.retryAfter.map { min($0, retryPolicy.maxDelay) } ?? retryPolicy.baseDelay * pow(2, Double(attempt - 1))
                try await Task.sleep(for: .seconds(delay))
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                throw OpenAIError.network(error.localizedDescription)
            }
        }
    }

    private static func httpError(_ http: HTTPURLResponse, data: Data, path: String) -> OpenAIError {
        let envelope = try? JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data)
        let message = envelope?.error.message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
        let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        Log.network.error("HTTP \(http.statusCode) from \(path, privacy: .public)")
        return .http(status: http.statusCode, message: message, code: envelope?.error.code, retryAfter: retryAfter)
    }

    private func send<Response: Decodable>(
        path: String,
        method: String,
        body: Data?,
        contentType: String?,
        apiKeyOverride: String? = nil,
        retry: Bool = true
    ) async throws -> Response {
        let request = try makeRequest(path: path, method: method, body: body, contentType: contentType, apiKeyOverride: apiKeyOverride)

        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                let data = try await perform(request)
                do {
                    return try JSONDecoder().decode(Response.self, from: data)
                } catch {
                    throw OpenAIError.decoding(String(describing: error))
                }
            } catch let error as OpenAIError where retry && error.isRetryable && attempt < retryPolicy.maxRetries {
                attempt += 1
                let backoff = min(retryPolicy.maxDelay, retryPolicy.baseDelay * pow(2, Double(attempt - 1)))
                let delay = error.retryAfter.map { min($0, retryPolicy.maxDelay) } ?? backoff * Double.random(in: 0.8...1.2)
                Log.network.notice("Retrying \(path, privacy: .public) (attempt \(attempt)) in \(delay, format: .fixed(precision: 1))s")
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw OpenAIError.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw OpenAIError.network("Invalid response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.httpError(http, data: data, path: request.url?.path ?? "")
        }
        return data
    }
}

// MARK: - Stream parsing

/// Parses the server-sent event lines of an OpenAI-compatible chat stream. Kept free of networking
/// so truncation and error handling can be tested directly.
struct ChatStreamParser {
    /// True once `[DONE]` arrived; later lines are ignored.
    private(set) var isComplete = false
    private var finishReason: String?
    private let decoder = JSONDecoder()

    /// Returns the text delta carried by `line`, if any. Throws for refusals and mid-stream errors.
    mutating func consume(_ line: String) throws -> String? {
        guard !isComplete, line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" {
            isComplete = true
            return nil
        }
        let data = Data(payload.utf8)
        guard let chunk = try? decoder.decode(ChatCompletionChunk.self, from: data) else {
            // DeepSeek, LM Studio and Ollama report failures mid-stream as {"error": {...}}.
            if let envelope = try? decoder.decode(OpenAIErrorEnvelope.self, from: data) {
                let body = envelope.error
                let transient = body.code == "rate_limit_exceeded"
                    || [body.type, body.code].compactMap { $0?.lowercased() }.contains { $0.contains("overload") || $0.contains("server") }
                throw OpenAIError.http(status: transient ? 503 : 400, message: body.message ?? "Stream error", code: body.code, retryAfter: nil)
            }
            return nil
        }
        guard let choice = chunk.choices.first else { return nil }
        if let refusal = choice.delta.refusal, !refusal.isEmpty {
            throw OpenAIError.http(status: 200, message: "Refused: \(refusal)", code: "refusal", retryAfter: nil)
        }
        if let reason = choice.finishReason { finishReason = reason }
        guard let content = choice.delta.content, !content.isEmpty else { return nil }
        return content
    }

    /// Call when the byte stream ends. Throws if the response stopped at the token limit or the
    /// connection closed before the server said it was done.
    func finish() throws {
        if finishReason == "length" { throw OpenAIError.truncated }
        guard isComplete || finishReason != nil else {
            throw OpenAIError.network("The connection closed before the response was complete.")
        }
    }
}
