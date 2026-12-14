using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace PWASim;

// Port of the PushService in macos/Sources/PWASim/Services.swift.
// PWASim is the push service for subscriptions made inside it. Each subscription gets an endpoint
// on localhost; a backend can send a real encrypted Web Push to it (VAPID auth is accepted but not
// checked), and PWASim decrypts it with the subscription's keys and delivers it to the device.
// The same listener serves the bundled test page at /test/.

public sealed class Subscription
{
    public string Id { get; set; } = "";
    public string Origin { get; set; } = "";
    public string Scope { get; set; } = "";
    public string ApplicationServerKey { get; set; } = "";
    public string PrivateKey { get; set; } = "";   // P-256 private scalar d, base64
    public string PublicKey { get; set; } = "";    // uncompressed point (65 bytes), base64url
    public string Auth { get; set; } = "";         // 16-byte auth secret, base64url
}

public sealed class PushService
{
    public const int PreferredPort = 47811;
    public int Port { get; private set; }
    public event Action<Subscription, byte[]>? Pushed;
    public event Action<string>? Log;
    TcpListener? _listener;
    readonly string _store;

    public PushService(string storePath) { _store = storePath; }

    public string TestPageUrl => $"http://localhost:{Port}/test/";

    public void Start()
    {
        foreach (var p in new[] { PreferredPort, 0 })
        {
            try
            {
                var l = new TcpListener(IPAddress.Loopback, p);
                l.Start();
                _listener = l;
                Port = ((IPEndPoint)l.LocalEndpoint).Port;
                _ = AcceptLoop(l);
                return;
            }
            catch (SocketException) { }
        }
    }

    async Task AcceptLoop(TcpListener l)
    {
        while (true)
        {
            TcpClient c;
            try { c = await l.AcceptTcpClientAsync(); } catch { return; }
            _ = Task.Run(() => Serve(c));
        }
    }

    // ------------------------------------------------------------------ subscriptions

    Dictionary<string, Subscription> Load()
    {
        try { return JsonSerializer.Deserialize<Dictionary<string, Subscription>>(File.ReadAllText(_store)) ?? new(); }
        catch { return new(); }
    }

    void Save(Dictionary<string, Subscription> all)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(_store)!);
        File.WriteAllText(_store, JsonSerializer.Serialize(all));
    }

    public string Endpoint(Subscription s) => $"http://localhost:{Port}/push/{s.Id}";

    public JsonObject Json(Subscription s) => new()
    {
        ["endpoint"] = Endpoint(s),
        ["applicationServerKey"] = s.ApplicationServerKey,
        ["keys"] = new JsonObject { ["p256dh"] = s.PublicKey, ["auth"] = s.Auth },
    };

    public Subscription Subscribe(string origin, string scope, string applicationServerKey)
    {
        var existing = Find(origin, scope);
        if (existing != null && existing.ApplicationServerKey == applicationServerKey) return existing;
        var all = Load().Where(kv => !(kv.Value.Origin == origin && kv.Value.Scope == scope)).ToDictionary(kv => kv.Key, kv => kv.Value);
        using var key = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        var p = key.ExportParameters(true);
        var pub = new byte[65]; pub[0] = 4; p.Q.X!.CopyTo(pub, 1); p.Q.Y!.CopyTo(pub, 33);
        var s = new Subscription
        {
            Id = Guid.NewGuid().ToString().ToLowerInvariant(), Origin = origin, Scope = scope, ApplicationServerKey = applicationServerKey,
            PrivateKey = Convert.ToBase64String(p.D!), PublicKey = B64Url(pub), Auth = B64Url(RandomNumberGenerator.GetBytes(16)),
        };
        all[s.Id] = s;
        Save(all);
        return s;
    }

    public Subscription? Find(string origin, string scope) => Load().Values.FirstOrDefault(s => s.Origin == origin && s.Scope == scope);
    public void Unsubscribe(string origin, string scope) => Save(Load().Where(kv => !(kv.Value.Origin == origin && kv.Value.Scope == scope)).ToDictionary(kv => kv.Key, kv => kv.Value));
    public void RemoveAll() => Save(new());

    // ------------------------------------------------------------------ HTTP

    async Task Serve(TcpClient client)
    {
        using var c = client;
        try
        {
            var stream = c.GetStream();
            var buf = new MemoryStream();
            var chunk = new byte[64 * 1024];
            HttpReq? req = null;
            while (req == null)
            {
                var n = await stream.ReadAsync(chunk);
                if (n <= 0 || buf.Length > 4 << 20) return;
                buf.Write(chunk, 0, n);
                req = HttpReq.Parse(buf.ToArray());
            }
            var (code, headers, body) = Handle(req);
            var head = new StringBuilder($"HTTP/1.1 {code} {(code < 300 ? "OK" : code < 400 ? "Moved" : "Error")}\r\n");
            foreach (var (k, v) in headers) head.Append($"{k}: {v}\r\n");
            head.Append($"Content-Length: {body.Length}\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n");
            await stream.WriteAsync(Encoding.ASCII.GetBytes(head.ToString()));
            await stream.WriteAsync(body);
        }
        catch (Exception e) { Log?.Invoke("http: " + e.Message); }
    }

    static readonly Dictionary<string, string> Types = new()
    {
        [".html"] = "text/html; charset=utf-8", [".js"] = "text/javascript", [".webmanifest"] = "application/manifest+json",
        [".png"] = "image/png", [".json"] = "application/json", [".css"] = "text/css",
    };

    (int, List<(string, string)>, byte[]) Handle(HttpReq r)
    {
        var none = new List<(string, string)>();
        if (r.Method == "GET" && (r.Path == "/test" || r.Path.StartsWith("/test/")))
        {
            if (r.Path == "/test") return (301, new List<(string, string)> { ("Location", "/test/") }, Array.Empty<byte>());
            var name = r.Path["/test/".Length..];
            if (name.Length == 0) name = "index.html";
            var dir = Res.Dir("testpage");
            var file = Path.Combine(dir, name);
            if (name.Contains("..") || name.Contains('/') || name.Contains('\\') || !File.Exists(file)) return (404, none, Array.Empty<byte>());
            var type = Types.GetValueOrDefault(Path.GetExtension(name), "application/octet-stream");
            return (200, new List<(string, string)> { ("Content-Type", type), ("Cache-Control", "no-cache"), ("Service-Worker-Allowed", "/test/") }, File.ReadAllBytes(file));
        }
        var parts = r.Path.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (r.Method != "POST" || parts.Length != 2 || parts[0] != "push" || !Load().TryGetValue(parts[1], out var sub))
            return (404, none, Encoding.UTF8.GetBytes("unknown subscription\n"));
        try
        {
            byte[] payload;
            r.Headers.TryGetValue("content-encoding", out var enc);
            if (string.Equals(enc, "aes128gcm", StringComparison.OrdinalIgnoreCase)) payload = Decrypt(r.Body, sub);
            else if (enc == null) payload = r.Body;              // unencrypted test pushes (curl --data …)
            else throw new InvalidDataException($"Content-Encoding {enc} (only aes128gcm)");
            Log?.Invoke($"push {payload.Length} bytes for {sub.Origin}");
            Pushed?.Invoke(sub, payload);
            return (201, none, Array.Empty<byte>());
        }
        catch (Exception e)
        {
            Log?.Invoke("push rejected: " + e.Message);
            return (400, none, Encoding.UTF8.GetBytes(e.Message + "\n"));
        }
    }

    /// RFC 8291 (Message Encryption for Web Push) over RFC 8188 aes128gcm, single record.
    public static byte[] Decrypt(byte[] b, Subscription s)
    {
        if (b.Length <= 21) throw new InvalidDataException("body too short");
        var salt = b[..16];
        int idlen = b[20];
        if (idlen != 65 || b.Length <= 21 + idlen) throw new InvalidDataException("keyid must be the sender's 65-byte public key");
        var senderPublic = b[21..(21 + idlen)];
        var record = b[(21 + idlen)..];
        var d = Convert.FromBase64String(s.PrivateKey);
        var uaPublic = FromB64Url(s.PublicKey);
        var auth = FromB64Url(s.Auth);

        using var priv = ECDiffieHellman.Create(new ECParameters
        {
            Curve = ECCurve.NamedCurves.nistP256, D = d,
            Q = new ECPoint { X = uaPublic[1..33], Y = uaPublic[33..65] },
        });
        using var peer = ECDiffieHellman.Create(new ECParameters
        {
            Curve = ECCurve.NamedCurves.nistP256,
            Q = new ECPoint { X = senderPublic[1..33], Y = senderPublic[33..65] },
        });
        var ecdh = priv.DeriveRawSecretAgreement(peer.PublicKey);
        var keyInfo = Encoding.ASCII.GetBytes("WebPush: info\0").Concat(uaPublic).Concat(senderPublic).ToArray();
        var prkKey = HKDF.Extract(HashAlgorithmName.SHA256, ecdh, auth);
        var ikm = HKDF.Expand(HashAlgorithmName.SHA256, prkKey, 32, keyInfo);
        var prk = HKDF.Extract(HashAlgorithmName.SHA256, ikm, salt);
        var cek = HKDF.Expand(HashAlgorithmName.SHA256, prk, 16, Encoding.ASCII.GetBytes("Content-Encoding: aes128gcm\0"));
        var nonce = HKDF.Expand(HashAlgorithmName.SHA256, prk, 12, Encoding.ASCII.GetBytes("Content-Encoding: nonce\0"));
        if (record.Length <= 16) throw new InvalidDataException("record too short");
        var plain = new byte[record.Length - 16];
        using (var gcm = new AesGcm(cek, 16))
        {
            try { gcm.Decrypt(nonce, record[..^16], record[^16..], plain); }
            catch (CryptographicException) { throw new InvalidDataException("authenticationFailure"); }
        }
        var end = plain.Length;
        while (end > 0 && plain[end - 1] == 0) end--;                         // padding
        if (end == 0 || plain[end - 1] != 2) throw new InvalidDataException("missing last-record delimiter");
        return plain[..(end - 1)];
    }

    public static string B64Url(byte[] b) => Convert.ToBase64String(b).Replace('+', '-').Replace('/', '_').TrimEnd('=');
    public static byte[] FromB64Url(string s)
    {
        s = s.Replace('-', '+').Replace('_', '/');
        return Convert.FromBase64String(s.PadRight(s.Length + (4 - s.Length % 4) % 4, '='));
    }
}

/// Just enough HTTP/1.1 for push deliveries and the test page.
sealed record HttpReq(string Method, string Path, Dictionary<string, string> Headers, byte[] Body)
{
    public static HttpReq? Parse(byte[] data)
    {
        var end = IndexOf(data, "\r\n\r\n"u8.ToArray());
        if (end < 0) return null;
        var head = Encoding.ASCII.GetString(data, 0, end).Split("\r\n");
        var first = head[0].Split(' ');
        if (first.Length < 2) return null;
        var h = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var line in head.Skip(1))
        {
            var i = line.IndexOf(':');
            if (i > 0) h[line[..i].Trim()] = line[(i + 1)..].Trim();
        }
        var length = h.TryGetValue("content-length", out var cl) && int.TryParse(cl, out var n) ? n : 0;
        var start = end + 4;
        if (data.Length - start < length) return null;
        return new HttpReq(first[0], first[1].Split('?')[0], h, data[start..(start + length)]);
    }

    static int IndexOf(byte[] hay, byte[] needle)
    {
        for (int i = 0; i + needle.Length <= hay.Length; i++)
        {
            int j = 0;
            while (j < needle.Length && hay[i + j] == needle[j]) j++;
            if (j == needle.Length) return i;
        }
        return -1;
    }
}
