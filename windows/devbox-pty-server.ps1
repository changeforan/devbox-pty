#Requires -Version 5.1
<#
.SYNOPSIS
    Authenticated loopback-only Windows ConPTY terminal server for Azure Dev Tunnels.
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

    private static int _sessionSeq = 0;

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
        saltBlock[salt.Length + 3] = 1; // INT_32_BE(1)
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

    private static void SendFrame(NetworkStream ns, object writeLock, byte type, byte[] data, int offset, int count)
    {
        byte[] hdr = new byte[5];
        hdr[0] = type;
        hdr[1] = (byte)((count >> 24) & 0xFF);
        hdr[2] = (byte)((count >> 16) & 0xFF);
        hdr[3] = (byte)((count >> 8) & 0xFF);
        hdr[4] = (byte)(count & 0xFF);
        lock (writeLock)
        {
            ns.Write(hdr, 0, 5);
            if (count > 0 && data != null)
            {
                ns.Write(data, offset, count);
            }
            ns.Flush();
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

    public static void Run(int port, string tokenStr, string defaultShell)
    {
        byte[] secret = DeriveKey(tokenStr);
        TcpListener listener = new TcpListener(IPAddress.Loopback, port);
        listener.Start();
        Console.WriteLine(string.Format("[{0}] Devbox ConPTY server listening on 127.0.0.1:{1} (shell: {2})",
            DateTime.Now.ToString("HH:mm:ss"), port, defaultShell));
        Console.Out.Flush();

        while (true)
        {
            TcpClient client = listener.AcceptTcpClient();
            int sid = Interlocked.Increment(ref _sessionSeq);
            Thread t = new Thread(delegate() { HandleClient(client, sid, secret, defaultShell); });
            t.IsBackground = true;
            t.Start();
        }
    }

    private static void HandleClient(TcpClient client, int sid, byte[] secret, string defaultShell)
    {
        IntPtr hPC = IntPtr.Zero;
        IntPtr hPipeInRead = IntPtr.Zero;
        IntPtr hPipeInWrite = IntPtr.Zero;
        IntPtr hPipeOutRead = IntPtr.Zero;
        IntPtr hPipeOutWrite = IntPtr.Zero;
        IntPtr attrList = IntPtr.Zero;
        bool attrListInit = false;
        PROCESS_INFORMATION pi = new PROCESS_INFORMATION();
        object pcLock = new object();
        object writeLock = new object();
        bool pcClosed = false;
        ManualResetEvent outDone = new ManualResetEvent(false);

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
                Console.WriteLine(string.Format("[{0}] Session #{1} REJECTED (bad auth)", DateTime.Now.ToString("HH:mm:ss"), sid));
                Console.Out.Flush();
                Thread.Sleep(500);
                return;
            }

            short cols = (short)Math.Max(20, Math.Min(500, (int)ReadU16BE(resp, 32)));
            short rows = (short)Math.Max(5, Math.Min(200, (int)ReadU16BE(resp, 34)));
            int cmdLen = ReadU16BE(resp, 36);
            string cmdLine = defaultShell;
            if (cmdLen > 0)
            {
                if (cmdLen > 8192) return;
                byte[] cmdBytes = new byte[cmdLen];
                if (!ReadExact(ns, cmdBytes, cmdLen)) return;
                cmdLine = Encoding.UTF8.GetString(cmdBytes);
            }

            ns.ReadTimeout = Timeout.Infinite;

            // 3. Create pipes and ConPTY
            SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
            sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
            sa.bInheritHandle = false;

            if (!CreatePipe(out hPipeInRead, out hPipeInWrite, ref sa, 0) ||
                !CreatePipe(out hPipeOutRead, out hPipeOutWrite, ref sa, 0))
            {
                throw new Exception("CreatePipe failed: " + Marshal.GetLastWin32Error());
            }

            COORD size = new COORD();
            size.X = cols;
            size.Y = rows;
            int hr = CreatePseudoConsole(size, hPipeInRead, hPipeOutWrite, 0, out hPC);
            if (hr != 0)
            {
                throw new Exception(string.Format("CreatePseudoConsole failed: 0x{0:X8}", hr));
            }

            // Close server-side ends duplicated by ConPTY
            CloseHandle(hPipeInRead); hPipeInRead = IntPtr.Zero;
            CloseHandle(hPipeOutWrite); hPipeOutWrite = IntPtr.Zero;

            // 4. Spawn process attached to ConPTY
            IntPtr lpSize = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref lpSize);
            attrList = Marshal.AllocHGlobal(lpSize);
            if (!InitializeProcThreadAttributeList(attrList, 1, 0, ref lpSize))
            {
                throw new Exception("InitializeProcThreadAttributeList failed: " + Marshal.GetLastWin32Error());
            }
            attrListInit = true;

            if (!UpdateProcThreadAttribute(attrList, 0, (IntPtr)PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, hPC, (IntPtr)IntPtr.Size, IntPtr.Zero, IntPtr.Zero))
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
            si.lpAttributeList = attrList;

            string workDir = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            StringBuilder sbCmd = new StringBuilder(cmdLine);
            if (!CreateProcessW(null, sbCmd, IntPtr.Zero, IntPtr.Zero, false, EXTENDED_STARTUPINFO_PRESENT, IntPtr.Zero, workDir, ref si, out pi))
            {
                throw new Exception("CreateProcessW failed: " + Marshal.GetLastWin32Error() + " cmd=" + cmdLine);
            }

            // Acknowledge auth + startup OK
            ns.WriteByte(0x00);
            ns.Flush();

            Console.WriteLine(string.Format("[{0}] Session #{1} started ({2}x{3}, pid={4}): {5}",
                DateTime.Now.ToString("HH:mm:ss"), sid, cols, rows, pi.dwProcessId, cmdLine));
            Console.Out.Flush();

            uint exitCode = 0;

            // Thread A: wait for process exit -> close ConPTY so output pipe flushes & hits EOF
            Thread waitThread = new Thread(delegate()
            {
                try
                {
                    WaitForSingleObject(pi.hProcess, INFINITE);
                    GetExitCodeProcess(pi.hProcess, out exitCode);
                }
                catch { }
                lock (pcLock)
                {
                    if (!pcClosed && hPC != IntPtr.Zero)
                    {
                        pcClosed = true;
                        ClosePseudoConsole(hPC);
                        hPC = IntPtr.Zero;
                    }
                }
            });
            waitThread.IsBackground = true;
            waitThread.Start();

            // Thread B: pump ConPTY output -> client socket
            Thread outThread = new Thread(delegate()
            {
                byte[] buf = new byte[16384];
                try
                {
                    while (true)
                    {
                        uint readBytes = 0;
                        bool ok = ReadFile(hPipeOutRead, buf, (uint)buf.Length, out readBytes, IntPtr.Zero);
                        if (!ok || readBytes == 0) break;
                        SendFrame(ns, writeLock, 0x01, buf, 0, (int)readBytes);
                    }
                    waitThread.Join(1000);
                    byte[] ec = new byte[4];
                    ec[0] = (byte)((exitCode >> 24) & 0xFF);
                    ec[1] = (byte)((exitCode >> 16) & 0xFF);
                    ec[2] = (byte)((exitCode >> 8) & 0xFF);
                    ec[3] = (byte)(exitCode & 0xFF);
                    try { SendFrame(ns, writeLock, 0x03, ec, 0, 4); } catch { }
                }
                catch { }
                finally
                {
                    outDone.Set();
                    try { client.Close(); } catch { }
                }
            });
            outThread.IsBackground = true;
            outThread.Start();

            // Current thread: pump client frames -> ConPTY input / resize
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
                        int writtenTotal = 0;
                        while (writtenTotal < flen)
                        {
                            byte[] chunk;
                            if (writtenTotal == 0)
                            {
                                chunk = payload;
                            }
                            else
                            {
                                chunk = new byte[flen - writtenTotal];
                                Buffer.BlockCopy(payload, writtenTotal, chunk, 0, chunk.Length);
                            }
                            uint written = 0;
                            if (!WriteFile(hPipeInWrite, chunk, (uint)chunk.Length, out written, IntPtr.Zero) || written == 0)
                            {
                                break;
                            }
                            writtenTotal += (int)written;
                        }
                    }
                    else if (ftype == 0x02 && flen == 4)
                    {
                        COORD newSize = new COORD();
                        newSize.X = (short)Math.Max(20, Math.Min(500, (int)ReadU16BE(payload, 0)));
                        newSize.Y = (short)Math.Max(5, Math.Min(200, (int)ReadU16BE(payload, 2)));
                        lock (pcLock)
                        {
                            if (!pcClosed && hPC != IntPtr.Zero)
                            {
                                ResizePseudoConsole(hPC, newSize);
                            }
                        }
                    }
                    else if (ftype == 0x04)
                    {
                        // Keepalive ping -> echo pong
                        try { SendFrame(ns, writeLock, 0x04, null, 0, 0); } catch { }
                    }
                }
            }
            catch (IOException)
            {
                if (!outDone.WaitOne(0)) throw;
            }
            catch (ObjectDisposedException)
            {
                if (!outDone.WaitOne(0)) throw;
            }

            // Client disconnected or session ended: tear down ConPTY and ensure child exits
            lock (pcLock)
            {
                if (!pcClosed && hPC != IntPtr.Zero)
                {
                    pcClosed = true;
                    ClosePseudoConsole(hPC);
                    hPC = IntPtr.Zero;
                }
            }
            if (pi.hProcess != IntPtr.Zero)
            {
                if (WaitForSingleObject(pi.hProcess, 800) != 0)
                {
                    TerminateProcess(pi.hProcess, 1);
                }
            }
            outDone.WaitOne(1500);
            Console.WriteLine(string.Format("[{0}] Session #{1} closed (exit={2})",
                DateTime.Now.ToString("HH:mm:ss"), sid, exitCode));
            Console.Out.Flush();
        }
        catch (Exception ex)
        {
            Console.WriteLine(string.Format("[{0}] Session #{1} error: {2}",
                DateTime.Now.ToString("HH:mm:ss"), sid, ex.Message));
            Console.Out.Flush();
        }
        finally
        {
            lock (pcLock)
            {
                if (!pcClosed && hPC != IntPtr.Zero)
                {
                    pcClosed = true;
                    ClosePseudoConsole(hPC);
                    hPC = IntPtr.Zero;
                }
            }
            if (hPipeInRead != IntPtr.Zero) CloseHandle(hPipeInRead);
            if (hPipeInWrite != IntPtr.Zero) CloseHandle(hPipeInWrite);
            if (hPipeOutRead != IntPtr.Zero) CloseHandle(hPipeOutRead);
            if (hPipeOutWrite != IntPtr.Zero) CloseHandle(hPipeOutWrite);
            if (pi.hThread != IntPtr.Zero) CloseHandle(pi.hThread);
            if (pi.hProcess != IntPtr.Zero) CloseHandle(pi.hProcess);
            if (attrListInit) DeleteProcThreadAttributeList(attrList);
            if (attrList != IntPtr.Zero) Marshal.FreeHGlobal(attrList);
            try { outDone.Close(); } catch { }
            try { client.Close(); } catch { }
        }
    }
}
'@

if (-not ("DevboxPtyServer" -as [type])) {
    Add-Type -TypeDefinition $csharp -Language CSharp
}

[DevboxPtyServer]::Run($Port, $tokenStr, $DefaultShell)
