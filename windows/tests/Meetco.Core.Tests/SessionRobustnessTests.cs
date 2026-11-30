using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading.Channels;
using Meetco.Core.Assistant;
using Meetco.Core.Audio;
using Meetco.Core.Models;
using Meetco.Core.OpenAI;
using Meetco.Core.Session;
using Meetco.Core.Settings;
using Meetco.Core.Transcription;
using static Meetco.Core.Tests.Signals;

namespace Meetco.Core.Tests;

// MARK: Meeting memory can't be wiped

public class MemoryWipeTests
{
    [Theory]
    [InlineData("""{"error": "rate limited"}""")]
    [InlineData("""{}""")]
    [InlineData("""{"suggested_answer": "Six weeks."}""")]
    public void ResponseWithoutMemoryFieldsIsInvalid(string json)
    {
        var error = Assert.Throws<AssistantException>(() => ResponseParser.Parse(json, SuggestionKind.Memory));
        Assert.Equal(AssistantErrorKind.InvalidResponse, error.Kind);
    }

    [Fact]
    public void GenuinelyEmptyMemoryStillParses()
    {
        var output = ResponseParser.Parse("""{"participants": [], "facts": []}""", SuggestionKind.Memory);
        Assert.True(output.Memory!.IsEmpty);
    }

    [Fact]
    public void EmptyUpdateDoesNotReplaceKnownMemory() => SingleThread.Run(async () =>
    {
        var now = DateTimeOffset.Now;
        var store = new TranscriptStore();
        var assistant = new ScriptedAssistant();
        var engine = new MeetingMemoryEngine(assistant, store, new AppSettings(), () => now);
        void Add(string text) => store.Insert(new TranscriptSegment { Source = AudioSourceKind.System, Text = text, StartedAt = now, EndedAt = now.AddSeconds(1) });

        assistant.Respond = _ => new AssistantOutput { Memory = new MeetingMemory { Participants = [new MeetingParticipant("Ayşe")], Facts = ["Budget is €50k"] } };
        Add(string.Concat(Enumerable.Repeat("Hi, I'm Ayşe from Acme. ", 8)));
        engine.SegmentAdded();
        await engine.WaitForUpdateAsync();
        Assert.Equal("Ayşe", engine.Memory.Participants[0].Name);

        // The model forgets everything: rejected like a failed update.
        assistant.Respond = _ => new AssistantOutput { Memory = new MeetingMemory { Summary = "Nothing." } };
        Add(string.Concat(Enumerable.Repeat("We talked about the rollout plan in detail. ", 10)));
        engine.SegmentAdded();
        await engine.WaitForUpdateAsync();
        Assert.Equal("Ayşe", engine.Memory.Participants[0].Name);
        Assert.Equal(["Budget is €50k"], engine.Memory.Facts);

        // Backs off, then retries the same lines (they were not marked processed).
        engine.SegmentAdded();
        Assert.Equal(2, assistant.Requests.Count);
        now += MeetingMemoryEngine.RetryDelay + TimeSpan.FromSeconds(1);
        assistant.Respond = _ => new AssistantOutput { Memory = new MeetingMemory { Participants = [new MeetingParticipant("Ayşe")], Facts = ["Rollout in six weeks"] } };
        engine.SegmentAdded();
        await engine.WaitForUpdateAsync();
        Assert.Equal(3, assistant.Requests.Count);
        Assert.Equal(assistant.Requests[1].Transcript.Select(l => l.Text), assistant.Requests[2].Transcript.Select(l => l.Text));
        Assert.Equal(["Rollout in six weeks"], engine.Memory.Facts);
    });
}

// MARK: Base URLs: no API key over plain HTTP to the internet

public class BaseUrlSecurityTests
{
    [Theory]
    [InlineData("http://localhost:11434/v1")]
    [InlineData("http://127.0.0.1:1234/v1")]
    [InlineData("http://127.5.6.7/v1")]
    [InlineData("http://[::1]:8080/v1")]
    [InlineData("http://gpu-box:11434/v1")]
    [InlineData("http://studio.local:1234/v1")]
    [InlineData("http://10.0.0.5/v1")]
    [InlineData("http://172.16.0.1/v1")]
    [InlineData("http://172.31.255.1/v1")]
    [InlineData("http://192.168.1.20:8000/v1")]
    [InlineData("http://[fe80::1]/v1")]
    [InlineData("http://[fd12:3456::1]/v1")]
    [InlineData("https://api.example.com/v1")]
    public void Allowed(string url)
    {
        Assert.Null(OpenAIConfiguration.BaseUrlProblem(url));
        Assert.NotNull(OpenAIConfiguration.ValidatedBaseUrl(url));
    }

    [Theory]
    [InlineData("http://api.openai.com/v1")]
    [InlineData("http://example.com/v1")]
    [InlineData("http://8.8.8.8/v1")]
    [InlineData("http://172.32.0.1/v1")]
    [InlineData("http://192.169.1.1/v1")]
    [InlineData("http://[2001:db8::1]/v1")]
    public void PlainHttpToTheInternetIsRejected(string url)
    {
        Assert.Null(OpenAIConfiguration.ValidatedBaseUrl(url));
        Assert.Contains("https://", OpenAIConfiguration.BaseUrlProblem(url));
        // Falls back to the (HTTPS) default, so the key never goes out unencrypted.
        Assert.Equal(OpenAIConfiguration.DefaultBaseUrl, OpenAIConfiguration.From(url).BaseUrl);
        Assert.Equal("wss", RealtimeWire.Url(OpenAIConfiguration.From(url).BaseUrl).Scheme);
    }

    [Fact]
    public void InvalidUrlHasAProblem() => Assert.Equal("Invalid URL", OpenAIConfiguration.BaseUrlProblem("not a url"));
}

// MARK: Live transcription

public class RealtimeRobustnessTests
{
    [Fact]
    public void CommitCarriesEventIdAndErrorsReportIt()
    {
        var commit = JsonNode.Parse(RealtimeWire.Commit("commit_1"))!;
        Assert.Equal("input_audio_buffer.commit", commit["type"]!.GetValue<string>());
        Assert.Equal("commit_1", commit["event_id"]!.GetValue<string>());
        Assert.StartsWith("commit_", RealtimeWire.NewCommitEventId());
        Assert.Equal(new RealtimeWire.ServerEvent.Error("bad", "commit_1"),
            RealtimeWire.Parse("""{"type":"error","error":{"message":"bad","event_id":"commit_1"}}"""));
        Assert.Equal(new RealtimeWire.ServerEvent.Error("bad"), RealtimeWire.Parse("""{"type":"error","error":{"message":"bad","event_id":null}}"""));
    }

    [Fact]
    public async Task ServerErrorFailsOnlyTheCommitItNames()
    {
        await using var server = new FakeRealtimeServer();
        var hub = server.Hub();
        var session = await server.OpenReadyAsync(hub);
        var first = Guid.NewGuid();
        var second = Guid.NewGuid();
        session.Send(new LiveAudioEvent.Audio(new float[1600]));
        session.Send(new LiveAudioEvent.Commit(first));
        var firstCommit = await server.NextAsync("input_audio_buffer.commit");
        session.Send(new LiveAudioEvent.Audio(new float[1600]));
        session.Send(new LiveAudioEvent.Commit(second));
        var secondCommit = await server.NextAsync("input_audio_buffer.commit");
        var firstTranscript = session.TranscriptAsync(first, TimeSpan.FromSeconds(10), CancellationToken.None);
        var secondTranscript = session.TranscriptAsync(second, TimeSpan.FromSeconds(10), CancellationToken.None);

        // An error about something else fails nobody.
        await server.SendAsync("""{"type":"error","error":{"message":"append rejected"}}""");
        await Task.Delay(150);
        Assert.False(firstTranscript.IsCompleted);
        Assert.False(secondTranscript.IsCompleted);

        // An error naming the second commit fails exactly that utterance, not the oldest one.
        await server.SendAsync($$$"""{"type":"error","error":{"message":"buffer too small","event_id":"{{{secondCommit["event_id"]}}}"}}""");
        var error = await Assert.ThrowsAsync<LiveTranscriptionException>(() => secondTranscript);
        Assert.Equal(LiveTranscriptionFailure.Failed, error.Failure);
        Assert.False(firstTranscript.IsCompleted);
        Assert.NotEqual(firstCommit["event_id"]!.GetValue<string>(), secondCommit["event_id"]!.GetValue<string>());

        // The next committed item still belongs to the first utterance.
        await server.SendAsync("""{"type":"input_audio_buffer.committed","item_id":"item_1"}""");
        await server.SendAsync("""{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"Hello"}""");
        Assert.Equal("Hello", await firstTranscript);
        hub.CloseAll();
    }

    [Fact]
    public async Task StopWaitsForTheLastLiveTranscriptBeforeClosing()
    {
        await using var server = new FakeRealtimeServer();
        var hub = server.Hub();
        var session = await server.OpenReadyAsync(hub);
        var chunk = Guid.NewGuid();
        session.Send(new LiveAudioEvent.Audio(new float[1600]));
        session.Send(new LiveAudioEvent.Commit(chunk));
        await server.NextAsync("input_audio_buffer.commit");
        var transcript = session.TranscriptAsync(chunk, TimeSpan.FromSeconds(10), CancellationToken.None);

        var closing = hub.CloseAllWhenSettledAsync();
        await Task.Delay(200);
        Assert.False(transcript.IsCompleted, "Closing must not fail the utterance that is still being transcribed");
        await server.SendAsync("""{"type":"input_audio_buffer.committed","item_id":"item_1"}""");
        await server.SendAsync("""{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"Last words"}""");
        Assert.Equal("Last words", await transcript);
        await closing.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.Null(hub.Session(AudioSourceKind.System));
        await server.Closed.Task.WaitAsync(TimeSpan.FromSeconds(5));
    }

    [Fact]
    public async Task ClosingIsBoundedWhenTheTranscriptNeverArrives()
    {
        await using var server = new FakeRealtimeServer();
        var hub = server.Hub();
        var session = await server.OpenReadyAsync(hub);
        session.Send(new LiveAudioEvent.Audio(new float[1600]));
        session.Send(new LiveAudioEvent.Commit(Guid.NewGuid()));
        await server.NextAsync("input_audio_buffer.commit");
        var started = DateTime.UtcNow;
        await hub.CloseAllWhenSettledAsync().WaitAsync(TimeSpan.FromSeconds(10));
        Assert.InRange(DateTime.UtcNow - started, TimeSpan.FromSeconds(2.5), TimeSpan.FromSeconds(6));
    }

    [Fact]
    public async Task UnclaimedResultsAreBounded()
    {
        // Without a key the session never connects, so every commit resolves at once and nobody collects it.
        var hub = new LiveTranscriptionHub(new ApiKeyProvider(new MemoryKeyStore()), () => OpenAIConfiguration.From(null));
        var session = (RealtimeTranscriptionSession)hub.Open(AudioSourceKind.System, "gpt-live-transcribe", null);
        for (var index = 0; index < 150; index++) session.Send(new LiveAudioEvent.Commit(Guid.NewGuid()));
        for (var attempt = 0; attempt < 100 && session.StoredCounts.Results < RealtimeTranscriptionSession.MaxStored; attempt++) await Task.Delay(10);
        await Task.Delay(100);
        Assert.Equal(RealtimeTranscriptionSession.MaxStored, session.StoredCounts.Results);
        hub.CloseAll();
    }

    /// <summary>A local stand-in for the Realtime API: records client events and sends what the test says.</summary>
    private sealed class FakeRealtimeServer : IAsyncDisposable
    {
        private readonly HttpListener _listener = new();
        private readonly Channel<JsonObject> _received = Channel.CreateUnbounded<JsonObject>();
        private readonly TaskCompletionSource<WebSocket> _socket = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public FakeRealtimeServer()
        {
            var probe = new TcpListener(IPAddress.Loopback, 0);
            probe.Start();
            var port = ((IPEndPoint)probe.LocalEndpoint).Port;
            probe.Stop();
            BaseUrl = $"http://127.0.0.1:{port}/v1";
            _listener.Prefixes.Add($"http://127.0.0.1:{port}/");
            _listener.Start();
            _ = AcceptAsync();
        }

        public string BaseUrl { get; }
        public TaskCompletionSource Closed { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public LiveTranscriptionHub Hub() =>
            new(new ApiKeyProvider(new MemoryKeyStore("sk-test")), () => OpenAIConfiguration.From(BaseUrl));

        public async Task<RealtimeTranscriptionSession> OpenReadyAsync(LiveTranscriptionHub hub)
        {
            var session = (RealtimeTranscriptionSession)hub.Open(AudioSourceKind.System, "gpt-live-transcribe", null);
            await NextAsync("session.update");
            await Task.Delay(100);   // The session is ready once its update is sent.
            return session;
        }

        public async Task<JsonObject> NextAsync(string type)
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            while (true)
            {
                var message = await _received.Reader.ReadAsync(timeout.Token);
                if (message["type"]?.GetValue<string>() == type) return message;
            }
        }

        public async Task SendAsync(string json)
        {
            var socket = await _socket.Task.WaitAsync(TimeSpan.FromSeconds(10));
            await socket.SendAsync(Encoding.UTF8.GetBytes(json), WebSocketMessageType.Text, true, CancellationToken.None);
        }

        private async Task AcceptAsync()
        {
            try
            {
                var context = await _listener.GetContextAsync();
                var socket = (await context.AcceptWebSocketAsync(null)).WebSocket;
                _socket.TrySetResult(socket);
                var buffer = new byte[1 << 16];
                using var message = new MemoryStream();
                while (true)
                {
                    var result = await socket.ReceiveAsync(buffer, CancellationToken.None);
                    if (result.MessageType == WebSocketMessageType.Close) break;
                    message.Write(buffer, 0, result.Count);
                    if (!result.EndOfMessage) continue;
                    if (JsonNode.Parse(Encoding.UTF8.GetString(message.ToArray())) is JsonObject json) _received.Writer.TryWrite(json);
                    message.SetLength(0);
                }
            }
            catch (Exception)
            {
                // The client aborted the connection.
            }
            Closed.TrySetResult();
        }

        public ValueTask DisposeAsync()
        {
            _listener.Close();
            return ValueTask.CompletedTask;
        }
    }
}

// MARK: Session controller

public class SessionControllerRobustnessTests
{
    private sealed class FakeCapture(AudioSourceKind kind, bool fails) : IAudioCapture
    {
        public AudioSourceKind Kind { get; } = kind;
        public Action<float[]>? OnSamples { get; private set; }
        public Action<Exception?>? OnStopped { get; private set; }

        public void Start(Action<float[]> onSamples, Action<Exception?> onStopped)
        {
            if (fails) throw new InvalidOperationException($"{Kind} unavailable");
            OnSamples = onSamples;
            OnStopped = onStopped;
        }

        public void Stop() { }
        public void Dispose() { }
    }

    private sealed class FakeFactory : IAudioCaptureFactory
    {
        public bool SystemFails { get; set; }
        public List<FakeCapture> Created { get; } = [];
        public IAudioCapture CreateSystemCapture() => Track(new FakeCapture(AudioSourceKind.System, SystemFails));
        public IAudioCapture CreateMicrophoneCapture(string? deviceId) => Track(new FakeCapture(AudioSourceKind.Microphone, false));

        public bool CanUseMicrophone(out string? problem)
        {
            problem = null;
            return true;
        }

        private FakeCapture Track(FakeCapture capture)
        {
            Created.Add(capture);
            return capture;
        }
    }

    private sealed class CountingTranscriber : ITranscriptionService
    {
        public int Calls;

        public Task<TranscriptionResult> TranscribeAsync(AudioChunk chunk, TranscriptionOptions options, CancellationToken cancellationToken)
        {
            Calls++;
            return Task.FromResult(new TranscriptionResult($"Sentence number {Calls} was said here.", "en"));
        }
    }

    private static (MeetingSessionController Session, FakeFactory Factory, TranscriptStore Store, AppSettings Settings) Make(string model, LiveTranscriptionHub? hub = null)
    {
        var settings = new AppSettings { TranscriptionModel = model, AutoSuggest = false };
        var keys = new ApiKeyProvider(new MemoryKeyStore("sk-test"));
        var store = new TranscriptStore();
        var factory = new FakeFactory();
        var transcription = new TranscriptionCoordinator(new CountingTranscriber(), store, settings);
        var suggestions = new SuggestionEngine(new ScriptedAssistant(), null, store, settings, new ApiKeyRegistry(keys, _ => new MemoryKeyStore()));
        var session = new MeetingSessionController(settings, factory, keys, transcription, store, suggestions, liveTranscription: hub);
        return (session, factory, store, settings);
    }

    [Fact]
    public void SystemInterruptionKeepsTheUtteranceInProgress() => SingleThread.Run(async () =>
    {
        var (session, factory, store, settings) = Make("gpt-transcribe");
        settings.CaptureMode = AudioCaptureMode.SystemOnly;
        session.Start();
        await Task.Delay(20);
        var system = factory.Created.Single();
        system.OnSamples!(Tone(2));
        system.OnStopped!(new InvalidOperationException("device changed"));
        await Task.Delay(100);
        Assert.Single(store.Segments);
        session.Stop();
        await Task.Delay(20);
    });

    [Fact]
    public void FailedCaptureStartClosesItsLiveConnection() => SingleThread.Run(async () =>
    {
        var hub = new LiveTranscriptionHub(new ApiKeyProvider(new MemoryKeyStore()), () => OpenAIConfiguration.From(null));
        var (session, factory, _, _) = Make("gpt-live-transcribe", hub);
        factory.SystemFails = true;
        session.Start();
        await Task.Delay(20);
        Assert.Equal(SessionState.Listening, session.State);
        Assert.Null(hub.Session(AudioSourceKind.System));
        Assert.NotNull(hub.Session(AudioSourceKind.Microphone));
        session.Stop();
        await Task.Delay(20);
    });
}

// MARK: Whisper model downloads

public class WhisperDownloadTests
{
    /// <summary>Serves a body that only finishes when the test says so, and counts requests.</summary>
    private sealed class GatedHandler : HttpMessageHandler
    {
        public int Requests;
        public TaskCompletionSource Release { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public TaskCompletionSource Canceled { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Interlocked.Increment(ref Requests);
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StreamContent(new GatedStream(this)) });
        }

        private sealed class GatedStream(GatedHandler handler) : Stream
        {
            private bool _sent;

            public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
            {
                if (!_sent)
                {
                    _sent = true;
                    buffer.Span[0] = 1;
                    return 1;
                }
                try
                {
                    await handler.Release.Task.WaitAsync(cancellationToken);
                }
                catch (OperationCanceledException)
                {
                    handler.Canceled.TrySetResult();
                    throw;
                }
                return 0;
            }

            public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();
            public override bool CanRead => true;
            public override bool CanSeek => false;
            public override bool CanWrite => false;
            public override long Length => throw new NotSupportedException();
            public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
            public override void Flush() { }
            public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        }
    }

    private static string Folder() => Path.Combine(Path.GetTempPath(), "meetco-download-" + Guid.NewGuid());

    [Fact]
    public async Task ConcurrentRequestsShareOneDownload()
    {
        var handler = new GatedHandler();
        var store = new WhisperModelStore(Folder(), new HttpClient(handler));
        var first = store.DownloadAsync(WhisperModelSize.Base, null, CancellationToken.None);
        var second = store.DownloadAsync(WhisperModelSize.Base, null, CancellationToken.None);
        await Task.Delay(100);
        Assert.Equal(1, handler.Requests);
        handler.Release.TrySetResult();
        // One byte can't match the checksum: both callers see the same failure of the one transfer.
        await Assert.ThrowsAsync<IOException>(() => first);
        await Assert.ThrowsAsync<IOException>(() => second);
        Assert.False(File.Exists(store.PathFor(WhisperModelSize.Base) + ".download"));
    }

    [Fact]
    public async Task ClosingOneWindowKeepsTheOtherDownloadAndTheLastCancels()
    {
        var handler = new GatedHandler();
        var store = new WhisperModelStore(Folder(), new HttpClient(handler));
        using var settingsWindow = new CancellationTokenSource();
        using var welcomeWindow = new CancellationTokenSource();
        var first = store.DownloadAsync(WhisperModelSize.Base, null, settingsWindow.Token);
        var second = store.DownloadAsync(WhisperModelSize.Base, null, welcomeWindow.Token);
        await Task.Delay(100);

        settingsWindow.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => first);
        await Task.Delay(100);
        Assert.False(handler.Canceled.Task.IsCompleted, "Another window still waits for the download");
        Assert.False(second.IsCompleted);

        welcomeWindow.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => second);
        await handler.Canceled.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(1, handler.Requests);
    }
}
