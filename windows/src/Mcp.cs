using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace PWASim;

// `PWASim.exe mcp`: a Model Context Protocol server on stdin/stdout, for Claude Code, Codex, Cursor
// and other agents (docs/mcp.md). Port of macos/Sources/PWASim/MCPBridge.swift. It answers discovery
// itself and passes each tool call to the running app over a named pipe only this user can open,
// starting the app if needed. Nothing listens on the network. stdout carries only MCP messages.

static class AgentPipe
{
    /// `-mcpSocket <name>` on either side keeps a second PWASim (a test build) apart from the first.
    public static string Name(Args a) => a.Get("mcpSocket") ?? DefaultName;
    public static string DefaultName => "PWASim-mcp-" + Environment.UserName;
    /// Held by the app that serves agents, so there is only one and the bridge can tell it is there.
    public static string Lock(string pipe) => @"Local\" + pipe + "-app";

    static readonly JsonSerializerOptions Plain = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    public static void Write(Stream s, JsonNode o)
    {
        s.Write(Encoding.UTF8.GetBytes(o.ToJsonString(Plain) + "\n"));
        s.Flush();
    }

    /// One message is one line of JSON.
    public static byte[]? ReadLine(Stream s)
    {
        var all = new MemoryStream();
        var buf = new byte[1 << 16];
        while (true)
        {
            int n;
            try { n = s.Read(buf, 0, buf.Length); } catch (IOException) { return null; }
            if (n <= 0) return null;
            var i = Array.IndexOf(buf, (byte)10, 0, n);
            all.Write(buf, 0, i < 0 ? n : i);
            if (i >= 0) return all.ToArray();
        }
    }
}

sealed class McpBridge
{
    // Revision 2026-07-28 has no handshake: every request names its version. Earlier clients open
    // with `initialize`. Both are served, as the specification's "dual-era server" describes.
    const string Modern = "2026-07-28";
    static readonly string[] Legacy = { "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };
    public static string Version => typeof(McpBridge).Assembly.GetName().Version?.ToString(3) ?? "dev";

    readonly string _pipe;
    readonly string _instructions;
    readonly JsonArray _tools = new();
    readonly Stream _out = Console.OpenStandardOutput();
    readonly object _outLock = new(), _stateLock = new();
    readonly HashSet<string> _cancelled = new();
    string _client = "agent";

    sealed class RpcError : Exception
    {
        public int Code { get; }
        public JsonNode? Extra { get; }
        public RpcError(int code, string message, JsonNode? extra = null) : base(message) { Code = code; Extra = extra; }
    }

    McpBridge(string pipe)
    {
        _pipe = pipe;
        var o = Res.Path("mcp-tools.json") is { } p ? JsonNode.Parse(File.ReadAllText(p)) as JsonObject : null;
        _instructions = o?["instructions"]?.GetValue<string>() ?? "";
        foreach (var t in o?["tools"]?.AsArray() ?? new JsonArray())
        {
            if (t is not JsonObject tool) continue;
            if (tool["platforms"] is JsonArray ps && !ps.Any(x => x?.GetValue<string>() == "windows")) continue;
            var c = (JsonObject)tool.DeepClone();
            c.Remove("platforms");
            _tools.Add(c);
        }
    }

    public static int Run(Args args)
    {
        var b = new McpBridge(AgentPipe.Name(args));
        var running = new List<Task>();
        using var input = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false));
        while (input.ReadLine() is { } line)
        {
            if (string.IsNullOrWhiteSpace(line)) continue;
            running.RemoveAll(t => t.IsCompleted);
            if (b.Receive(line) is { } work) running.Add(work);
        }
        Task.WaitAll(running.ToArray(), 5000);   // stdin closed: let calls that are nearly done answer
        return 0;
    }

    // ------------------------------------------------------------------ JSON-RPC

    void Send(JsonNode o) { lock (_outLock) { try { AgentPipe.Write(_out, o); } catch (IOException) { } } }

    static JsonObject Error(JsonNode? id, int code, string message, JsonNode? data = null)
    {
        var e = new JsonObject { ["code"] = code, ["message"] = message };
        if (data != null) e["data"] = data;
        return new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id?.DeepClone(), ["error"] = e };
    }

    /// Tool calls run beside other messages; everything else is answered at once.
    Task? Receive(string line)
    {
        JsonNode? any;
        try { any = JsonNode.Parse(line); } catch (JsonException) { Send(Error(null, -32700, "Parse error")); return null; }
        if (any is JsonArray batch)   // only revision 2025-03-26 has batches
            return Task.Run(() =>
            {
                var replies = new JsonArray();
                foreach (var m in batch) if (m is JsonObject o && Answer(o) is { } r) replies.Add(r);
                if (replies.Count > 0) Send(replies);
            });
        if (any is not JsonObject msg) { Send(Error(null, -32600, "Invalid request")); return null; }
        if (Str(msg["method"]) == "tools/call" && msg["id"] != null)
            return Task.Run(() =>
            {
                var r = Answer(msg);
                bool dropped;
                lock (_stateLock) dropped = _cancelled.Remove(msg["id"]!.ToJsonString());
                if (r != null && !dropped) Send(r);
            });
        if (Answer(msg) is { } reply) Send(reply);
        return null;
    }

    static string? Str(JsonNode? n) => n is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;

    /// The reply to one message, or null for a notification.
    JsonObject? Answer(JsonObject m)
    {
        var method = Str(m["method"]) ?? "";
        var ps = m["params"] as JsonObject ?? new JsonObject();
        if (m["id"] is not { } id)
        {
            if (method == "notifications/cancelled" && ps["requestId"] is { } r) lock (_stateLock) _cancelled.Add(r.ToJsonString());
            return null;
        }
        try
        {
            if (method.Length == 0) throw new RpcError(-32600, "Invalid request");
            var meta = ps["_meta"] as JsonObject;
            var asked = Str(meta?["io.modelcontextprotocol/protocolVersion"]);
            if (asked != null)
            {
                if (asked != Modern)
                    throw new RpcError(-32022, "Unsupported protocol version", new JsonObject
                    {
                        ["supported"] = new JsonArray(Legacy.Prepend(Modern).Select(v => (JsonNode)v).ToArray()), ["requested"] = asked,
                    });
                if (meta!["io.modelcontextprotocol/clientCapabilities"] is not JsonObject)
                    throw new RpcError(-32602, "Missing _meta field io.modelcontextprotocol/clientCapabilities");
                NoteClient(meta["io.modelcontextprotocol/clientInfo"]);
            }
            var result = Result(method, ps);
            if (asked != null)
            {
                result["resultType"] = "complete";
                result["_meta"] = new JsonObject { ["io.modelcontextprotocol/serverInfo"] = ServerInfo() };
                if (method is "tools/list" or "server/discover") { result["ttlMs"] = 3_600_000; result["cacheScope"] = "public"; }
            }
            return new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id.DeepClone(), ["result"] = result };
        }
        catch (RpcError e) { return Error(id, e.Code, e.Message, e.Extra); }
        catch (Exception e) { return Error(id, -32603, e.Message); }
    }

    static JsonObject ServerInfo() => new() { ["name"] = "pwasim", ["title"] = "PWASim", ["version"] = Version };

    void NoteClient(JsonNode? info)
    {
        var n = Str(info?["title"]) ?? Str(info?["name"]);
        if (!string.IsNullOrEmpty(n)) lock (_stateLock) _client = n.Length > 40 ? n[..40] : n;
    }

    JsonObject Result(string method, JsonObject ps)
    {
        switch (method)
        {
            case "initialize":
            {
                var v = Str(ps["protocolVersion"]) ?? "";
                NoteClient(ps["clientInfo"]);
                return new JsonObject
                {
                    ["protocolVersion"] = Legacy.Contains(v) ? v : Legacy[0],
                    ["capabilities"] = new JsonObject { ["tools"] = new JsonObject() },
                    ["serverInfo"] = ServerInfo(), ["instructions"] = _instructions,
                };
            }
            case "server/discover":
                return new JsonObject
                {
                    ["supportedVersions"] = new JsonArray(Modern),
                    ["capabilities"] = new JsonObject { ["tools"] = new JsonObject() }, ["instructions"] = _instructions,
                };
            case "ping": return new JsonObject();
            case "tools/list": return new JsonObject { ["tools"] = _tools.DeepClone() };
            case "tools/call":
            {
                var name = Str(ps["name"]);
                if (name == null || !_tools.Any(t => Str(t?["name"]) == name)) throw new RpcError(-32602, $"Unknown tool: {name ?? "none"}");
                return Call(name, ps["arguments"] as JsonObject);
            }
            default: throw new RpcError(-32601, $"Method not found: {method}");
        }
    }

    // ------------------------------------------------------------------ the app

    static JsonObject Failure(string text) => new()
    {
        ["content"] = new JsonArray(new JsonObject { ["type"] = "text", ["text"] = text }), ["isError"] = true,
    };

    JsonObject Call(string tool, JsonObject? args)
    {
        if (Settings.Load().AllowAgents == false) return Failure("PWASim doesn't accept agents: the user turned off Develop › Allow AI Agents (MCP).");
        using var pipe = Connect(500) ?? Reach();
        if (pipe == null) return Failure("PWASim didn't start or isn't answering. Ask the user to open PWASim and check Develop › Allow AI Agents (MCP).");
        try
        {
            string who;
            lock (_stateLock) who = _client;
            AgentPipe.Write(pipe, new JsonObject { ["tool"] = tool, ["args"] = args?.DeepClone() ?? new JsonObject(), ["client"] = who });
            if (AgentPipe.ReadLine(pipe) is { } line && JsonNode.Parse(line) is JsonObject r) return r;
        }
        catch (IOException) { }
        return Failure("PWASim closed before it answered. It may have been quit; the next call starts it again.");
    }

    NamedPipeClientStream? Connect(int ms)
    {
        var p = new NamedPipeClientStream(".", _pipe, PipeDirection.InOut, PipeOptions.CurrentUserOnly);
        try { p.Connect(ms); return p; }
        catch (Exception e) when (e is TimeoutException or IOException or UnauthorizedAccessException) { p.Dispose(); return null; }
    }

    /// Start the app in the background and wait until it listens. A lock keeps two agents from starting two.
    NamedPipeClientStream? Reach()
    {
        using var starting = new Mutex(false, @"Local\" + _pipe + "-start");
        var held = false;
        try
        {
            try { held = starting.WaitOne(TimeSpan.FromSeconds(40)); } catch (AbandonedMutexException) { held = true; }
            if (Connect(200) is { } p) return p;
            if (!AppIsUp()) Start();
            var end = DateTime.UtcNow.AddSeconds(25);
            while (DateTime.UtcNow < end)
            {
                if (Connect(300) is { } q) return q;
                Thread.Sleep(100);
            }
            return null;
        }
        finally { if (held) starting.ReleaseMutex(); }
    }

    bool AppIsUp()
    {
        if (!Mutex.TryOpenExisting(AgentPipe.Lock(_pipe), out var m)) return false;
        m.Dispose();
        return true;
    }

    /// Through `start`, so the app neither inherits this process's stdin and stdout nor ends with the
    /// agent: clients stop the whole process tree of a server.
    void Start()
    {
        var exe = Environment.ProcessPath!;
        var extra = _pipe == AgentPipe.DefaultName ? "" : $" -mcpSocket \"{_pipe}\"";
        var info = OperatingSystem.IsWindows()
            ? new ProcessStartInfo("cmd.exe", $"/c start \"\" \"{exe}\" -agentLaunch YES{extra}") { UseShellExecute = true, WindowStyle = ProcessWindowStyle.Hidden }
            : new ProcessStartInfo(exe, $"-agentLaunch YES{extra}") { RedirectStandardInput = true, RedirectStandardOutput = true };
        try { Process.Start(info)?.Dispose(); } catch (Exception e) { Console.Error.WriteLine("PWASim: " + e.Message); }
    }
}

/// The app's end: one connection carries one call and its answer.
sealed class AgentServer
{
    readonly string _pipe;
    readonly Func<string, JsonObject, string, Task<JsonObject>> _onCall;
    CancellationTokenSource? _stop;
    Mutex? _lock;
    public string? Problem { get; private set; }
    public bool Running => _stop != null;

    public AgentServer(string pipe, Func<string, JsonObject, string, Task<JsonObject>> onCall) { _pipe = pipe; _onCall = onCall; }

    public void Start()
    {
        if (_stop != null) return;
        var l = new Mutex(false, AgentPipe.Lock(_pipe), out var first);
        if (!first) { l.Dispose(); Problem = "another PWASim window already serves agents"; return; }
        _lock = l;
        Problem = null;
        _stop = new CancellationTokenSource();
        _ = ListenAsync(_stop.Token);
    }

    public void Stop()
    {
        _stop?.Cancel(); _stop = null;
        _lock?.Dispose(); _lock = null;
    }

    async Task ListenAsync(CancellationToken stop)
    {
        while (!stop.IsCancellationRequested)
        {
            NamedPipeServerStream? p = null;
            try
            {
                p = new NamedPipeServerStream(_pipe, PipeDirection.InOut, NamedPipeServerStream.MaxAllowedServerInstances,
                    PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                await p.WaitForConnectionAsync(stop).ConfigureAwait(false);
                var c = p;
                _ = Task.Run(() => ServeAsync(c));
            }
            catch (OperationCanceledException) { p?.Dispose(); return; }
            catch (Exception e)
            {
                p?.Dispose();
                Problem = e.Message;
                try { await Task.Delay(1000, stop).ConfigureAwait(false); } catch (OperationCanceledException) { return; }
            }
        }
    }

    async Task ServeAsync(NamedPipeServerStream p)
    {
        using (p)
        {
            try
            {
                if (AgentPipe.ReadLine(p) is not { } line || JsonNode.Parse(line) is not JsonObject m) return;
                var r = await _onCall(m["tool"]?.GetValue<string>() ?? "", m["args"] as JsonObject ?? new JsonObject(), m["client"]?.GetValue<string>() ?? "agent").ConfigureAwait(false);
                AgentPipe.Write(p, r);
                if (OperatingSystem.IsWindows()) p.WaitForPipeDrain();
            }
            catch (Exception e) when (e is IOException or JsonException) { }
        }
    }
}
