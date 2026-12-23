using System.Collections.Concurrent;
using System.Globalization;
using System.Text;
using Microsoft.Extensions.Logging;
using Vantage.Protocol.Host;

namespace Vantage.Host.Windows.Logging;

/// <summary>
/// A small append-only file logger (<c>--log-file</c>, and <c>logs\host.log</c> for the app):
/// one line per entry, <c>2026-09-24 14:03:11.482 info  Vantage.Session: message</c>, written by a
/// background thread so logging never blocks the capture or encode path. Individual entries are
/// capped, exceptions are formatted safely (type + HRESULT, no raw message/paths), and the file
/// rotates live to <c>.1</c> whenever it passes <see cref="MaxBytes"/>.
/// </summary>
public sealed class FileLoggerProvider : ILoggerProvider
{
    /// <summary>Size at which the current log is rotated to <c>.1</c>.</summary>
    public const long MaxBytes = 10 * 1024 * 1024;

    /// <summary>Maximum character length of a single formatted entry before truncation.</summary>
    public const int MaxLineLength = 2048;

    private const string TruncatedSuffix = " ...(truncated)";

    private readonly string _path;
    private readonly long _maxBytes;
    private readonly BlockingCollection<string> _lines = new(boundedCapacity: 10_000);
    private readonly Thread _writer;
    private readonly LogLevel _minimum;
    private readonly UTF8Encoding _encoding = new(false);
    private long _droppedLines;
    private long _currentBytes;

    /// <param name="path">The log file (folder created if missing).</param>
    /// <param name="minimum">Lowest level written.</param>
    /// <param name="maxBytes">Rotation threshold in bytes (defaults to <see cref="MaxBytes"/>).</param>
    public FileLoggerProvider(string path, LogLevel minimum = LogLevel.Debug, long maxBytes = MaxBytes)
    {
        _path = Path.GetFullPath(path);
        _minimum = minimum;
        _maxBytes = Math.Max(1024, maxBytes);
        Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
        try
        {
            var info = new FileInfo(_path);
            if (info.Exists && info.Length > _maxBytes) File.Move(_path, _path + ".1", overwrite: true);
        }
        catch (IOException)
        {
        }
        var output = OpenWriter(out _currentBytes);
        _writer = new Thread(() => Pump(output)) { IsBackground = true, Name = "Vantage log writer" };
        _writer.Start();
    }

    /// <inheritdoc />
    public ILogger CreateLogger(string categoryName) => new FileLogger(this, categoryName);

    /// <inheritdoc />
    public void Dispose()
    {
        _lines.CompleteAdding();
        _writer.Join(TimeSpan.FromSeconds(2));
    }

    private void Enqueue(string line)
    {
        if (_lines.IsAddingCompleted) return;
        try
        {
            if (_lines.TryAdd(line))
            {
                var dropped = Interlocked.Exchange(ref _droppedLines, 0);
                if (dropped > 0)
                {
                    var note = Format(DateTimeOffset.Now, LogLevel.Warning, "Vantage.Log",
                                      $"log queue overflow recovered: dropped {dropped} line(s)", null);
                    if (!_lines.TryAdd(note)) Interlocked.Add(ref _droppedLines, dropped);
                }
            }
            else
            {
                Interlocked.Increment(ref _droppedLines);
            }
        }
        catch (InvalidOperationException)
        {
        }
    }

    private StreamWriter? OpenWriter(out long size)
    {
        try
        {
            var directory = Path.GetDirectoryName(_path);
            if (!string.IsNullOrEmpty(directory)) Directory.CreateDirectory(directory);
            var stream = new FileStream(_path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
            size = stream.Length;
            return new StreamWriter(stream, _encoding) { AutoFlush = false };
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            size = 0;
            return null;
        }
    }

    private StreamWriter? Rotate(StreamWriter? current, out long size)
    {
        try { current?.Dispose(); } catch (IOException) { }
        try
        {
            if (File.Exists(_path)) File.Move(_path, _path + ".1", overwrite: true);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
        return OpenWriter(out size);
    }

    private void Pump(StreamWriter? output)
    {
        var newLineBytes = _encoding.GetByteCount(Environment.NewLine);
        try
        {
            foreach (var line in _lines.GetConsumingEnumerable())
            {
                var lineBytes = _encoding.GetByteCount(line) + newLineBytes;
                if (_currentBytes > 0 && _currentBytes + lineBytes > _maxBytes)
                    output = Rotate(output, out _currentBytes);
                if (output is null) output = OpenWriter(out _currentBytes);
                if (output is null) continue;
                try
                {
                    output.WriteLine(line);
                    _currentBytes += lineBytes;
                    if (_lines.Count == 0) output.Flush();
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ObjectDisposedException)
                {
                    try { output.Dispose(); } catch (IOException) { }
                    output = null;
                    _currentBytes = 0;
                }
            }
        }
        finally
        {
            try { output?.Flush(); } catch (IOException) { }
            try { output?.Dispose(); } catch (IOException) { }
        }
    }

    /// <summary>Formats one entry (also used by tests).</summary>
    internal static string Format(DateTimeOffset time, LogLevel level, string category, string message, Exception? exception)
    {
        var flat = message.Replace("\r", " ").Replace("\n", " ⏎ ");
        var builder = new StringBuilder(64 + Math.Min(flat.Length, MaxLineLength));
        builder.Append(time.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture));
        builder.Append(' ').Append(LevelName(level)).Append(' ').Append(category).Append(": ").Append(flat);
        if (exception is not null) builder.Append(" [").Append(DiagnosticLog.SafeError(exception)).Append(']');
        if (builder.Length > MaxLineLength)
        {
            builder.Length = MaxLineLength - TruncatedSuffix.Length;
            builder.Append(TruncatedSuffix);
        }
        return builder.ToString();
    }

    private static string LevelName(LogLevel level) => level switch
    {
        LogLevel.Trace => "trace",
        LogLevel.Debug => "debug",
        LogLevel.Information => "info ",
        LogLevel.Warning => "warn ",
        LogLevel.Error => "error",
        LogLevel.Critical => "crit ",
        _ => "     ",
    };

    private sealed class FileLogger(FileLoggerProvider owner, string category) : ILogger
    {
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => logLevel >= owner._minimum && logLevel != LogLevel.None;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        {
            if (!IsEnabled(logLevel)) return;
            owner.Enqueue(Format(DateTimeOffset.Now, logLevel, category, formatter(state, exception), exception));
        }
    }
}
