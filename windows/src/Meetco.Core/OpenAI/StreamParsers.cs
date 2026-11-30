using System.Text.Json;
using System.Text.Json.Serialization;

namespace Meetco.Core.OpenAI;

/// <summary>
/// Parses the server-sent event lines of an OpenAI-compatible chat stream. Kept free of networking
/// so truncation and error handling can be tested directly.
/// </summary>
internal sealed class ChatStreamParser
{
    private string? _finishReason;

    /// <summary>True once <c>[DONE]</c> arrived; later lines are ignored.</summary>
    public bool IsComplete { get; private set; }

    /// <summary>Returns the text delta carried by <paramref name="line"/>, if any. Throws for refusals and mid-stream errors.</summary>
    public string? Consume(string line)
    {
        if (IsComplete || !line.StartsWith("data:", StringComparison.Ordinal)) return null;
        var payload = line[5..].Trim();
        if (payload == "[DONE]")
        {
            IsComplete = true;
            return null;
        }

        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(payload);
        }
        catch (JsonException)
        {
            return null;
        }
        using (document)
        {
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return null;
            // DeepSeek, LM Studio and Ollama report failures mid-stream as {"error": {...}}.
            if (root.TryGetProperty("error", out var error) && error.ValueKind == JsonValueKind.Object)
            {
                var message = error.TryGetProperty("message", out var m) && m.ValueKind == JsonValueKind.String ? m.GetString() : null;
                var code = error.TryGetProperty("code", out var c) && c.ValueKind == JsonValueKind.String ? c.GetString() : null;
                var type = error.TryGetProperty("type", out var t) && t.ValueKind == JsonValueKind.String ? t.GetString() : null;
                var transient = code == "rate_limit_exceeded"
                    || new[] { type, code }.Any(v => v is not null && (v.Contains("overload", StringComparison.OrdinalIgnoreCase) || v.Contains("server", StringComparison.OrdinalIgnoreCase)));
                throw OpenAIException.Http(transient ? 503 : 400, message ?? "Stream error", code);
            }
        }

        ChatCompletionChunk? chunk;
        try
        {
            chunk = JsonSerializer.Deserialize<ChatCompletionChunk>(payload, Json.Options);
        }
        catch (JsonException)
        {
            return null;
        }
        var choice = chunk?.Choices?.FirstOrDefault();
        if (choice is null) return null;
        if (choice.FinishReason is { } reason) _finishReason = reason;
        if (choice.Delta is not { } delta) return null;
        if (!string.IsNullOrEmpty(delta.Refusal)) throw OpenAIException.Http(200, "Refused: " + delta.Refusal, "refusal");
        return string.IsNullOrEmpty(delta.Content) ? null : delta.Content;
    }

    /// <summary>
    /// Call when the stream ends. Throws if the response stopped at the token limit or the connection
    /// closed before the server said it was done.
    /// </summary>
    public void Finish()
    {
        if (_finishReason == "length") throw OpenAIException.Truncated();
        if (!IsComplete && _finishReason is null)
            throw OpenAIException.Network("The connection closed before the response was complete.");
    }
}

/// <summary>
/// Parses the server-sent event lines of an Anthropic Messages API stream. Kept free of networking
/// so truncation and error handling can be tested directly.
/// </summary>
internal sealed class AnthropicStreamParser
{
    private string? _stopReason;

    /// <summary>True once <c>message_stop</c> arrived; later lines are ignored.</summary>
    public bool IsComplete { get; private set; }

    /// <summary>Returns the text delta carried by <paramref name="line"/>, if any. Throws for <c>error</c> events.</summary>
    public string? Consume(string line)
    {
        if (IsComplete || !line.StartsWith("data:", StringComparison.Ordinal)) return null;
        StreamEvent? streamEvent;
        try
        {
            streamEvent = JsonSerializer.Deserialize<StreamEvent>(line[5..].Trim(), Json.Options);
        }
        catch (JsonException)
        {
            return null;
        }
        switch (streamEvent?.Type)
        {
            case "content_block_delta" when streamEvent.Delta is { Type: "text_delta", Text: { Length: > 0 } text }:
                return text;
            case "message_delta" when streamEvent.Delta?.StopReason is { } reason:
                _stopReason = reason;
                return null;
            case "error":
                var status = streamEvent.Error?.Type == "overloaded_error" ? 529 : 500;
                throw OpenAIException.Http(status, streamEvent.Error?.Message ?? "Stream error", streamEvent.Error?.Type);
            case "message_stop":
                IsComplete = true;
                return null;
            default:
                return null;
        }
    }

    /// <summary>Call when the stream ends. Throws if the response stopped at the token limit or before <c>message_stop</c>.</summary>
    public void Finish()
    {
        if (_stopReason == "max_tokens") throw OpenAIException.Truncated();
        if (!IsComplete) throw OpenAIException.Network("The connection closed before the response was complete.");
    }

    private sealed class StreamEvent
    {
        [JsonPropertyName("type")] public string Type { get; set; } = "";
        [JsonPropertyName("delta")] public DeltaBody? Delta { get; set; }
        [JsonPropertyName("error")] public ErrorBody? Error { get; set; }
    }

    private sealed class DeltaBody
    {
        [JsonPropertyName("type")] public string? Type { get; set; }
        [JsonPropertyName("text")] public string? Text { get; set; }
        [JsonPropertyName("stop_reason")] public string? StopReason { get; set; }
    }

    private sealed class ErrorBody
    {
        [JsonPropertyName("type")] public string? Type { get; set; }
        [JsonPropertyName("message")] public string? Message { get; set; }
    }
}
