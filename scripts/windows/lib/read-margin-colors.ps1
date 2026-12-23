# Private, short-lived stdin/stdout helper for visual-compat.mjs. No files,
# screenshots, window activation or changes to the target process.
$ErrorActionPreference = 'Stop'
try {
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace HeiGeCodexSkin {
    public static class MarginReader {
        [StructLayout(LayoutKind.Sequential)]
        private struct Point { public int X, Y; }
        [StructLayout(LayoutKind.Sequential)]
        private struct Rect { public int Left, Top, Right, Bottom; }

        [DllImport("user32.dll")] private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
        [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out int pid);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd, StringBuilder text, int length);
        [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool IsWindowEnabled(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool GetClientRect(IntPtr hwnd, out Rect rect);
        [DllImport("user32.dll")] private static extern bool ClientToScreen(IntPtr hwnd, ref Point position);
        [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Point position);
        [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
        [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr hwnd, IntPtr dc);
        [DllImport("gdi32.dll")] private static extern uint GetPixel(IntPtr dc, int x, int y);

        private static bool Foreground(IntPtr hwnd, int pid) {
            int owner;
            return hwnd != IntPtr.Zero && GetForegroundWindow() == hwnd && IsWindowVisible(hwnd)
                && !IsIconic(hwnd) && IsWindowEnabled(hwnd)
                && GetWindowThreadProcessId(hwnd, out owner) != 0 && owner == pid;
        }

        private static bool Geometry(IntPtr hwnd, int width, int height, out Point origin) {
            origin = new Point();
            Rect rect;
            return GetClientRect(hwnd, out rect) && Math.Abs(rect.Right - width) <= 1
                && Math.Abs(rect.Bottom - height) <= 1 && ClientToScreen(hwnd, ref origin);
        }

        public static string Read(int pid, long started, long handle, int width, int height, int[] xy) {
            if (xy.Length < 8 || xy.Length > 12 || xy.Length % 2 != 0 || width < 1 || height < 1)
                return "viewport-unsettled";
            IntPtr hwnd = new IntPtr(handle);
            if (!Foreground(hwnd, pid)) return "window-inactive";
            var name = new StringBuilder(128);
            if (GetClassName(hwnd, name, name.Capacity) == 0 || name.ToString() != "Chrome_WidgetWin_1")
                return "window-unverified";
            using (var app = Process.GetProcessById(pid)) {
                if (app.StartTime.ToUniversalTime().ToFileTimeUtc() != started ||
                    !app.ProcessName.Equals("ChatGPT", StringComparison.OrdinalIgnoreCase))
                    return "window-unverified";
            }
            // Physical coordinates even when a secondary monitor has a different DPI.
            IntPtr previous = SetThreadDpiAwarenessContext(new IntPtr(-4));
            if (previous == IntPtr.Zero) return "viewport-unsettled";
            IntPtr dc = IntPtr.Zero;
            try {
                Point origin;
                if (!Geometry(hwnd, width, height, out origin)) return "viewport-unsettled";
                var colors = new string[xy.Length / 2];
                dc = GetDC(IntPtr.Zero);
                if (dc == IntPtr.Zero) return "reader-unavailable";
                for (int i = 0; i < xy.Length; i += 2) {
                    int x = xy[i], y = xy[i+1];
                    if (x < 0 || y < 0 || x >= width - 1 || y >= height - 1) return "viewport-unsettled";
                    Point current;
                    if (!Foreground(hwnd, pid) || !Geometry(hwnd, width, height, out current)
                        || current.X != origin.X || current.Y != origin.Y) return "window-changed";
                    var pixel = new Point { X = origin.X + x, Y = origin.Y + y };
                    if (GetAncestor(WindowFromPoint(pixel), 2) != hwnd) return "window-occluded";
                    uint color = GetPixel(dc, pixel.X, pixel.Y);
                    if (color == 0xffffffff) return "reader-unavailable";
                    if (!Foreground(hwnd, pid) || GetAncestor(WindowFromPoint(pixel), 2) != hwnd)
                        return "window-occluded";
                    colors[i / 2] = color.ToString("X6");
                }
                Point end;
                if (!Geometry(hwnd, width, height, out end) || end.X != origin.X || end.Y != origin.Y)
                    return "window-changed";
                return String.Join(",", colors);
            } finally {
                if (dc != IntPtr.Zero) ReleaseDC(IntPtr.Zero, dc);
                SetThreadDpiAwarenessContext(previous);
            }
        }
    }
}
'@
    [Console]::Out.WriteLine('READY')
    [Console]::Out.Flush()
    $line = [Console]::In.ReadLine()
    if (!$line -or $line.Length -gt 180 -or $line -cnotmatch '^[0-9]+(:[0-9]+){12,16}$') {
        [Console]::Out.WriteLine('window-unverified')
        exit 0
    }
    $values = $line.Split(':')
    [Console]::Out.WriteLine([HeiGeCodexSkin.MarginReader]::Read(
        [int]$values[0], [long]$values[1], [long]$values[2], [int]$values[3], [int]$values[4],
        [int[]]$values[5..($values.Length - 1)]))
} catch {
    # Never write the request, pixels or exception text to the watcher log.
    [Console]::Out.WriteLine('reader-unavailable')
}
