#Requires -Version 5.1
<#
.SYNOPSIS
    Authenticated loopback-only Windows ConPTY terminal server for Azure Dev Tunnels.
    Supports persistent detach/reattach sessions with scrollback replay (tmux-style),
    multiple named sessions, and one-shot ephemeral commands.
    Runs directly inside your logged-in Windows user session (no OpenSSH S4U / AD DC required).
#>
param(
    [int]$Port = 2222,
    [string]$TokenFile = (Join-Path $env:USERPROFILE ".devbox-pty\token"),
    [string]$DefaultShell = ""
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $TokenFile)) {
    Write-Error "Token file not found: $TokenFile"
    exit 1
}
$tokenStr = (Get-Content -Raw $TokenFile).Trim()
if ($tokenStr.Length -lt 6) {
    Write-Error "Token in $TokenFile must be at least 6 characters."
    exit 1
}

if (-not $DefaultShell) {
    $pwsh = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($pwsh) {
        $DefaultShell = $pwsh.Source
    } elseif (Test-Path "C:\Program Files\PowerShell\7\pwsh.exe") {
        $DefaultShell = "C:\Program Files\PowerShell\7\pwsh.exe"
    } else {
        $DefaultShell = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
    }
}

$csharp = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

public static class DevboxPtyServer
{
    private const uint EXTENDED_STARTUPINFO_PRESENT = 0x00080000;
    private const int PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE = 0x00020016;
    private const int STARTF_USESTDHANDLES = 0x00000100;
    private const uint INFINITE = 0xFFFFFFFF;
    private static readonly IntPtr INVALID_HANDLE_VALUE = new IntPtr(-1);

    [StructLayout(LayoutKind.Sequential)]
    private struct COORD
    {
        public short X;
        public short Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SECURITY_ATTRIBUTES
    {
        public int nLength;
        public IntPtr lpSecurityDescriptor;
        public bool bInheritHandle;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO
    {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public int dwX;
        public int dwY;
        public int dwXSize;
        public int dwYSize;
        public int dwXCountChars;
        public int dwYCountChars;
        public int dwFillAttribute;
        public int dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFOEX
    {
        public STARTUPINFO StartupInfo;
        public IntPtr lpAttributeList;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public int dwProcessId;
        public int dwThreadId;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern int CreatePseudoConsole(COORD size, IntPtr hInput, IntPtr hOutput, uint dwFlags, out IntPtr phPC);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern int ResizePseudoConsole(IntPtr hPC, COORD size);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern void ClosePseudoConsole(IntPtr hPC);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CreatePipe(out IntPtr hReadPipe, out IntPtr hWritePipe, ref SECURITY_ATTRIBUTES lpPipeAttributes, int nSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool InitializeProcThreadAttributeList(IntPtr lpAttributeList, int dwAttributeCount, int dwFlags, ref IntPtr lpSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool UpdateProcThreadAttribute(IntPtr lpAttributeList, uint dwFlags, IntPtr Attribute, IntPtr lpValue, IntPtr cbSize, IntPtr lpPreviousValue, IntPtr lpReturnSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern void DeleteProcThreadAttributeList(IntPtr lpAttributeList);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CreateProcessW(
        string lpApplicationName,
        StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        bool bInheritHandles,
        uint dwCreationFlags,
        IntPtr lpEnvironment,
        string lpCurrentDirectory,
        ref STARTUPINFOEX lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr hProcess, uint uExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadFile(IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToRead, out uint lpNumberOfBytesRead, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool WriteFile(IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToWrite, out uint lpNumberOfBytesWritten, IntPtr lpOverlapped);

    private static int _clientSeq = 0;
    private static readonly object _sessionsLock = new object();
    private static readonly Dictionary<string, PtySession> _sessions = new Dictionary<string, PtySession>(StringComparer.OrdinalIgnoreCase);

    private static void Log(string msg)
    {
        Console.WriteLine(string.Format("[{0}] {1}", DateTime.Now.ToString("HH:mm:ss"), msg));
        Console.Out.Flush();
    }

    private sealed class RingBuffer
    {
        private readonly byte[] _buf;
        private int _head = 0;
        private int _len = 0;
        private readonly object _lock = new object();

        public RingBuffer(int capacity)
        {
            _buf = new byte[capacity];
        }

        public void Append(byte[] data, int offset, int count)
        {
            if (count <= 0) return;
            lock (_lock)
            {
                int cap = _buf.Length;
                if (count >= cap)
                {
                    Buffer.BlockCopy(data, offset + (count - cap), _buf, 0, cap);
                    _head = 0;
                    _len = cap;
                    return;
                }
                int writePos = (_head + _len) % cap;
                int first = Math.Min(count, cap - writePos);
                Buffer.BlockCopy(data, offset, _buf, writePos, first);
                int rem = count - first;
                if (rem > 0)
                {
                    Buffer.BlockCopy(data, offset + first, _buf, 0, rem);
                }
                int newLen = _len + count;
                if (newLen > cap)
                {
                    _head = (_head + (newLen - cap)) % cap;
                    _len = cap;
                }
                else
                {
                    _len = newLen;
                }
            }
        }

        public byte[] Snapshot()
        {
            lock (_lock)
            {
                if (_len == 0) return new byte[0];
                byte[] outBuf = new byte[_len];
                int cap = _buf.Length;
                int first = Math.Min(_len, cap - _head);
                Buffer.BlockCopy(_buf, _head, outBuf, 0, first);
                if (first < _len)
                {
                    Buffer.BlockCopy(_buf, 0, outBuf, first, _len - first);
                }
                // If wrapped, skip partial UTF-8 continuation bytes at the start
                int skip = 0;
                if (_len == cap)
                {
                    while (skip < outBuf.Length && skip < 8 && (outBuf[skip] & 0xC0) == 0x80)
                    {
                        skip++;
                    }
                }
                if (skip == 0) return outBuf;
                byte[] trimmed = new byte[outBuf.Length - skip];
                Buffer.BlockCopy(outBuf, skip, trimmed, 0, trimmed.Length);
                return trimmed;
            }
        }
    }

    private sealed class ClientAttachment
    {
        public readonly int ClientId;
        public readonly TcpClient Tcp;
        public readonly NetworkStream Stream;
        public readonly object WriteLock = new object();
        public volatile bool Closed = false;

        public ClientAttachment(int clientId, TcpClient tcp, NetworkStream stream)
        {
            ClientId = clientId;
            Tcp = tcp;
            Stream = stream;
        }

        public bool TrySendFrame(byte type, byte[] data, int offset, int count)
        {
            if (Closed) return false;
            try
            {
                SendFrame(Stream, WriteLock, type, data, offset, count);
                return true;
            }
            catch
            {
                Closed = true;
                return false;
            }
        }

        public void CloseQuietly()
        {
            Closed = true;
            try { Tcp.Close(); } catch { }
        }
    }

    private sealed class PtySession
    {
        public readonly string Name;
        public readonly bool Persistent;
        public readonly string ShellCmd;
        public readonly DateTime CreatedAt;
        public int Pid;
        public short Cols;
        public short Rows;

        private readonly object _sync = new object();
        private readonly object _pcLock = new object();
        private readonly object _inLock = new object();
        private readonly RingBuffer _history;

        private IntPtr _hPC = IntPtr.Zero;
        private IntPtr _hPipeInWrite = IntPtr.Zero;
        private IntPtr _hPipeOutRead = IntPtr.Zero;
        private IntPtr _attrList = IntPtr.Zero;
        private bool _attrListInit = false;
        private IntPtr _hProcess = IntPtr.Zero;
        private IntPtr _hThread = IntPtr.Zero;
        private bool _pcClosed = false;
        private bool _exited = false;
        private uint _exitCode = 0;
        private ClientAttachment _attached = null;

        public PtySession(string name, bool persistent, string shellCmd, short cols, short rows)
        {
            Name = name;
            Persistent = persistent;
            ShellCmd = shellCmd;
            Cols = cols;
            Rows = rows;
            CreatedAt = DateTime.UtcNow;
            _history = new RingBuffer(persistent ? 131072 : 65536);
        }

        public bool IsExited
        {
            get { lock (_sync) { return _exited; } }
        }

        public bool IsAttached
        {
            get { lock (_sync) { return _attached != null && !_attached.Closed; } }
        }

        public void Start()
        {
            IntPtr hPipeInRead = IntPtr.Zero;
            IntPtr hPipeOutWrite = IntPtr.Zero;
            try
            {
                SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
                sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
                sa.bInheritHandle = false;

                if (!CreatePipe(out hPipeInRead, out _hPipeInWrite, ref sa, 0) ||
                    !CreatePipe(out _hPipeOutRead, out hPipeOutWrite, ref sa, 0))
                {
                    throw new Exception("CreatePipe failed: " + Marshal.GetLastWin32Error());
                }

                COORD size = new COORD();
                size.X = Cols;
                size.Y = Rows;
                int hr = CreatePseudoConsole(size, hPipeInRead, hPipeOutWrite, 0, out _hPC);
                if (hr != 0)
                {
                    throw new Exception(string.Format("CreatePseudoConsole failed: 0x{0:X8}", hr));
                }

                CloseHandle(hPipeInRead); hPipeInRead = IntPtr.Zero;
                CloseHandle(hPipeOutWrite); hPipeOutWrite = IntPtr.Zero;

                IntPtr lpSize = IntPtr.Zero;
                InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref lpSize);
                _attrList = Marshal.AllocHGlobal(lpSize);
                if (!InitializeProcThreadAttributeList(_attrList, 1, 0, ref lpSize))
                {
                    throw new Exception("InitializeProcThreadAttributeList failed: " + Marshal.GetLastWin32Error());
                }
                _attrListInit = true;

                if (!UpdateProcThreadAttribute(_attrList, 0, (IntPtr)PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, _hPC, (IntPtr)IntPtr.Size, IntPtr.Zero, IntPtr.Zero))
                {
                    throw new Exception("UpdateProcThreadAttribute failed: " + Marshal.GetLastWin32Error());
                }

                STARTUPINFOEX si = new STARTUPINFOEX();
                si.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
                // Explicitly set stdio handles to INVALID_HANDLE_VALUE so when the server
                // runs daemonized with redirected stdout/stderr (e.g. via supervisor.ps1),
                // Windows attaches the child's stdio to the ConPTY instead of inheriting
                // the parent's log file handles.
                si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
                si.StartupInfo.hStdInput = INVALID_HANDLE_VALUE;
                si.StartupInfo.hStdOutput = INVALID_HANDLE_VALUE;
                si.StartupInfo.hStdError = INVALID_HANDLE_VALUE;
                si.lpAttributeList = _attrList;

                string workDir = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                StringBuilder sbCmd = new StringBuilder(ShellCmd);
                PROCESS_INFORMATION pi;
                if (!CreateProcessW(null, sbCmd, IntPtr.Zero, IntPtr.Zero, false, EXTENDED_STARTUPINFO_PRESENT, IntPtr.Zero, workDir, ref si, out pi))
                {
                    throw new Exception("CreateProcessW failed: " + Marshal.GetLastWin32Error() + " cmd=" + ShellCmd);
                }
                _hProcess = pi.hProcess;
                _hThread = pi.hThread;
                Pid = pi.dwProcessId;

                Thread waitThread = new Thread(RunWaitExit);
                waitThread.IsBackground = true;
                waitThread.Start();

                Thread outThread = new Thread(RunOutputPump);
                outThread.IsBackground = true;
                outThread.Start();

                Log(string.Format("Session '{0}' started ({1}, {2}x{3}, pid={4}): {5}",
                    Name, Persistent ? "persistent" : "ephemeral", Cols, Rows, Pid, ShellCmd));
            }
            catch
            {
                if (hPipeInRead != IntPtr.Zero) CloseHandle(hPipeInRead);
                if (hPipeOutWrite != IntPtr.Zero) CloseHandle(hPipeOutWrite);
                ClosePseudoConsoleSafe();
                CleanupHandles();
                throw;
            }
        }

        private void ClosePseudoConsoleSafe()
        {
            lock (_pcLock)
            {
                if (!_pcClosed && _hPC != IntPtr.Zero)
                {
                    _pcClosed = true;
                    ClosePseudoConsole(_hPC);
                    _hPC = IntPtr.Zero;
                }
            }
        }

        private void CleanupHandles()
        {
            lock (_inLock)
            {
                if (_hPipeInWrite != IntPtr.Zero) { CloseHandle(_hPipeInWrite); _hPipeInWrite = IntPtr.Zero; }
            }
            if (_hPipeOutRead != IntPtr.Zero) { CloseHandle(_hPipeOutRead); _hPipeOutRead = IntPtr.Zero; }
            if (_hThread != IntPtr.Zero) { CloseHandle(_hThread); _hThread = IntPtr.Zero; }
            if (_hProcess != IntPtr.Zero) { CloseHandle(_hProcess); _hProcess = IntPtr.Zero; }
            if (_attrListInit) { DeleteProcThreadAttributeList(_attrList); _attrListInit = false; }
            if (_attrList != IntPtr.Zero) { Marshal.FreeHGlobal(_attrList); _attrList = IntPtr.Zero; }
        }

        private void RunWaitExit()
        {
            try
            {
                if (_hProcess != IntPtr.Zero)
                {
                    WaitForSingleObject(_hProcess, INFINITE);
                    uint ec = 0;
                    GetExitCodeProcess(_hProcess, out ec);
                    lock (_sync) { _exitCode = ec; }
                }
            }
            catch { }
            ClosePseudoConsoleSafe();
        }

        private void RunOutputPump()
        {
            byte[] buf = new byte[16384];
            try
            {
                while (true)
                {
                    uint readBytes = 0;
                    bool ok = ReadFile(_hPipeOutRead, buf, (uint)buf.Length, out readBytes, IntPtr.Zero);
                    if (!ok || readBytes == 0) break;

                    if (_history != null)
                    {
                        _history.Append(buf, 0, (int)readBytes);
                    }

                    ClientAttachment att;
                    lock (_sync) { att = _attached; }
                    if (att != null)
                    {
                        if (!att.TrySendFrame(0x01, buf, 0, (int)readBytes))
                        {
                            DetachClient(att);
                        }
                    }
                }
            }
            catch { }
            finally
            {
                // Brief wait so RunWaitExit records exitCode
                if (_hProcess != IntPtr.Zero)
                {
                    WaitForSingleObject(_hProcess, 500);
                    uint ec = 0;
                    if (GetExitCodeProcess(_hProcess, out ec))
                    {
                        lock (_sync) { _exitCode = ec; }
                    }
                }

                ClientAttachment att;
                uint finalCode;
                lock (_sync)
                {
                    _exited = true;
                    att = _attached;
                    _attached = null;
                    finalCode = _exitCode;
                }

                if (Persistent)
                {
                    lock (_sessionsLock)
                    {
                        PtySession cur;
                        if (_sessions.TryGetValue(Name, out cur) && cur == this)
                        {
                            _sessions.Remove(Name);
                        }
                    }
                }

                if (att != null)
                {
                    byte[] ecBytes = new byte[4];
                    ecBytes[0] = (byte)((finalCode >> 24) & 0xFF);
                    ecBytes[1] = (byte)((finalCode >> 16) & 0xFF);
                    ecBytes[2] = (byte)((finalCode >> 8) & 0xFF);
                    ecBytes[3] = (byte)(finalCode & 0xFF);
                    att.TrySendFrame(0x03, ecBytes, 0, 4);
                    att.CloseQuietly();
                }

                ClosePseudoConsoleSafe();
                CleanupHandles();
                Log(string.Format("Session '{0}' ended (pid={1}, exit={2})", Name, Pid, finalCode));
            }
        }

        public bool AttachClient(ClientAttachment newAtt, short cols, short rows, bool isNewSession)
        {
            // Send session info frame (0x06) before any terminal data can arrive
            byte[] info = Encoding.UTF8.GetBytes(string.Format("{0}\t{1}", Name, isNewSession ? "created" : "reattached"));
            if (!newAtt.TrySendFrame(0x06, info, 0, info.Length))
            {
                return false;
            }

            ClientAttachment oldAtt = null;
            byte[] replay = null;
            bool needResize = false;
            bool alreadyExited = false;
            uint finalExitCode = 0;

            // Acquire newAtt.WriteLock BEFORE _sync so live RunOutputPump frames wait
            // until replay finishes (strictly in-order, zero lost/interleaved bytes).
            lock (newAtt.WriteLock)
            {
                lock (_sync)
                {
                    replay = _history.Snapshot();
                    if (_exited)
                    {
                        alreadyExited = true;
                        finalExitCode = _exitCode;
                    }
                    else
                    {
                        oldAtt = _attached;
                        _attached = newAtt;
                        if (cols != Cols || rows != Rows)
                        {
                            Cols = cols;
                            Rows = rows;
                            needResize = true;
                        }
                    }
                }

                // Write replay bytes strictly before any subsequent live frames
                if (replay != null && replay.Length > 0)
                {
                    try
                    {
                        int off = 0;
                        while (off < replay.Length)
                        {
                            int chunk = Math.Min(16384, replay.Length - off);
                            SendFrameUnlocked(newAtt.Stream, 0x01, replay, off, chunk);
                            off += chunk;
                        }
                    }
                    catch
                    {
                        newAtt.Closed = true;
                        DetachClient(newAtt);
                        return false;
                    }
                }

                if (alreadyExited)
                {
                    try
                    {
                        byte[] ecBytes = new byte[4];
                        ecBytes[0] = (byte)((finalExitCode >> 24) & 0xFF);
                        ecBytes[1] = (byte)((finalExitCode >> 16) & 0xFF);
                        ecBytes[2] = (byte)((finalExitCode >> 8) & 0xFF);
                        ecBytes[3] = (byte)(finalExitCode & 0xFF);
                        SendFrameUnlocked(newAtt.Stream, 0x03, ecBytes, 0, 4);
                    }
                    catch { }
                    return false;
                }
            }

            // Detach previous client cleanly (tmux attach -d behavior)
            if (oldAtt != null && oldAtt != newAtt)
            {
                byte[] msg = Encoding.UTF8.GetBytes(string.Format("Detached: another client attached to session '{0}'.", Name));
                oldAtt.TrySendFrame(0x05, msg, 0, msg.Length);
                oldAtt.CloseQuietly();
                Log(string.Format("Client #{0} took over session '{1}' from client #{2}", newAtt.ClientId, Name, oldAtt.ClientId));
            }

            if (needResize)
            {
                Resize(cols, rows);
            }
            return true;
        }

        public void DetachClient(ClientAttachment att)
        {
            bool detached = false;
            lock (_sync)
            {
                if (_attached == att)
                {
                    _attached = null;
                    detached = true;
                }
            }
            if (detached && Persistent && !IsExited)
            {
                Log(string.Format("Client #{0} detached from session '{1}' (pid={2} still running)", att.ClientId, Name, Pid));
            }
        }

        public bool WriteInput(byte[] payload, int len)
        {
            lock (_inLock)
            {
                if (_hPipeInWrite == IntPtr.Zero) return false;
                int writtenTotal = 0;
                while (writtenTotal < len)
                {
                    byte[] chunk;
                    if (writtenTotal == 0)
                    {
                        chunk = payload;
                    }
                    else
                    {
                        chunk = new byte[len - writtenTotal];
                        Buffer.BlockCopy(payload, writtenTotal, chunk, 0, chunk.Length);
                    }
                    uint written = 0;
                    if (!WriteFile(_hPipeInWrite, chunk, (uint)chunk.Length, out written, IntPtr.Zero) || written == 0)
                    {
                        return false;
                    }
                    writtenTotal += (int)written;
                }
                return true;
            }
        }

        public void Resize(short cols, short rows)
        {
            lock (_sync)
            {
                Cols = cols;
                Rows = rows;
            }
            COORD newSize = new COORD();
            newSize.X = cols;
            newSize.Y = rows;
            lock (_pcLock)
            {
                if (!_pcClosed && _hPC != IntPtr.Zero)
                {
                    ResizePseudoConsole(_hPC, newSize);
                }
            }
        }

        public void Kill()
        {
            if (Persistent)
            {
                lock (_sessionsLock)
                {
                    PtySession cur;
                    if (_sessions.TryGetValue(Name, out cur) && cur == this)
                    {
                        _sessions.Remove(Name);
                    }
                }
            }
            ClosePseudoConsoleSafe();
            IntPtr hp = _hProcess;
            if (hp != IntPtr.Zero)
            {
                if (WaitForSingleObject(hp, 800) != 0)
                {
                    try { TerminateProcess(hp, 1); } catch { }
                }
            }
        }
    }

    private static bool IsHex64(string s)
    {
        if (s == null || s.Length != 64) return false;
        for (int i = 0; i < 64; i++)
        {
            char c = s[i];
            bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
            if (!ok) return false;
        }
        return true;
    }

    private static byte[] HexToBytes(string hex)
    {
        byte[] bytes = new byte[hex.Length / 2];
        for (int i = 0; i < bytes.Length; i++)
        {
            bytes[i] = Convert.ToByte(hex.Substring(i * 2, 2), 16);
        }
        return bytes;
    }

    private static byte[] Pbkdf2Sha256(byte[] password, byte[] salt, int iterations)
    {
        byte[] saltBlock = new byte[salt.Length + 4];
        Buffer.BlockCopy(salt, 0, saltBlock, 0, salt.Length);
        saltBlock[salt.Length + 3] = 1;
        using (HMACSHA256 hmac = new HMACSHA256(password))
        {
            byte[] u = hmac.ComputeHash(saltBlock);
            byte[] result = new byte[u.Length];
            Buffer.BlockCopy(u, 0, result, 0, u.Length);
            for (int i = 1; i < iterations; i++)
            {
                u = hmac.ComputeHash(u);
                for (int j = 0; j < result.Length; j++) result[j] ^= u[j];
            }
            return result;
        }
    }

    private static byte[] DeriveKey(string tokenStr)
    {
        if (IsHex64(tokenStr))
        {
            return HexToBytes(tokenStr);
        }
        return Pbkdf2Sha256(Encoding.UTF8.GetBytes(tokenStr), Encoding.UTF8.GetBytes("devbox-pty-v2"), 100000);
    }

    private static bool FixedTimeEquals(byte[] a, byte[] b)
    {
        if (a == null || b == null || a.Length != b.Length) return false;
        int diff = 0;
        for (int i = 0; i < a.Length; i++) diff |= (a[i] ^ b[i]);
        return diff == 0;
    }

    private static bool ReadExact(Stream s, byte[] buf, int count)
    {
        int off = 0;
        while (off < count)
        {
            int n = s.Read(buf, off, count - off);
            if (n <= 0) return false;
            off += n;
        }
        return true;
    }

    private static void SendFrameUnlocked(NetworkStream ns, byte type, byte[] data, int offset, int count)
    {
        byte[] hdr = new byte[5];
        hdr[0] = type;
        hdr[1] = (byte)((count >> 24) & 0xFF);
        hdr[2] = (byte)((count >> 16) & 0xFF);
        hdr[3] = (byte)((count >> 8) & 0xFF);
        hdr[4] = (byte)(count & 0xFF);
        ns.Write(hdr, 0, 5);
        if (count > 0 && data != null)
        {
            ns.Write(data, offset, count);
        }
        ns.Flush();
    }

    private static void SendFrame(NetworkStream ns, object writeLock, byte type, byte[] data, int offset, int count)
    {
        lock (writeLock)
        {
            SendFrameUnlocked(ns, type, data, offset, count);
        }
    }

    private static ushort ReadU16BE(byte[] b, int off)
    {
        return (ushort)((b[off] << 8) | b[off + 1]);
    }

    private static int ReadI32BE(byte[] b, int off)
    {
        return (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3];
    }

    private static string SanitizeSessionName(string raw)
    {
        if (string.IsNullOrEmpty(raw)) return "main";
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < raw.Length && sb.Length < 40; i++)
        {
            char c = raw[i];
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_')
            {
                sb.Append(c);
            }
        }
        return sb.Length > 0 ? sb.ToString() : "main";
    }

    private static string PickNextSessionName()
    {
        for (int i = 1; i < 1000; i++)
        {
            string cand = "s" + i;
            if (!_sessions.ContainsKey(cand)) return cand;
        }
        return "s" + DateTime.UtcNow.Ticks;
    }

    private static PtySession GetOrCreatePersistentSession(string name, string cmdLine, short cols, short rows, out bool isNew)
    {
        PtySession existing = null;
        lock (_sessionsLock)
        {
            if (string.IsNullOrEmpty(name))
            {
                name = PickNextSessionName();
            }
            else if (_sessions.TryGetValue(name, out existing))
            {
                if (!existing.IsExited)
                {
                    isNew = false;
                    return existing;
                }
                _sessions.Remove(name);
                existing = null;
            }
        }

        PtySession created = new PtySession(name, true, cmdLine, cols, rows);
        created.Start();
        lock (_sessionsLock)
        {
            if (_sessions.TryGetValue(name, out existing) && !existing.IsExited)
            {
                // Race with another thread creating the same session name
                created.Kill();
                isNew = false;
                return existing;
            }
            _sessions[name] = created;
        }
        isNew = true;
        return created;
    }

    public static void Run(int port, string tokenStr, string defaultShell)
    {
        byte[] secret = DeriveKey(tokenStr);
        TcpListener listener = new TcpListener(IPAddress.Loopback, port);
        listener.Start();
        Log(string.Format("Devbox ConPTY server listening on 127.0.0.1:{0} (shell: {1}, persistent sessions enabled)", port, defaultShell));

        while (true)
        {
            TcpClient client = listener.AcceptTcpClient();
            int cid = Interlocked.Increment(ref _clientSeq);
            Thread t = new Thread(delegate() { HandleClient(client, cid, secret, defaultShell); });
            t.IsBackground = true;
            t.Start();
        }
    }

    private static void SendControlReply(NetworkStream ns, object writeLock, string body, uint exitCode)
    {
        ns.WriteByte(0x00);
        ns.Flush();
        if (!string.IsNullOrEmpty(body))
        {
            byte[] b = Encoding.UTF8.GetBytes(body);
            SendFrame(ns, writeLock, 0x01, b, 0, b.Length);
        }
        byte[] ec = new byte[4];
        ec[0] = (byte)((exitCode >> 24) & 0xFF);
        ec[1] = (byte)((exitCode >> 16) & 0xFF);
        ec[2] = (byte)((exitCode >> 8) & 0xFF);
        ec[3] = (byte)(exitCode & 0xFF);
        SendFrame(ns, writeLock, 0x03, ec, 0, 4);
    }

    private static void HandleClient(TcpClient client, int cid, byte[] secret, string defaultShell)
    {
        ClientAttachment att = null;
        PtySession session = null;

        try
        {
            client.NoDelay = true;
            NetworkStream ns = client.GetStream();
            ns.ReadTimeout = 10000;

            // 1. Send 32-byte random challenge
            byte[] challenge = new byte[32];
            using (RandomNumberGenerator rng = RandomNumberGenerator.Create())
            {
                rng.GetBytes(challenge);
            }
            ns.Write(challenge, 0, 32);
            ns.Flush();

            // 2. Read 32-byte HMAC + cols(2) + rows(2) + cmdLen(2)
            byte[] resp = new byte[38];
            if (!ReadExact(ns, resp, 38))
            {
                return;
            }

            byte[] expected;
            using (HMACSHA256 hmac = new HMACSHA256(secret))
            {
                expected = hmac.ComputeHash(challenge);
            }
            byte[] provided = new byte[32];
            Buffer.BlockCopy(resp, 0, provided, 0, 32);
            if (!FixedTimeEquals(expected, provided))
            {
                Log(string.Format("Client #{0} REJECTED (bad auth)", cid));
                Thread.Sleep(500);
                return;
            }

            short cols = (short)Math.Max(20, Math.Min(500, (int)ReadU16BE(resp, 32)));
            short rows = (short)Math.Max(5, Math.Min(200, (int)ReadU16BE(resp, 34)));
            int cmdLen = ReadU16BE(resp, 36);
            byte[] cmdBytes = new byte[0];
            if (cmdLen > 0)
            {
                if (cmdLen > 8192) return;
                cmdBytes = new byte[cmdLen];
                if (!ReadExact(ns, cmdBytes, cmdLen)) return;
            }

            ns.ReadTimeout = Timeout.Infinite;
            object ctrlLock = new object();

            // 3. Parse mode:
            //    - cmdLen == 0                  => attach/create persistent session "main"
            //    - cmdBytes[0] == 0x00          => v2 control verb (attach / new / list / kill)
            //    - otherwise                    => ephemeral one-shot command
            bool isPersistent = true;
            string sessionName = "main";
            string cmdLine = defaultShell;

            if (cmdLen > 0 && cmdBytes[0] == 0x00)
            {
                string ctrl = Encoding.UTF8.GetString(cmdBytes, 1, cmdLen - 1);
                string[] parts = ctrl.Split(new char[] { '\n' }, 3);
                string op = parts[0].Trim().ToLowerInvariant();

                if (op == "list")
                {
                    StringBuilder sb = new StringBuilder();
                    lock (_sessionsLock)
                    {
                        foreach (KeyValuePair<string, PtySession> kv in _sessions)
                        {
                            PtySession s = kv.Value;
                            if (s.IsExited) continue;
                            long up = (long)(DateTime.UtcNow - s.CreatedAt).TotalSeconds;
                            sb.Append(string.Format("{0}\t{1}\t{2}x{3}\t{4}\t{5}\t{6}\n",
                                s.Name, s.Pid, s.Cols, s.Rows, s.IsAttached ? "attached" : "detached", up, Path.GetFileName(s.ShellCmd)));
                        }
                    }
                    SendControlReply(ns, ctrlLock, sb.ToString(), 0);
                    return;
                }
                else if (op == "kill")
                {
                    string target = parts.Length > 1 ? SanitizeSessionName(parts[1]) : "main";
                    PtySession victim = null;
                    lock (_sessionsLock)
                    {
                        _sessions.TryGetValue(target, out victim);
                    }
                    if (victim != null && !victim.IsExited)
                    {
                        victim.Kill();
                        SendControlReply(ns, ctrlLock, string.Format("Killed session '{0}' (pid={1}).\n", target, victim.Pid), 0);
                    }
                    else
                    {
                        SendControlReply(ns, ctrlLock, string.Format("Session '{0}' not found.\n", target), 1);
                    }
                    return;
                }
                else if (op == "new")
                {
                    isPersistent = true;
                    sessionName = ""; // auto-allocate s1, s2, ...
                    if (parts.Length > 1 && parts[1].Trim().Length > 0)
                    {
                        cmdLine = parts[1].Trim();
                    }
                }
                else if (op == "attach")
                {
                    isPersistent = true;
                    sessionName = SanitizeSessionName(parts.Length > 1 ? parts[1].Trim() : "main");
                    if (parts.Length > 2 && parts[2].Trim().Length > 0)
                    {
                        cmdLine = parts[2].Trim();
                    }
                }
                else
                {
                    return;
                }
            }
            else if (cmdLen > 0)
            {
                isPersistent = false;
                sessionName = "_eph_" + cid;
                cmdLine = Encoding.UTF8.GetString(cmdBytes);
            }

            // 4. Create or attach session
            bool isNew = true;
            if (isPersistent)
            {
                session = GetOrCreatePersistentSession(sessionName, cmdLine, cols, rows, out isNew);
            }
            else
            {
                session = new PtySession(sessionName, false, cmdLine, cols, rows);
                session.Start();
            }

            // Acknowledge auth + startup OK before streaming frames
            ns.WriteByte(0x00);
            ns.Flush();

            att = new ClientAttachment(cid, client, ns);
            if (!session.AttachClient(att, cols, rows, isNew))
            {
                return;
            }

            // 5. Pump client frames -> session input / resize / keepalive / detach
            byte[] hdr = new byte[5];
            try
            {
                while (ReadExact(ns, hdr, 5))
                {
                    byte ftype = hdr[0];
                    int flen = ReadI32BE(hdr, 1);
                    if (flen < 0 || flen > 1048576) break;

                    byte[] payload = null;
                    if (flen > 0)
                    {
                        payload = new byte[flen];
                        if (!ReadExact(ns, payload, flen)) break;
                    }

                    if (ftype == 0x01 && flen > 0)
                    {
                        if (!session.WriteInput(payload, flen)) break;
                    }
                    else if (ftype == 0x02 && flen == 4)
                    {
                        short nc = (short)Math.Max(20, Math.Min(500, (int)ReadU16BE(payload, 0)));
                        short nr = (short)Math.Max(5, Math.Min(200, (int)ReadU16BE(payload, 2)));
                        session.Resize(nc, nr);
                    }
                    else if (ftype == 0x04)
                    {
                        att.TrySendFrame(0x04, null, 0, 0);
                    }
                    else if (ftype == 0x05)
                    {
                        // Explicit client detach
                        break;
                    }
                }
            }
            catch (IOException) { }
            catch (ObjectDisposedException) { }
        }
        catch (Exception ex)
        {
            Log(string.Format("Client #{0} error: {1}", cid, ex.Message));
        }
        finally
        {
            if (session != null && att != null)
            {
                session.DetachClient(att);
            }
            if (session != null && !session.Persistent)
            {
                session.Kill();
            }
            if (att != null)
            {
                att.CloseQuietly();
            }
            else
            {
                try { client.Close(); } catch { }
            }
        }
    }
}
'@

if (-not ("DevboxPtyServer" -as [type])) {
    Add-Type -TypeDefinition $csharp -Language CSharp
}

[DevboxPtyServer]::Run($Port, $tokenStr, $DefaultShell)
