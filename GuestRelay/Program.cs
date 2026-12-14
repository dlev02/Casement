using System.Diagnostics;
using System.Net;
using System.Net.WebSockets;
using System.Reflection;
using Microsoft.AspNetCore.Server.Kestrel.Core;

// A private upstream for one HTTPS origin. No forwarding to an address supplied by either
// participant. The Mac opens its own connection, as does the browser. No Casement listener,
// device identity, discovery service or pairing protocol is exposed here.
var loopback = args is ["--loopback"];
QuickRelay? quick = null;
if (args is ["--quick"] or ["--check"] || args.Length == 0 && Environment.GetEnvironmentVariable("CASEMENT_PUBLIC_ORIGIN") == null)
{
    try
    {
        quick = await QuickRelay.Check();
        if (args is ["--check"])
        {
            Console.WriteLine("Tailscale is connected and a port is available. Funnel has not been enabled or tested.");
            return;
        }
        if (!quick.Confirm()) return;
    }
    catch (Exception error)
    {
        Console.Error.WriteLine(error is InvalidOperationException ? error.Message : "Couldn’t read Tailscale status. Check the connection and update Tailscale.");
        Fail();
        return;
    }
}
else if (!loopback && args.Length != 0) throw new ArgumentException("Use --quick, --check or --loopback.");
if (!int.TryParse(Environment.GetEnvironmentVariable("CASEMENT_PORT") ?? "8097", out var port) || port is < 1 or > 65535)
    throw new ArgumentException("Set CASEMENT_PORT to the relay's local TCP port.");
var publicOrigin = quick?.Origin ?? (loopback ? $"http://127.0.0.1:{port}" : Environment.GetEnvironmentVariable("CASEMENT_PUBLIC_ORIGIN"));
if (!Uri.TryCreate(publicOrigin, UriKind.Absolute, out var origin) ||
    !loopback && origin.Scheme != Uri.UriSchemeHttps || origin.UserInfo.Length != 0 ||
    origin.GetLeftPart(UriPartial.Authority) != publicOrigin)
    throw new ArgumentException("Set CASEMENT_PUBLIC_ORIGIN to an HTTPS origin without a path.");
var keyFile = quick != null ? null : Environment.GetEnvironmentVariable("CASEMENT_PUBLISH_KEY_FILE")
    ?? throw new ArgumentException("Set CASEMENT_PUBLISH_KEY_FILE to a private server key file.");
var relay = new WindowRelay(quick?.Key ?? WindowRelay.Key(File.ReadAllText(keyFile!).Trim()));
var builder = WebApplication.CreateSlimBuilder(new WebApplicationOptions { EnvironmentName = Environments.Production, ContentRootPath = AppContext.BaseDirectory });
builder.Logging.ClearProviders();
builder.WebHost.UseSetting(WebHostDefaults.PreferHostingUrlsKey, "false");
builder.WebHost.ConfigureKestrel(options =>
{
    // A machine-wide ASPNETCORE_URLS or Kestrel:Endpoints setting must never add a
    // second, public listener. Only this loopback socket may receive proxy headers.
    options.Configure(new ConfigurationBuilder().Build(), reloadOnChange: false);
    options.AddServerHeader = false;
    options.Listen(IPAddress.Loopback, quick == null ? port : 0, listen => listen.Protocols = HttpProtocols.Http1);
    options.Limits.MaxConcurrentConnections = 128;
    options.Limits.MaxConcurrentUpgradedConnections = 64;
    options.Limits.MaxRequestBodySize = 0;
    options.Limits.MaxRequestHeadersTotalSize = 8192;
    options.Limits.RequestHeadersTimeout = TimeSpan.FromSeconds(10);
    options.Limits.KeepAliveTimeout = TimeSpan.FromSeconds(30);
});
var app = builder.Build();
var files = new Dictionary<string, (string MimeType, byte[] Content)>
{
    ["/"] = ("text/html; charset=utf-8", Resource("index.html")),
    ["/icon.png"] = ("image/png", Resource("icon.png")),
    ["/viewer.js"] = ("text/javascript; charset=utf-8", Resource("viewer.js")),
    ["/window.css"] = ("text/css; charset=utf-8", Resource("window.css"))
};
var socketOrigin = $"{(loopback ? "ws" : "wss")}://{origin.Authority}";
var policy = $"default-src 'none'; script-src 'self'; style-src 'self'; connect-src {socketOrigin}/watch; " +
             "img-src 'self'; base-uri 'none'; object-src 'none'; frame-ancestors 'none'; form-action 'none'";
var admissions = new Admissions();
app.UseWebSockets(new WebSocketOptions
{
    KeepAliveInterval = TimeSpan.FromSeconds(20),
    KeepAliveTimeout = TimeSpan.FromSeconds(15)
});
app.Run(async context =>
{
    var request = context.Request;
    var response = context.Response;
    response.Headers.CacheControl = "no-store";
    response.Headers.ContentSecurityPolicy = policy;
    response.Headers["X-Content-Type-Options"] = "nosniff";
    response.Headers["X-Frame-Options"] = "DENY";
    response.Headers["Referrer-Policy"] = "no-referrer";
    response.Headers["Cross-Origin-Resource-Policy"] = "same-origin";
    response.Headers["Cross-Origin-Opener-Policy"] = "same-origin";
    response.Headers["Permissions-Policy"] = "camera=(), microphone=(), geolocation=(), payment=(), clipboard-read=(), clipboard-write=()";
    if (!loopback) response.Headers.StrictTransportSecurity = "max-age=31536000";
    IPAddress? remote = context.Connection.RemoteIpAddress;
    if (remote == null || !IPAddress.IsLoopback(remote) || request.Host.Value != origin.Authority || request.QueryString.HasValue ||
        !loopback && (request.Headers["X-Forwarded-Proto"] != "https" ||
                      !IPAddress.TryParse(request.Headers[quick == null ? "X-Real-IP" : "X-Forwarded-For"].ToString(), out remote)) || remote == null)
    {
        response.StatusCode = 400;
        return;
    }

    var path = request.Path.Value ?? "";
    if (request.Method == "GET" && files.TryGetValue(path, out var file))
    {
        response.ContentType = file.MimeType;
        await response.Body.WriteAsync(file.Content, context.RequestAborted);
        return;
    }

    var publishing = path == "/publish";
    if (!(publishing || path == "/watch") || request.Method != "GET" || !context.WebSockets.IsWebSocketRequest)
    {
        response.StatusCode = 404;
        return;
    }
    // Safari and other browsers always send Origin. A native host authenticates separately.
    var from = request.Headers.Origin.ToString();
    if (from != publicOrigin && !(publishing && from.Length == 0))
    {
        response.StatusCode = 403;
        return;
    }
    if (!admissions.Enter(remote))
    {
        response.StatusCode = 429;
        return;
    }
    try
    {
        var hostSupportsH264 = publishing && request.Headers["X-Casement-Host-Caps"].ToString()
            .Split([',', ' ', '\t'], StringSplitOptions.RemoveEmptyEntries)
            .Contains("h264", StringComparer.Ordinal);
        using var socket = await context.WebSockets.AcceptWebSocketAsync();
        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(context.RequestAborted, app.Lifetime.ApplicationStopping);
        try
        {
            if (publishing) await relay.Publish(socket, hostSupportsH264, lifetime.Token);
            else await relay.Watch(socket, lifetime.Token);
        }
        catch (Exception e) when (e is WebSocketException or OperationCanceledException or IOException or
                                      FormatException or InvalidDataException or ObjectDisposedException)
        {
            // An invalid or interrupted connection carries no diagnostics, including room ids.
        }
        finally
        {
            socket.Abort();
        }
    }
    finally { admissions.Leave(remote); }
});
if (quick == null) await app.RunAsync();
else
{
    try { await quick.Run(app); }
    catch (Exception error)
    {
        Console.Error.WriteLine(error is InvalidOperationException ? error.Message : "Couldn’t start the relay. Check Tailscale’s Funnel permissions and try again.");
        Fail();
    }
}

void Fail()
{
    Environment.ExitCode = 1;
    if (args.Length == 0 && !Console.IsInputRedirected && !Console.IsOutputRedirected)
    {
        Console.Write("Press Return to close.");
        Console.ReadLine();
    }
}

static byte[] Resource(string name)
{
    using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream($"GuestRelay.public.{name}")
        ?? throw new InvalidOperationException("Missing viewer resource.");
    using var buffer = new MemoryStream();
    stream.CopyTo(buffer);
    return buffer.ToArray();
}

// Bound both pending handshakes and the rate at which they can be attempted, even from
// many different addresses. Accounting is process-local and discarded after a minute.
sealed class Admissions
{
    private readonly Dictionary<IPAddress, (int Open, int Arrivals)> clients = [];
    private long start = Stopwatch.GetTimestamp();

    internal bool Enter(IPAddress address)
    {
        lock (clients)
        {
            if (Stopwatch.GetElapsedTime(start) >= TimeSpan.FromMinutes(1))
            {
                foreach (var (ip, usage) in clients.ToArray())
                {
                    if (usage.Open == 0) clients.Remove(ip);
                    else clients[ip] = (usage.Open, 0);
                }
                start = Stopwatch.GetTimestamp();
            }
            var (open, count) = clients.GetValueOrDefault(address);
            if (open >= 12 || count >= 48 || count == 0 && clients.Count >= 4096) return false;
            clients[address] = (open + 1, count + 1);
            return true;
        }
    }

    internal void Leave(IPAddress address)
    {
        lock (clients)
        {
            var (open, count) = clients[address];
            clients[address] = (open - 1, count);
        }
    }
}
