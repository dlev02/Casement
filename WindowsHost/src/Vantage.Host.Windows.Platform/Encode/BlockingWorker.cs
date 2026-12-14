using System.Collections.Concurrent;

namespace Vantage.Host.Windows.Encode;

/// <summary>One dedicated thread running posted actions in order (the synchronous software encoder).</summary>
internal sealed class BlockingWorker : IDisposable
{
    private readonly BlockingCollection<Action> _work = new();
    private readonly Thread _thread;

    public BlockingWorker(string name)
    {
        _thread = new Thread(Run) { IsBackground = true, Name = name };
        _thread.Start();
    }

    public bool TryPost(Action action)
    {
        if (_work.IsAddingCompleted) return false;
        try
        {
            _work.Add(action);
            return true;
        }
        catch (Exception ex) when (ex is InvalidOperationException or ObjectDisposedException)
        {
            return false;
        }
    }

    public void Post(Action action) => TryPost(action);

    public bool TryStop(TimeSpan timeout)
    {
        _work.CompleteAdding();
        return _thread.Join(timeout);
    }

    public void Dispose() => TryStop(TimeSpan.FromSeconds(2));

    private void Run()
    {
        foreach (var action in _work.GetConsumingEnumerable()) action();
    }
}
