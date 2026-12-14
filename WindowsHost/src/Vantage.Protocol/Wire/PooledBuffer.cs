using System.Buffers;

namespace Vantage.Protocol.Wire;

/// <summary>
/// An <see cref="ArrayPool{T}"/>-backed byte buffer with a valid length. Dispose once (idempotent)
/// to return the rented array to <see cref="ArrayPool{T}.Shared"/>.
/// </summary>
public sealed class PooledBuffer : IDisposable
{
    private byte[]? _array;
    private readonly int _length;

    public PooledBuffer(byte[] array, int length)
    {
        if (length < 0 || length > array.Length) throw new ArgumentOutOfRangeException(nameof(length));
        _array = array;
        _length = length;
    }

    /// <summary>Valid byte count from offset 0.</summary>
    public int Length => _length;

    /// <summary>Read-only memory view over the valid bytes. Throws if already disposed.</summary>
    public ReadOnlyMemory<byte> Memory
    {
        get
        {
            var array = Volatile.Read(ref _array) ?? throw new ObjectDisposedException(nameof(PooledBuffer));
            return new ReadOnlyMemory<byte>(array, 0, _length);
        }
    }

    /// <summary>Writable span over the valid bytes (for filling reserved header prefixes). Throws if already disposed.</summary>
    public Span<byte> Span
    {
        get
        {
            var array = Volatile.Read(ref _array) ?? throw new ObjectDisposedException(nameof(PooledBuffer));
            return new Span<byte>(array, 0, _length);
        }
    }

    /// <summary>Returns the underlying array to <see cref="ArrayPool{T}.Shared"/> (safe to call more than once).</summary>
    public void Dispose()
    {
        var array = Interlocked.Exchange(ref _array, null);
        if (array is not null) ArrayPool<byte>.Shared.Return(array);
    }
}
