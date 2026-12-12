using System.Buffers.Text;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text.Json;

// Standalone, interactive mode. Only publish the HTTP listener we just bound.
// Never reset Serve, replace an existing route, or create a background Funnel.
sealed class QuickRelay(string origin)
{
    internal string Origin { get; } = origin;
    internal byte[] Key { get; } = RandomNumberGenerator.GetBytes(32);

    private static Process Start(params string[] args)
    {
        var cli = OperatingSystem.IsWindows()
            ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Tailscale", "tailscale.exe")
            : "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
        if (!File.Exists(cli)) throw new InvalidOperationException("Install Tailscale and sign in on this computer first.");
        var info = new ProcessStartInfo(cli) { RedirectStandardOutput = true, UseShellExecute = false };
        foreach (var arg in args) info.ArgumentList.Add(arg);
        return Process.Start(info) ?? throw new InvalidOperationException("Couldn’t open Tailscale.");
    }

    private static async Task<JsonDocument> Read(params string[] args)
    {
        using var process = Start(args);
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        try
        {
            var json = await process.StandardOutput.ReadToEndAsync(timeout.Token);
            await process.WaitForExitAsync(timeout.Token);
            if (process.ExitCode != 0) throw new InvalidOperationException("Check that Tailscale is connected and try again.");
            return JsonDocument.Parse(json);
        }
        finally { if (!process.HasExited) process.Kill(); }
    }

    private static bool Occupied(JsonElement config, string port)
    {
        if (config.ValueKind == JsonValueKind.Null) return false;
        if (config.TryGetProperty("TCP", out var ports) && ports.TryGetProperty(port, out _)) return true;
        return config.TryGetProperty("Foreground", out var items) &&
            items.EnumerateObject().Any(item => Occupied(item.Value, port));
    }

    internal static async Task<QuickRelay> Check()
    {
        using var status = await Read("status", "--json", "--peers=false");
        var state = status.RootElement;
        if (state.GetProperty("BackendState").GetString() != "Running")
            throw new InvalidOperationException("Connect Tailscale on this computer first.");
        var name = state.GetProperty("Self").GetProperty("DNSName").GetString()?.TrimEnd('.');
        if (name == null || !name.EndsWith(".ts.net", StringComparison.Ordinal) || Uri.CheckHostName(name) != UriHostNameType.Dns)
            throw new InvalidOperationException("Turn on MagicDNS in Tailscale and try again.");
        using var services = await Read("serve", "status", "--json");
        foreach (var port in new[] { "8443", "10000" })
            if (!Occupied(services.RootElement, port)) return new QuickRelay($"https://{name}:{port}");
        throw new InvalidOperationException("Tailscale is already using ports 8443 and 10000. Use another computer for the relay.");
    }

    internal bool Confirm()
    {
        if (Console.IsInputRedirected || Console.IsOutputRedirected || Console.IsErrorRedirected)
            throw new InvalidOperationException("Open Casement Relay in an interactive terminal.");
        Console.WriteLine("Casement Relay\n");
        Console.WriteLine($"Tailscale Funnel will make the browser viewer public at {Origin}.");
        Console.WriteLine("This reveals the computer’s Tailscale name. A guest still needs your private link.");
        Console.WriteLine("First use may ask an administrator to allow Funnel on your network and issue a public certificate.");
        Console.Write("Type SHARE to continue or press Return to cancel. ");
        return Console.ReadLine() == "SHARE";
    }

    internal async Task Run(WebApplication app)
    {
        await app.StartAsync();
        try
        {
            var listener = new Uri(app.Urls.Single());
            if (listener.Host != "127.0.0.1" || listener.Port <= 0)
                throw new InvalidOperationException("Couldn’t verify the local relay.");
            var stop = app.Lifetime.ApplicationStopping;
            using var process = Start("funnel", $"--https={new Uri(Origin).Port}", $"http://127.0.0.1:{listener.Port}");
            try
            {
                using var startup = CancellationTokenSource.CreateLinkedTokenSource(stop);
                startup.CancelAfter(TimeSpan.FromMinutes(3));
                var ready = false;
                while (await process.StandardOutput.ReadLineAsync(ready ? stop : startup.Token) is { } line)
                {
                    if (!ready && line.Trim().TrimEnd('/') == Origin)
                    {
                        ready = true;
                        Console.WriteLine("\nPaste this private setup code in Casement Host → Share a Window → Quick Setup.");
                        Console.WriteLine("Keep the code to yourself. Send your guest only the link created by the Mac.\n");
                        Console.WriteLine($"casement-relay {Origin} {Base64Url.EncodeToString(Key)}");
                        Console.WriteLine("\nKeep this window open. Press Control+C here to stop all links and close the relay.");
                    }
                    else if (!ready) Console.WriteLine(line);
                }
                if (!stop.IsCancellationRequested)
                    throw new InvalidOperationException("Funnel stopped. Check Tailscale’s HTTPS and Funnel permissions.");
            }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
            finally
            {
                if (!process.HasExited) process.Kill();
                await process.WaitForExitAsync();
            }
        }
        finally { await app.StopAsync(); }
    }
}
