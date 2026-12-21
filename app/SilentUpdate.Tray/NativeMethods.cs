using System;
using System.Runtime.InteropServices;
using System.Text;

namespace SilentUpdateTray
{
    internal static class NativeMethods
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct LASTINPUTINFO
        {
            public uint cbSize;
            public uint dwTime;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

        [DllImport("kernel32.dll")]
        private static extern uint GetTickCount();

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool DeleteFile(string fileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateFile(string fileName, uint desiredAccess, uint shareMode, IntPtr securityAttributes, uint creationDisposition, uint flagsAndAttributes, IntPtr templateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool WriteFile(IntPtr handle, byte[] buffer, uint bytesToWrite, out uint bytesWritten, IntPtr overlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFileAttributes(string fileName);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr processHandle, uint desiredAccess, out IntPtr tokenHandle);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool GetTokenInformation(IntPtr tokenHandle, int tokenInformationClass, IntPtr tokenInformation, int tokenInformationLength, out int returnLength);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool ConvertSidToStringSid(IntPtr sid, out IntPtr stringSid);

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr handle);

        public static void HideWindow(IntPtr handle)
        {
            if (handle != IntPtr.Zero) ShowWindow(handle, 0);
        }

        public static void ShowWindow(IntPtr handle)
        {
            if (handle != IntPtr.Zero) ShowWindow(handle, 5);
        }

        public static bool RemoveZoneIdentifier(string path)
        {
            try
            {
                if (string.IsNullOrEmpty(path)) return false;
                return DeleteFile(path + ":Zone.Identifier");
            }
            catch
            {
                return false;
            }
        }

        public static bool HasZoneIdentifier(string path)
        {
            try
            {
                if (string.IsNullOrEmpty(path)) return false;
                return GetFileAttributes(path + ":Zone.Identifier") != 0xFFFFFFFF;
            }
            catch
            {
                return false;
            }
        }

        public static bool WriteZoneIdentifierForTest(string path, string content)
        {
            IntPtr handle = IntPtr.Zero;
            try
            {
                handle = CreateFile(path + ":Zone.Identifier", 0x40000000, 7, IntPtr.Zero, 2, 0x80, IntPtr.Zero);
                if (handle == new IntPtr(-1)) return false;
                byte[] bytes = Encoding.ASCII.GetBytes(content ?? "");
                uint written;
                return WriteFile(handle, bytes, (uint)bytes.Length, out written, IntPtr.Zero);
            }
            catch
            {
                return false;
            }
            finally
            {
                if (handle != IntPtr.Zero && handle != new IntPtr(-1)) CloseHandle(handle);
            }
        }

        public static double? GetIdleSeconds()
        {
            try
            {
                LASTINPUTINFO info = new LASTINPUTINFO();
                info.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
                if (!GetLastInputInfo(ref info))
                {
                    return null;
                }
                uint idleMs = unchecked(GetTickCount() - info.dwTime);
                return Math.Round(idleMs / 1000.0, 1);
            }
            catch
            {
                return null;
            }
        }

        public static int GetCurrentProcessIntegrityRid()
        {
            IntPtr token = IntPtr.Zero;
            IntPtr buffer = IntPtr.Zero;
            IntPtr sidText = IntPtr.Zero;
            try
            {
                if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out token)) return -1;
                int size = 0;
                GetTokenInformation(token, 25, IntPtr.Zero, 0, out size);
                if (size <= 0) return -1;
                buffer = Marshal.AllocHGlobal(size);
                if (!GetTokenInformation(token, 25, buffer, size, out size)) return -1;
                IntPtr sid = Marshal.ReadIntPtr(buffer);
                if (sid == IntPtr.Zero) return -1;
                if (!ConvertSidToStringSid(sid, out sidText)) return -1;
                string text = Marshal.PtrToStringUni(sidText);
                if (string.IsNullOrEmpty(text)) return -1;
                int index = text.LastIndexOf('-');
                int rid;
                if (index >= 0 && int.TryParse(text.Substring(index + 1), out rid)) return rid;
                return -1;
            }
            catch
            {
                return -1;
            }
            finally
            {
                if (sidText != IntPtr.Zero) LocalFree(sidText);
                if (buffer != IntPtr.Zero) Marshal.FreeHGlobal(buffer);
                if (token != IntPtr.Zero) CloseHandle(token);
            }
        }
    }
}
