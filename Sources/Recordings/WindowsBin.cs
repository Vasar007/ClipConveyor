using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

namespace ClipConveyor.Recordings;

public static class WindowsBin
{
    // Match the native method order through RecycleItem. No permanent removal API is exposed.
    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellItem
    {
        [PreserveSig] int BindToHandler(IntPtr context, in Guid handler, in Guid iid, out ITransferSource transfer);
        [PreserveSig] int GetParent(out IShellItem parent);
    }

    [ComImport, Guid("00ADB003-BDE9-45C6-8E29-D09F9353E108"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITransferSource
    {
        [PreserveSig] int Advise(IntPtr sink, out uint cookie);
        [PreserveSig] int Unadvise(uint cookie);
        [PreserveSig] int SetProperties(IntPtr properties);
        [PreserveSig] int OpenItem(IntPtr item, uint flags, in Guid iid, out IntPtr result);
        [PreserveSig] int MoveItem(IntPtr item, IntPtr parent, IntPtr name, uint flags, out IntPtr result);
        [PreserveSig] int RecycleItem(IShellItem item, IShellItem bin, uint flags, out IShellItem result);
    }

    [DllImport("shell32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern int SHCreateItemFromParsingName(string path, IntPtr context, in Guid iid, out IShellItem item);

    [DllImport("shell32.dll", ExactSpelling = true)]
    private static extern int SHGetKnownFolderItem(in Guid folder, uint flags, IntPtr token, in Guid iid, out IShellItem item);

    private static readonly Guid TransferHandler = new("D5E346A1-F753-4932-B403-4574800E2498");
    private static readonly Guid RecycleFolder = new("B7534046-3ECB-4C18-BE4E-64CD4CB7D6AC");

    public static bool HasReceipt(int status, bool hasItem)
    {
        // Retry, ignore and pending can also have positive return codes.
        const int CopyEngineYes = 0x00270001;
        return hasItem && (status == 0 || status == CopyEngineYes);
    }

    public static bool TryRecycle(string path)
    {
        if (!OperatingSystem.IsWindows() || !Environment.UserInteractive ||
            Thread.CurrentThread.GetApartmentState() != ApartmentState.STA ||
            !Path.IsPathFullyQualified(path) || Path.GetFullPath(path).StartsWith(@"\\", StringComparison.Ordinal) ||
            new DriveInfo(path).DriveType != DriveType.Fixed || !File.Exists(path))
        {
            return false;
        }

        IShellItem source = null;
        IShellItem parent = null;
        IShellItem bin = null;
        IShellItem result = null;
        ITransferSource transfer = null;
        var itemId = typeof(IShellItem).GUID;
        var sourceId = typeof(ITransferSource).GUID;
        try
        {
            if (SHCreateItemFromParsingName(path, IntPtr.Zero, itemId, out source) != 0 || source == null ||
                source.GetParent(out parent) != 0 || parent == null ||
                parent.BindToHandler(IntPtr.Zero, TransferHandler, sourceId, out transfer) != 0 || transfer == null ||
                SHGetKnownFolderItem(RecycleFolder, 0, IntPtr.Zero, itemId, out bin) != 0 || bin == null)
            {
                return false;
            }

            var status = transfer.RecycleItem(source, bin, 0, out result);
            return HasReceipt(status, result != null);
        }
        finally
        {
            if (result != null) Marshal.ReleaseComObject(result);
            if (bin != null) Marshal.ReleaseComObject(bin);
            if (transfer != null) Marshal.ReleaseComObject(transfer);
            if (parent != null) Marshal.ReleaseComObject(parent);
            if (source != null) Marshal.ReleaseComObject(source);
        }
    }
}
