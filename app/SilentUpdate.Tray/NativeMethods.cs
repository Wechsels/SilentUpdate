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
    }
}
