using System;
using System.Collections.Concurrent;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32.SafeHandles;

internal static class CnatPipeRelay
{
    private const byte End = 0xc0, Esc = 0xdb, EscEnd = 0xdc, EscEsc = 0xdd;
    private const byte Open = 1, Ready = 2, Data = 3, Close = 4, Ping = 5, Pong = 6;
    private const int MaxPayload = 16384;

    private sealed class Decoder
    {
        public readonly byte[] Frame = new byte[MaxPayload + 1];
        private int length;
        private bool started, escaped, bad;

        public int Push(byte value)
        {
            if (value == End)
            {
                int result = started && !bad && !escaped ? length : 0;
                started = true;
                escaped = bad = false;
                length = 0;
                return result;
            }
            if (!started || bad) return 0;
            if (escaped)
            {
                escaped = false;
                if (value == EscEnd) value = End;
                else if (value == EscEsc) value = Esc;
                else { bad = true; return 0; }
            }
            else if (value == Esc) { escaped = true; return 0; }

            if (length == Frame.Length) bad = true;
            else Frame[length++] = value;
            return 0;
        }
    }

    private static byte[] Encode(byte type, byte[] data, int offset, int length, out int next)
    {
        var wire = new byte[2 * length + 3];
        wire[0] = End;
        wire[1] = type;
        next = 2;
        for (int i = 0; i < length; ++i)
        {
            byte b = data[offset + i];
            if (b == End || b == Esc)
            {
                wire[next++] = Esc;
                wire[next++] = b == End ? EscEnd : EscEsc;
            }
            else wire[next++] = b;
        }
        wire[next++] = End;
        return wire;
    }

    private static class Native
    {
        internal const int FileNotFound = 2, PipeBusy = 231, IoPending = 997;
        internal const int StdInputHandle = -10, StdOutputHandle = -11;
        internal const uint GenericReadWrite = 0xc0000000, OpenExisting = 3;
        internal const uint OverlappedIo = 0x40000000, IdentificationOnly = 0x00110000;

        [StructLayout(LayoutKind.Sequential)]
        internal struct Overlapped
        {
            internal UIntPtr Internal, InternalHigh;
            internal uint Offset, OffsetHigh;
            internal IntPtr Event;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern IntPtr GetStdHandle(int nStdHandle);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool ReadFile(IntPtr handle, byte[] buffer, int size,
            out int read, IntPtr overlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool WriteFile(IntPtr handle, IntPtr buffer, int size,
            out int written, IntPtr overlapped);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        internal static extern SafeFileHandle CreateFileW(string name, uint access, uint share,
            IntPtr security, uint creation, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool ReadFile(SafeFileHandle handle, IntPtr buffer, int size,
            IntPtr transferred, IntPtr overlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool WriteFile(SafeFileHandle handle, IntPtr buffer, int size,
            IntPtr transferred, IntPtr overlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool GetOverlappedResult(SafeFileHandle handle, IntPtr overlapped,
            out int transferred, bool wait);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool CancelIoEx(SafeFileHandle handle, IntPtr overlapped);

        internal static Exception IoError(string operation, int error)
        {
            if (error == 109 || error == 232 || error == 233)
                return new EndOfStreamException("The Named Pipe disconnected.");

            return new Win32Exception(error, operation + " failed (" + error + "): " +
                new Win32Exception(error).Message);
        }
    }

    // Each direction owns its event and OVERLAPPED for its entire lifetime.
    private sealed class PipeOperation : IDisposable
    {
        private readonly SafeFileHandle pipe;
        private readonly ManualResetEvent completed = new ManualResetEvent(false);
        private readonly IntPtr overlapped = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(Native.Overlapped)));
        private readonly CancellationToken stop;
        private readonly WaitHandle[] waitHandles;

        internal PipeOperation(SafeFileHandle pipe, CancellationToken stop)
        {
            this.pipe = pipe;
            this.stop = stop;
            waitHandles = new WaitHandle[] { completed, stop.WaitHandle };
        }

        internal int Transfer(byte[] buffer, int offset, int size, bool write, int timeout)
        {
            stop.ThrowIfCancellationRequested();
            completed.Reset();
            var operation = new Native.Overlapped { Event = completed.SafeWaitHandle.DangerousGetHandle() };
            Marshal.StructureToPtr(operation, overlapped, false);
            var pinned = GCHandle.Alloc(buffer, GCHandleType.Pinned);
            string action = write ? "Named Pipe write" : "Named Pipe read";
            try
            {
                IntPtr address = IntPtr.Add(pinned.AddrOfPinnedObject(), offset);
                bool done = write ? Native.WriteFile(pipe, address, size, IntPtr.Zero, overlapped)
                                  : Native.ReadFile(pipe, address, size, IntPtr.Zero, overlapped);
                if (!done)
                {
                    int error = Marshal.GetLastWin32Error();
                    if (error != Native.IoPending) throw Native.IoError(action, error);

                    int wait = WaitHandle.WaitAny(waitHandles, timeout);
                    if (wait != 0)
                    {
                        Native.CancelIoEx(pipe, overlapped);
                        int ignored;
                        // Cancellation races completion. Keep the buffer, event and OVERLAPPED
                        // alive until the kernel has completed the request in either case.
                        Native.GetOverlappedResult(pipe, overlapped, out ignored, true);
                        stop.ThrowIfCancellationRequested();
                        throw new TimeoutException("Timed out in " + action + ".");
                    }
                }
                int count;
                if (!Native.GetOverlappedResult(pipe, overlapped, out count, false))
                    throw Native.IoError(action, Marshal.GetLastWin32Error());
                return count;
            }
            finally { pinned.Free(); }
        }

        public void Dispose()
        {
            Marshal.FreeHGlobal(overlapped);
            completed.Dispose();
        }
    }

    private static SafeFileHandle Connect(string name, int timeout)
    {
        var clock = Stopwatch.StartNew();
        string path = @"\\.\pipe\" + name;
        for (;;)
        {
            var pipe = Native.CreateFileW(path, Native.GenericReadWrite, 0, IntPtr.Zero, Native.OpenExisting,
                Native.OverlappedIo | Native.IdentificationOnly, IntPtr.Zero);
            int error = Marshal.GetLastWin32Error();
            if (!pipe.IsInvalid) return pipe;
            pipe.Dispose();
            if (error != Native.FileNotFound && error != Native.PipeBusy)
                throw Native.IoError("Named Pipe connection", error);
            int remaining = Remaining(clock, timeout);
            if (remaining == 0) throw new TimeoutException("Timed out connecting to the Named Pipe.");
            Thread.Sleep(Math.Min(remaining, 25));
        }
    }

    private sealed class WireFrame
    {
        internal readonly byte Type;
        internal readonly byte[] Bytes;
        internal readonly int Length;

        internal WireFrame(byte type, byte[] data, int offset, int length)
        {
            Type = type;
            Bytes = Encode(type, data, offset, length, out Length);
        }
    }

    private static void Send(PipeOperation write, WireFrame frame, CancellationToken stop, bool legacyPacing)
    {
        // Old VMX files can run the UART without VMware receive backpressure.
        const int writeTimeout = 30000;
        for (int pos = 0; pos < frame.Length;)
        {
            int take = legacyPacing ? Math.Min(8, frame.Length - pos) : frame.Length - pos;
            int count = write.Transfer(frame.Bytes, pos, take, true, writeTimeout);
            if (count == 0) throw new IOException("Named Pipe write made no progress.");
            pos += count;
            if (legacyPacing && stop.WaitHandle.WaitOne(5)) stop.ThrowIfCancellationRequested();
        }
    }

    private static int Remaining(Stopwatch clock, int milliseconds)
    {
        return (int)Math.Max(0, milliseconds - clock.ElapsedMilliseconds);
    }

    private static bool Matches(byte[] frame, int length, byte[] session)
    {
        if (length != session.Length + 1) return false;
        for (int i = 0; i < session.Length; ++i)
            if (frame[i + 1] != session[i]) return false;
        return true;
    }

    private static int Relay(SafeFileHandle pipe, int readyTimeout, bool legacyPacing)
    {
        // Stdin may still be blocked in a console read when the peer closes.
        // Its thread is a background thread, and owns neither the pipe nor any native I/O buffer.
        var stop = new CancellationTokenSource();
        var outgoing = new BlockingCollection<WireFrame>(32);
        // Keep room for PONG even when SSH has filled the DATA queue.
        var dataSlots = new SemaphoreSlim(16);
        var session = new byte[8];
        using (var random = new RNGCryptoServiceProvider()) random.GetBytes(session);
        outgoing.Add(new WireFrame(Open, session, 0, session.Length));

        Exception writeError = null;
        var writer = new Thread(delegate()
        {
            try
            {
                using (var write = new PipeOperation(pipe, stop.Token))
                {
                    while (true)
                    {
                        WireFrame frame = outgoing.Take(stop.Token);
                        if (frame.Type == Data) dataSlots.Release();
                        Send(write, frame, stop.Token, legacyPacing);
                        // A current guest drains sshd stdout and replies with CLOSE.
                        // Give an older guest a bounded grace period after our CLOSE.
                        if (frame.Type == Close) stop.CancelAfter(4000);
                    }
                }
            }
            catch (OperationCanceledException) { }
            catch (EndOfStreamException) { }
            catch (Exception error) { writeError = error; }
            finally { stop.Cancel(); }
        }) { IsBackground = true };
        writer.Start();

        try { Receive(pipe, readyTimeout, session, outgoing, dataSlots, stop.Token); }
        catch (OperationCanceledException) { }
        catch (EndOfStreamException) { }
        finally
        {
            stop.Cancel();
            writer.Join();
        }
        if (writeError != null) throw writeError;
        return 0;
    }

    private static bool WriteAllStdout(IntPtr stdout, byte[] buffer, int offset, int length)
    {
        var pinned = GCHandle.Alloc(buffer, GCHandleType.Pinned);
        try
        {
            int writtenTotal = 0;
            while (writtenTotal < length)
            {
                int written;
                IntPtr ptr = IntPtr.Add(pinned.AddrOfPinnedObject(), offset + writtenTotal);
                if (!Native.WriteFile(stdout, ptr, length - writtenTotal, out written, IntPtr.Zero) || written <= 0)
                    return false;
                writtenTotal += written;
            }
            return true;
        }
        finally { pinned.Free(); }
    }

    private static void Receive(SafeFileHandle pipe, int readyTimeout, byte[] session,
                                BlockingCollection<WireFrame> outgoing, SemaphoreSlim dataSlots, CancellationToken stop)
    {
        var clock = Stopwatch.StartNew();
        var decoder = new Decoder();
        var buffer = new byte[8192];
        // Use raw Win32 std handles directly to avoid .NET Framework __ConsoleStream buffering/locks with OpenSSH ProxyCommand pipes.
        IntPtr stdout = Native.GetStdHandle(Native.StdOutputHandle);
        bool ready = false;

        using (var read = new PipeOperation(pipe, stop))
        {
            for (;;)
            {
                int count;
                try
                {
                    count = read.Transfer(buffer, 0, buffer.Length, false,
                        ready ? Timeout.Infinite : Remaining(clock, readyTimeout));
                }
                catch (TimeoutException)
                {
                    throw new TimeoutException("Guest did not acknowledge the serial session.");
                }
                if (count == 0) return;

                for (int i = 0; i < count; ++i)
                {
                    if (!ready && clock.ElapsedMilliseconds >= readyTimeout)
                        throw new TimeoutException("Guest did not acknowledge the serial session.");
                    int length = decoder.Push(buffer[i]);
                    if (length == 0) continue;
                    byte[] frame = decoder.Frame;
                    if (frame[0] == Ping && length <= 17)
                    {
                        // Waiting for a write here can prevent the peer's read from ever progressing.
                        if (!outgoing.TryAdd(new WireFrame(Pong, frame, 1, length - 1)))
                            throw new IOException("Too many pending Named Pipe writes to answer PING.");
                    }
                    else if (!ready && frame[0] == Ready && Matches(frame, length, session))
                    {
                        ready = true;
                        var input = new Thread(delegate() { ReadInput(outgoing, dataSlots, stop); }) { IsBackground = true };
                        input.Start();
                    }
                    else if (ready && frame[0] == Data && length > 1)
                    {
                        if (!WriteAllStdout(stdout, frame, 1, length - 1)) return; // SSH closed stdout.
                    }
                    else if (ready && frame[0] == Close && length == 1) return;
                }
            }
        }
    }

    private static void ReadInput(BlockingCollection<WireFrame> outgoing, SemaphoreSlim dataSlots, CancellationToken stop)
    {
        IntPtr stdin = Native.GetStdHandle(Native.StdInputHandle);
        var buffer = new byte[4096];
        try
        {
            for (;;)
            {
                int count;
                if (!Native.ReadFile(stdin, buffer, buffer.Length, out count, IntPtr.Zero) || count <= 0) break;
                dataSlots.Wait(stop);
                outgoing.Add(new WireFrame(Data, buffer, 0, count), stop);
            }
            outgoing.Add(new WireFrame(Close, buffer, 0, 0), stop);
        }
        catch (OperationCanceledException) { }
    }

    private static int Report(string message)
    {
        Console.Error.WriteLine("[cnat-pipe-relay] " + message);
        return 1;
    }

    private static int TimeoutValue(string value)
    {
        int result;
        if (!int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out result) ||
            result < 100 || result > 60000)
            throw new ArgumentException("Timeout must be an integer in 100..60000 milliseconds.");
        return result;
    }

    private static int Main(string[] args)
    {
        try
        {
            string name = "cnat-work-ssh";
            int connectTimeout = 5000, readyTimeout = 8000;
            bool legacyPacing = false;
            for (int i = 0; i < args.Length; ++i)
            {
                if (args[i] == "--legacy-pacing")
                {
                    legacyPacing = true;
                    continue;
                }
                if (i + 1 == args.Length) throw new ArgumentException("Missing option value.");
                switch (args[i])
                {
                    case "--pipe": name = args[++i]; break;
                    case "--connect-timeout-ms": connectTimeout = TimeoutValue(args[++i]); break;
                    case "--ready-timeout-ms": readyTimeout = TimeoutValue(args[++i]); break;
                    default: throw new ArgumentException("Unknown option.");
                }
            }
            if (!Regex.IsMatch(name, @"\A[A-Za-z0-9._-]{1,64}\z") || name.Contains(".."))
                throw new ArgumentException("Invalid Named Pipe name.");

            using (var pipe = Connect(name, connectTimeout))
                return Relay(pipe, readyTimeout, legacyPacing);
        }
        catch (Exception error) { return Report(error.Message); }
    }
}
