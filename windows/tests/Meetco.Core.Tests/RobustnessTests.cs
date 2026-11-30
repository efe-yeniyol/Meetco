using Meetco.Core.Assistant;
using Meetco.Core.Models;
using Meetco.Core.OpenAI;
using Meetco.Core.Session;
using Meetco.Core.Settings;
using Meetco.Core.Transcription;

namespace Meetco.Core.Tests;

/// <summary>Probe/draft/screenshot interplay, key read failures and cut-off streams (mirrors macOS RobustnessTests).</summary>
public class RobustnessTests
{
    /// <summary>Streams one partial per spoken request, then holds every request open until released.</summary>
    private sealed class GatedAssistant : IMeetingAssistant
    {
        private readonly TaskCompletionSource _released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public List<AssistantRequest> Requests { get; } = [];
        public bool ProbePartialSent { get; private set; }
        public void Release() => _released.TrySetResult();

        public async Task<AssistantOutput> GenerateAsync(AssistantRequest request, Action<AssistantPartial> onPartial, CancellationToken cancellationToken)
        {
            Requests.Add(request);
            var isProbe = request.Kind == SuggestionKind.Answer;
            var text = isProbe ? "Probe answer" : "Manual answer";
            if (request.Kind is SuggestionKind.Answer or SuggestionKind.WhatToSay)
            {
                await Task.Yield();
                onPartial(new AssistantPartial(true, null, text));
                if (isProbe) ProbePartialSent = true;
            }
            await _released.Task.WaitAsync(cancellationToken);
            return new AssistantOutput { QuestionDetected = true, Text = text };
        }
    }

    private sealed class FlakyKeyStore : IApiKeyStore
    {
        public bool Fails { get; set; } = true;
        public int Reads { get; private set; }
        public string? Load()
        {
            Reads++;
            if (Fails) throw new InvalidOperationException("Credential Manager unavailable");
            return "sk-test";
        }
        public void Save(string key) { }
        public void Delete() { }
    }

    private static (SuggestionEngine Engine, TranscriptStore Store) MakeEngine(IMeetingAssistant assistant)
    {
        var store = new TranscriptStore();
        var settings = new AppSettings { MeetingMemoryEnabled = false };
        var keys = new ApiKeyRegistry(new ApiKeyProvider(new MemoryKeyStore("sk-test")), _ => new MemoryKeyStore());
        return (new SuggestionEngine(assistant, null, store, settings, keys), store);
    }

    private static TranscriptSegment Phrase(TranscriptStore store, string text)
    {
        var now = DateTimeOffset.Now;
        var segment = new TranscriptSegment { Source = AudioSourceKind.System, Text = text, StartedAt = now.AddSeconds(-1), EndedAt = now, IsQuestion = false };
        store.Insert(segment);
        return segment;
    }

    private static async Task WaitUntil(Func<bool> condition)
    {
        var deadline = DateTime.UtcNow.AddSeconds(2);
        while (!condition())
        {
            if (DateTime.UtcNow > deadline) Assert.Fail("Timed out");
            await Task.Delay(10);
        }
    }

    [Fact]
    public void ProbeDoesNotTakeOverAnAnswerBeingWritten() => SingleThread.Run(async () =>
    {
        var assistant = new GatedAssistant();
        var (engine, store) = MakeEngine(assistant);

        engine.WhatShouldISay();
        await WaitUntil(() => engine.Draft?.Text == "Manual answer");

        engine.HandleNewSegment(Phrase(store, "Sounds good to me"), AudioCaptureMode.SystemAndMicrophone);
        await WaitUntil(() => assistant.ProbePartialSent);
        Assert.Equal(SuggestionKind.WhatToSay, engine.Draft?.Kind);
        Assert.Equal("Manual answer", engine.Draft?.Text);

        assistant.Release();
        await WaitUntil(() => engine.Draft is null && engine.Suggestions.Count == 2);
        Assert.Contains(engine.Suggestions, s => s.Kind == SuggestionKind.Answer);
    });

    [Fact]
    public void ProbeStreamsWhenNothingElseIsBeingWritten() => SingleThread.Run(async () =>
    {
        var assistant = new GatedAssistant();
        var (engine, store) = MakeEngine(assistant);
        engine.HandleNewSegment(Phrase(store, "Sounds good to me"), AudioCaptureMode.SystemAndMicrophone);
        await WaitUntil(() => engine.Draft?.Text == "Probe answer");
        assistant.Release();
        await WaitUntil(() => engine.Draft is null && engine.Suggestions.Count == 1);
    });

    [Fact]
    public void ScreenshotGoesOnceAndNeverWithAProbe() => SingleThread.Run(async () =>
    {
        var assistant = new GatedAssistant();
        assistant.Release();
        var (engine, store) = MakeEngine(assistant);
        engine.PendingScreenContext = new ScreenContext([1, 2, 3], DateTimeOffset.Now, 1, 1);

        engine.HandleNewSegment(Phrase(store, "Sounds good to me"), AudioCaptureMode.SystemAndMicrophone);
        await WaitUntil(() => assistant.Requests.Count == 1);
        Assert.Null(assistant.Requests[0].ScreenContext);
        Assert.NotNull(engine.PendingScreenContext);

        engine.WhatShouldISay();
        engine.Recap();
        await WaitUntil(() => assistant.Requests.Count == 3);
        Assert.Single(assistant.Requests, r => r.ScreenContext is not null);
        Assert.NotNull(assistant.Requests[1].ScreenContext);
        Assert.Null(engine.PendingScreenContext);
    });

    [Fact]
    public void FailedKeyReadIsRetried()
    {
        var store = new FlakyKeyStore();
        var now = DateTimeOffset.UnixEpoch;
        var provider = new ApiKeyProvider(store, () => now);

        Assert.False(provider.HasKey);
        store.Fails = false;
        Assert.False(provider.HasKey);
        Assert.Equal(1, store.Reads);

        now += ApiKeyProvider.RetryInterval + TimeSpan.FromSeconds(1);
        Assert.True(provider.HasKey);
        Assert.Equal("sk-test", provider.CurrentKey());
        Assert.Equal(2, store.Reads);
    }

    [Fact]
    public void OpenAIStreamCompletes()
    {
        var parser = new ChatStreamParser();
        Assert.Equal("Hi", parser.Consume("""data: {"choices":[{"delta":{"content":"Hi"},"finish_reason":null}]}"""));
        Assert.Null(parser.Consume("""data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"""));
        Assert.Null(parser.Consume("data: [DONE]"));
        Assert.True(parser.IsComplete);
        parser.Finish();
    }

    [Fact]
    public void OpenAIStreamCutOffIsAnError()
    {
        var dropped = new ChatStreamParser();
        dropped.Consume("""data: {"choices":[{"delta":{"content":"Half a sen"},"finish_reason":null}]}""");
        Assert.Equal(OpenAIErrorKind.Network, Assert.Throws<OpenAIException>(dropped.Finish).Kind);

        var limited = new ChatStreamParser();
        limited.Consume("""data: {"choices":[{"delta":{"content":"Long"},"finish_reason":"length"}]}""");
        limited.Consume("data: [DONE]");
        Assert.Equal(OpenAIErrorKind.Truncated, Assert.Throws<OpenAIException>(limited.Finish).Kind);
    }

    [Fact]
    public void OpenAIStreamErrorEventIsReported()
    {
        var parser = new ChatStreamParser();
        var error = Assert.Throws<OpenAIException>(() =>
            parser.Consume("""data: {"error":{"message":"model not loaded","type":"invalid_request_error"}}"""));
        Assert.Equal("model not loaded", error.Detail);
        Assert.False(error.IsRetryable);
    }

    [Fact]
    public void AnthropicStreamCompletesOrReportsCutOff()
    {
        var complete = new AnthropicStreamParser();
        Assert.Equal("Hi", complete.Consume("""data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}"""));
        complete.Consume("""data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}""");
        complete.Consume("""data: {"type":"message_stop"}""");
        complete.Finish();

        var limited = new AnthropicStreamParser();
        limited.Consume("""data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"}}""");
        limited.Consume("""data: {"type":"message_stop"}""");
        Assert.Equal(OpenAIErrorKind.Truncated, Assert.Throws<OpenAIException>(limited.Finish).Kind);

        var dropped = new AnthropicStreamParser();
        dropped.Consume("""data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Half"}}""");
        Assert.Throws<OpenAIException>(dropped.Finish);
    }
}
