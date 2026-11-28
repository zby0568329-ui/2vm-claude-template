using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

// Local Workstation Guest Operations, using the same VIX API as vmrun.
// Keep the login out of process arguments and leave the existing VMCI runner unchanged.
public sealed class CnatVixGuest : IDisposable
{
    private const string Library = @"C:\Program Files\VMware\VMware Workstation\vix.dll";
    private const int LatestApi = -1, Workstation = 3, ResultHandle = 3010, ResultExitCode = 3018, None = 0;
    private static readonly IntPtr NoCallback = IntPtr.Zero;
    private int host, vm;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr LoadLibraryEx(string file, IntPtr reserved, uint flags);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int VixHost_Connect(int apiVersion, int provider, IntPtr name, int port,
        IntPtr user, IntPtr password, int options, int properties, IntPtr callback, IntPtr data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int VixHost_OpenVM(int host, [MarshalAs(UnmanagedType.LPUTF8Str)] string vmx,
        int options, int properties, IntPtr callback, IntPtr data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int VixVM_LoginInGuest(int vm, [MarshalAs(UnmanagedType.LPUTF8Str)] string user,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string password, int options, IntPtr callback, IntPtr data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int VixVM_RunProgramInGuest(int vm, [MarshalAs(UnmanagedType.LPUTF8Str)] string program,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string arguments, int options, int properties, IntPtr callback, IntPtr data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int VixVM_CopyFileFromHostToGuest(int vm, [MarshalAs(UnmanagedType.LPUTF8Str)] string source,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string destination, int options, int properties, IntPtr callback, IntPtr data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int VixVM_CopyFileFromGuestToHost(int vm, [MarshalAs(UnmanagedType.LPUTF8Str)] string source,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string destination, int options, int properties, IntPtr callback, IntPtr data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern ulong VixJob_CheckCompletion(int job, out byte complete);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern ulong VixJob_Wait(int job, int terminator);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "VixJob_Wait")]
    private static extern ulong VixJob_WaitForValue(int job, int property, out int value, int terminator);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern void Vix_ReleaseHandle(int handle);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern void VixHost_Disconnect(int host);

    public CnatVixGuest(string vmx, string password)
    {
        // Preload from the installed Workstation directory so its dependencies resolve there.
        EnsureLibrary();
        try
        {
            host = Wait(VixHost_Connect(LatestApi, Workstation, NoCallback, 0, NoCallback, NoCallback,
                None, None, NoCallback, NoCallback), 30, "connect", ResultHandle);
            vm = Wait(VixHost_OpenVM(host, vmx, None, None, NoCallback, NoCallback), 30, "open workstation", ResultHandle);
            Wait(VixVM_LoginInGuest(vm, "dev", password, None, NoCallback, NoCallback), 30, "guest login", None);
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    private static readonly object LibraryLock = new object();
    private static IntPtr loadedLibrary;

    private static void EnsureLibrary()
    {
        lock (LibraryLock)
        {
            if (loadedLibrary != IntPtr.Zero) return;
            loadedLibrary = LoadLibraryEx(Library, IntPtr.Zero, 0x00000008); // LOAD_WITH_ALTERED_SEARCH_PATH
            if (loadedLibrary == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not load the VMware Workstation VIX library.");
        }
    }

    public void Run(string program, string arguments, int timeout)
    {
        int exit = Wait(VixVM_RunProgramInGuest(vm, program, arguments, None, None, NoCallback, NoCallback),
            timeout, "run guest program", ResultExitCode);
        if (exit != 0) throw new InvalidOperationException("Guest program failed (exit " + exit + ").");
    }

    public void Copy(string source, string destination, bool toGuest, int timeout)
    {
        int job = toGuest
            ? VixVM_CopyFileFromHostToGuest(vm, source, destination, None, None, NoCallback, NoCallback)
            : VixVM_CopyFileFromGuestToHost(vm, source, destination, None, None, NoCallback, NoCallback);
        Wait(job, timeout, "copy guest file", None);
    }

    private static int Wait(int job, int timeout, string operation, int resultProperty)
    {
        if (job == None) throw new InvalidOperationException("VMware VIX could not " + operation + ".");
        try
        {
            var clock = Stopwatch.StartNew();
            byte complete;
            do
            {
                Check(VixJob_CheckCompletion(job, out complete), operation);
                if (complete != 0) break;
                if (clock.Elapsed.TotalSeconds >= timeout)
                    throw new TimeoutException("VMware VIX timed out during " + operation + ".");
                Thread.Sleep(50);
            } while (true);

            int value = None;
            ulong error = resultProperty == None ? VixJob_Wait(job, None) : VixJob_WaitForValue(job, resultProperty, out value, None);
            Check(error, operation);
            return value;
        }
        finally { Vix_ReleaseHandle(job); }
    }

    private static void Check(ulong error, string operation)
    {
        if (error != 0) throw new InvalidOperationException("VMware VIX could not " + operation + " (error " + error + ").");
    }

    public void Dispose()
    {
        if (vm != None) { Vix_ReleaseHandle(vm); vm = None; }
        if (host != None) { VixHost_Disconnect(host); host = None; }
    }
}
