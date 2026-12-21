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

        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

        [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)]
        private static extern int SetWindowTheme(IntPtr hwnd, string subAppName, string subIdList);

        [DllImport("uxtheme.dll", EntryPoint = "#132")]
        private static extern bool ShouldSystemUseDarkModeNative();

        [DllImport("uxtheme.dll", EntryPoint = "#133")]
        private static extern bool AllowDarkModeForWindowNative(IntPtr hwnd, bool allow);

        [DllImport("user32.dll")]
        private static extern bool IsWindow(IntPtr hwnd);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct RTL_OSVERSIONINFOW
        {
            public uint dwOSVersionInfoSize;
            public uint dwMajorVersion;
            public uint dwMinorVersion;
            public uint dwBuildNumber;
            public uint dwPlatformId;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
            public string szCSDVersion;
        }

        [DllImport("ntdll.dll")]
        private static extern int RtlGetVersion(ref RTL_OSVERSIONINFOW version);

        private static int windowsBuild;

        private static int WindowsBuild()
        {
            if (windowsBuild > 0) return windowsBuild;
            try
            {
                RTL_OSVERSIONINFOW info = new RTL_OSVERSIONINFOW();
                info.dwOSVersionInfoSize = (uint)Marshal.SizeOf(typeof(RTL_OSVERSIONINFOW));
                if (RtlGetVersion(ref info) == 0 && info.dwBuildNumber > 0)
                {
                    windowsBuild = (int)info.dwBuildNumber;
                    return windowsBuild;
                }
            }
            catch
            {
            }
            try
            {
                windowsBuild = Environment.OSVersion.Version.Build;
                return windowsBuild;
            }
            catch
            {
                return 0;
            }
        }

        private static bool IsWindowsAtLeast(int build)
        {
            return WindowsBuild() >= build;
        }

        // Reads the Windows app theme preference (Settings > Personalization > Colors).
        public static bool IsSystemDarkTheme()
        {
            try
            {
                using (Microsoft.Win32.RegistryKey key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(
                    @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"))
                {
                    if (key != null)
                    {
                        object value = key.GetValue("AppsUseLightTheme");
                        if (value is int) return (int)value == 0;
                        if (value is long) return (long)value == 0;
                    }
                }
            }
            catch
            {
            }
            try
            {
                if (IsWindowsAtLeast(18362)) return ShouldSystemUseDarkModeNative();
            }
            catch
            {
            }
            return false;
        }

        // Applies dark/light DWM title bar attributes. Colors are COLORREF values; pass
        // highContrast=true to reset custom colors and let Windows high contrast take over.
        public static void ApplyTitleBar(IntPtr handle, bool dark, int captionRgb, int textRgb, int borderRgb, bool highContrast)
        {
            if (handle == IntPtr.Zero || !IsWindow(handle)) return;
            try
            {
                int flag = dark ? 1 : 0;
                int hr = DwmSetWindowAttribute(handle, 20, ref flag, sizeof(int));
                if (hr != 0) DwmSetWindowAttribute(handle, 19, ref flag, sizeof(int));
                if (IsWindowsAtLeast(22000))
                {
                    int defaultColor = unchecked((int)0xFFFFFFFF);
                    int caption = highContrast ? defaultColor : captionRgb;
                    int text = highContrast ? defaultColor : textRgb;
                    int border = highContrast ? defaultColor : borderRgb;
                    DwmSetWindowAttribute(handle, 35, ref caption, sizeof(int));
                    DwmSetWindowAttribute(handle, 36, ref text, sizeof(int));
                    DwmSetWindowAttribute(handle, 34, ref border, sizeof(int));
                }
            }
            catch
            {
            }
        }

        // Uses the Explorer dark/light visual style for native controls and their scrollbars.
        public static void ApplyControlTheme(IntPtr handle, bool dark, bool highContrast)
        {
            if (handle == IntPtr.Zero) return;
            try
            {
                if (highContrast)
                {
                    SetWindowTheme(handle, null, null);
                    return;
                }
                if (IsWindowsAtLeast(17763))
                {
                    try { AllowDarkModeForWindowNative(handle, dark); } catch { }
                }
                SetWindowTheme(handle, dark ? "DarkMode_Explorer" : "Explorer", null);
            }
            catch
            {
            }
        }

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
