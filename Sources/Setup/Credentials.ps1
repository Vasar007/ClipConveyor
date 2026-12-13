function Initialize-ClipTokenStore {
    if ('ClipConveyor.BotToken' -as [type]) { return }

    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Security;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;

namespace ClipConveyor
{
    public static class BotToken
    {
        // Credential Manager limits a blob to 5 * 512 bytes.
        internal const int Limit = 5 * 512 / sizeof(char);

        public static bool IsValid(SecureString value)
        {
            if (value == null || value.Length == 0 || value.Length > Limit) return false;

            var characters = new char[value.Length];
            IntPtr raw = Marshal.SecureStringToBSTR(value);
            try
            {
                Marshal.Copy(raw, characters, 0, characters.Length);
                return Regex.IsMatch(characters.AsSpan(), @"\A[1-9][0-9]{4,}:[A-Za-z0-9_-]{20,}\z");
            }
            finally
            {
                Marshal.ZeroFreeBSTR(raw);
                Array.Clear(characters);
            }
        }
    }

    public static class WindowsTokenStore
    {
        private const uint Generic = 1;
        private const uint LocalMachine = 2;

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct Credential
        {
            public uint Flags, Type;
            public string TargetName;
            public IntPtr Comment;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
            public uint BlobSize;
            public IntPtr Blob;
            public uint Persist, AttributeCount;
            public IntPtr Attributes, TargetAlias;
            public string UserName;
        }

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern bool CredWriteW(ref Credential credential, uint flags);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern bool CredReadW(string name, uint type, uint flags, out IntPtr result);

        [DllImport("advapi32.dll", ExactSpelling = true)]
        private static extern void CredFree(IntPtr result);

        public static void Write(string name, SecureString token)
        {
            var credential = new Credential
            {
                Type = Generic,
                TargetName = name,
                UserName = "Telegram",
                Persist = LocalMachine,
                BlobSize = (uint)token.Length * sizeof(char),
                Blob = Marshal.SecureStringToBSTR(token),
            };
            try
            {
                if (!CredWriteW(ref credential, 0))
                    throw new IOException("Windows Credential Manager failed to save the bot token.");
            }
            finally
            {
                Marshal.ZeroFreeBSTR(credential.Blob);
            }
        }

        public static SecureString Read(string name)
        {
            if (!CredReadW(name, Generic, 0, out var result))
                throw new IOException("Windows Credential Manager failed to read the bot token. Run setup with -StoreToken.");

            Credential credential = default;
            try
            {
                credential = Marshal.PtrToStructure<Credential>(result);
                if (credential.Blob == IntPtr.Zero || credential.BlobSize > BotToken.Limit * sizeof(char) ||
                    credential.BlobSize % sizeof(char) != 0)
                    throw new InvalidDataException("The stored bot token is invalid.");

                var token = new SecureString();
                for (int i = 0; i < credential.BlobSize; i += sizeof(char))
                    token.AppendChar((char)Marshal.ReadInt16(credential.Blob, i));
                return token;
            }
            finally
            {
                if (credential.Blob != IntPtr.Zero && credential.BlobSize <= BotToken.Limit * sizeof(char))
                    Marshal.Copy(new byte[credential.BlobSize], 0, credential.Blob, (int)credential.BlobSize);
                CredFree(result);
            }
        }
    }

    public static class LinuxTokenStore
    {
        private const UnixFileMode FilePermissions = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        private const UnixFileMode DirectoryPermissions = FilePermissions | UnixFileMode.UserExecute;
        private const int AtCurrentDirectory = -100, AtEmptyPath = 0x1000;
        private const int CloseOnExec = 1 << 19, NonBlocking = 1 << 11;
        private const int WriteOnly = 1, Create = 1 << 6, Exclusive = 1 << 7;
        private const uint NoReplace = 1;
        private const int NoEntry = 2;
        private static readonly int NoFollow =
            RuntimeInformation.ProcessArchitecture is Architecture.Arm or Architecture.Arm64 ? 1 << 15 : 1 << 17;

        // The Linux statx layout is the same on 32-bit and 64-bit systems.
        [StructLayout(LayoutKind.Explicit, Size = 256)]
        private struct Status
        {
            [FieldOffset(0)] public uint Mask;
            [FieldOffset(16)] public uint Links;
            [FieldOffset(20)] public uint Owner;
            [FieldOffset(28)] public ushort Mode;
        }

        [DllImport("libc")]
        private static extern uint geteuid();

        [DllImport("libc")]
        private static extern int statx(int fd, string path, int flags, uint mask, out Status status);

        [DllImport("libc", SetLastError = true)]
        private static extern int openat(int folder, string name, int flags, int mode);

        [DllImport("libc")]
        private static extern int renameat2(int source, string oldName, int target, string newName, uint flags);

        [DllImport("libc")]
        private static extern int unlinkat(int folder, string name, int flags);

        private static void RequirePrivate(int fd, bool directory)
        {
            const uint fields = 0x0F; // Type, mode, link count and owner.
            int mode = directory ? 0x4000 | (int)DirectoryPermissions : 0x8000 | (int)FilePermissions;
            if (statx(fd, "", AtEmptyPath, fields, out var status) != 0 || (status.Mask & fields) != fields ||
                status.Owner != geteuid() || status.Mode != mode || (!directory && status.Links != 1))
                throw new IOException("Use a private Setup directory (0700) and one regular token file (0600) under your account.");
        }

        // Pin the directory so that a rename cannot redirect a read, replacement or cleanup.
        private static SafeFileHandle OpenDirectory(string path)
        {
            int fd = openat(AtCurrentDirectory, path, CloseOnExec | NoFollow | NonBlocking, 0);
            if (fd < 0)
            {
                if (Marshal.GetLastPInvokeError() == NoEntry)
                    throw new IOException("The Setup directory is missing. Run setup with -StoreToken.");
                throw new IOException("Cannot open the private Setup directory. Use a directory you own with mode 0700.");
            }
            return new SafeFileHandle((IntPtr)fd, true);
        }

        private static SecureString ReadFile(int folder, string name, bool optional)
        {
            int fd = openat(folder, name, CloseOnExec | NoFollow | NonBlocking, 0);
            if (fd < 0)
            {
                if (Marshal.GetLastPInvokeError() == NoEntry)
                {
                    if (optional) return null;
                    throw new IOException("The bot token file is missing. Run setup with -StoreToken.");
                }
                throw new IOException("Cannot open the bot token file. Use a regular file you own with mode 0600.");
            }

            using var handle = new SafeFileHandle((IntPtr)fd, true);
            RequirePrivate(fd, false);
            using var input = new FileStream(handle, FileAccess.Read, 1);
            var buffer = new byte[BotToken.Limit + 1];
            try
            {
                int count = input.ReadAtLeast(buffer, buffer.Length, false);
                if (count > BotToken.Limit) throw new InvalidDataException("The stored bot token is too long.");

                var token = new SecureString();
                for (int i = 0; i < count; i++) token.AppendChar((char)buffer[i]);
                return token;
            }
            finally
            {
                Array.Clear(buffer);
            }
        }

        private static void WriteFile(int fd, SecureString token)
        {
            using var handle = new SafeFileHandle((IntPtr)fd, true);
            RequirePrivate(fd, false);
            using var output = new FileStream(handle, FileAccess.Write, 1);
            var buffer = new byte[token.Length];
            IntPtr raw = Marshal.SecureStringToBSTR(token);
            try
            {
                for (int i = 0; i < buffer.Length; i++)
                    buffer[i] = checked((byte)Marshal.ReadInt16(raw, i * sizeof(char)));
                output.Write(buffer);
                output.Flush(true);
            }
            finally
            {
                Array.Clear(buffer);
                Marshal.ZeroFreeBSTR(raw);
            }
        }

        public static SecureString Read(string path)
        {
            using var directory = OpenDirectory(Path.GetDirectoryName(path));
            int folder = directory.DangerousGetHandle().ToInt32();
            RequirePrivate(folder, true);
            return ReadFile(folder, Path.GetFileName(path), false);
        }

        public static void Write(string path, SecureString token)
        {
            string parent = Path.GetDirectoryName(path);
            Directory.CreateDirectory(parent, DirectoryPermissions);
            using var directory = OpenDirectory(parent);
            int folder = directory.DangerousGetHandle().ToInt32();
            RequirePrivate(folder, true);
            string name = Path.GetFileName(path);
            using var previous = ReadFile(folder, name, true);
            if (previous != null && !BotToken.IsValid(previous))
                throw new IOException("The token path contains other data. Move that file before you run setup.");

            string temporary = Path.GetRandomFileName();
            int fd = openat(folder, temporary, CloseOnExec | Create | Exclusive | WriteOnly, (int)FilePermissions);
            if (fd < 0) throw new IOException("Cannot create the private token file.");

            bool moved = false;
            try
            {
                WriteFile(fd, token);
                moved = renameat2(folder, temporary, folder, name, previous == null ? NoReplace : 0) == 0;
                if (!moved) throw new IOException("Cannot replace the bot token file.");
            }
            finally
            {
                if (!moved && unlinkat(folder, temporary, 0) != 0)
                    throw new IOException("Cannot remove the temporary token file from the Setup directory.");
            }
        }
    }
}
'@
}

function Get-ClipTokenLocation {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Config)

    $work = $Config.Setup.Paths.Work
    Assert-ClipExternalPath -Path $work
    $work = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($work))

    if ($IsWindows) {
        # Credential Manager already isolates the current user.
        $bytes = [Text.Encoding]::UTF8.GetBytes($work.ToUpperInvariant())
        $digest = [Security.Cryptography.SHA256]::HashData($bytes)
        return 'ClipConveyor/Telegram/' + [Convert]::ToHexString($digest)
    }
    if ($IsLinux) {
        $path = [IO.Path]::Combine($work, 'Setup', 'telegram.token')
        Assert-ClipExternalPath -Path $path
        return $path
    }
    throw 'The bot token store requires Windows or Linux.'
}

function Get-ClipTokenStore {
    if ($IsWindows) { return [ClipConveyor.WindowsTokenStore] }
    return [ClipConveyor.LinuxTokenStore]
}

function Get-ClipBotToken {
    [OutputType([securestring])]
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Config)

    $ErrorActionPreference = 'Stop'
    $location = Get-ClipTokenLocation -Config $Config
    Initialize-ClipTokenStore
    $store = Get-ClipTokenStore
    $token = $store::Read($location)
    if (![ClipConveyor.BotToken]::IsValid($token)) {
        if ($null -ne $token) { $token.Dispose() }
        throw 'The stored bot token is invalid. Inspect the local store before you run setup with -StoreToken.'
    }
    $token.MakeReadOnly()
    return $token
}

function Set-ClipBotToken {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Config,
        [Parameter(Mandatory)] [securestring] $Token
    )

    $ErrorActionPreference = 'Stop'
    $location = Get-ClipTokenLocation -Config $Config
    Initialize-ClipTokenStore
    if (![ClipConveyor.BotToken]::IsValid($Token)) {
        throw 'The bot token is invalid. Enter the full token without spaces.'
    }
    if ($PSCmdlet.ShouldProcess('Telegram bot token', 'Save')) {
        $store = Get-ClipTokenStore
        $store::Write($location, $Token)
    }
}
