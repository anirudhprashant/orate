// tuxspeak-hotkey.exe - global hotkey daemon for TuxSpeak on Windows.
// Registers the dictation chord (default Alt+Space) with RegisterHotKey and
// launches tuxspeak.ps1 -Toggle hidden in the logon session on each press.
// Usage: tuxspeak-hotkey.exe ["<combo>" ["<script>"]]
//   combo:  e.g. Alt+Space, Ctrl+Shift+D, F9   (default Alt+Space)
//   script: path to tuxspeak.ps1               (default: next to this exe)
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;

static class Hotkey {
    [DllImport("user32.dll", SetLastError = true)]
    static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll")]
    static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr CreateWindowEx(int dwExStyle, string lpClassName,
        string lpWindowName, int dwStyle, int x, int y, int nWidth, int nHeight,
        IntPtr hWndParent, IntPtr hMenu, IntPtr hInstance, IntPtr lpParam);

    [DllImport("user32.dll")] static extern bool DestroyWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    static extern int GetMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);
    [DllImport("user32.dll")] static extern bool TranslateMessage(ref MSG lpMsg);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessage(ref MSG lpMsg);

    [StructLayout(LayoutKind.Sequential)]
    struct MSG {
        public IntPtr hwnd; public uint message; public IntPtr wParam;
        public IntPtr lParam; public uint time; public POINT pt;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct POINT { public int x; public int y; }

    const uint MOD_ALT = 0x0001;
    const uint MOD_CONTROL = 0x0002;
    const uint MOD_SHIFT = 0x0004;
    const uint MOD_WIN = 0x0008;
    const uint MOD_NOREPEAT = 0x4000;
    const int WM_HOTKEY = 0x0312;
    static readonly IntPtr HWND_MESSAGE = new IntPtr(-3);

    static bool created;
    static readonly Mutex mutex = new Mutex(true, "Local\\TuxSpeakHotkey", out created);
    static string scriptPath;

    static void Log(string s) {
        try {
            string dir = Path.Combine(Path.GetTempPath(), "tuxspeak");
            Directory.CreateDirectory(dir);
            File.AppendAllText(Path.Combine(dir, "hotkey.log"),
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + s + Environment.NewLine);
        } catch { }
    }

    static void Spawn() {
        try {
            string ps = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.System),
                "WindowsPowerShell", "v1.0", "powershell.exe");
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = ps;
            psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \""
                + scriptPath + "\" -Toggle";
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            Process.Start(psi);
        } catch (Exception e) {
            Log("spawn failed: " + e.Message);
        }
    }

    static uint ParseKey(string t) {
        if (t.Length == 1) {
            char c = char.ToUpperInvariant(t[0]);
            if (c >= 'A' && c <= 'Z') return (uint)c;
            if (c >= '0' && c <= '9') return (uint)c;
            if (c == ' ') return 0x20;
        }
        if (t.Length >= 2 && (t[0] == 'F' || t[0] == 'f')) {
            int n;
            if (int.TryParse(t.Substring(1), out n) && n >= 1 && n <= 24)
                return (uint)(0x70 + n - 1);
        }
        switch (t.ToLowerInvariant()) {
            case "space": return 0x20;
            case "tab": return 0x09;
            case "enter": case "return": return 0x0D;
            case "backspace": return 0x08;
            case "esc": case "escape": return 0x1B;
            case "insert": case "ins": return 0x2D;
            case "delete": case "del": return 0x2E;
            case "home": return 0x24;
            case "end": return 0x23;
            case "pageup": return 0x21;
            case "pagedown": return 0x22;
            case "left": return 0x25;
            case "up": return 0x26;
            case "right": return 0x27;
            case "down": return 0x28;
            case "pause": return 0x13;
            case "capslock": return 0x14;
        }
        return 0;
    }

    static int Main(string[] args) {
        if (!created) return 0; // another instance is running

        string dir = Path.GetDirectoryName(Assembly.GetEntryAssembly().Location);
        scriptPath = Path.Combine(dir, "tuxspeak.ps1");
        string combo = "Alt+Space";
        if (args.Length > 0 && args[0].Length > 0) combo = args[0];
        if (args.Length > 1 && args[1].Length > 0) scriptPath = args[1];

        uint mods = MOD_NOREPEAT;
        uint vk = 0;
        foreach (string tok in combo.Split('+')) {
            string t = tok.Trim();
            if (t.Length == 0) continue;
            switch (t.ToLowerInvariant()) {
                case "alt": mods |= MOD_ALT; continue;
                case "ctrl": case "control": mods |= MOD_CONTROL; continue;
                case "shift": mods |= MOD_SHIFT; continue;
                case "win": case "super": case "meta": mods |= MOD_WIN; continue;
            }
            vk = ParseKey(t);
            if (vk == 0) { Log("unknown key in hotkey '" + combo + "': " + t); return 1; }
        }
        if (vk == 0) { Log("no key in hotkey '" + combo + "'"); return 1; }
        if (!File.Exists(scriptPath)) { Log("script not found: " + scriptPath); return 1; }

        IntPtr hwnd = CreateWindowEx(0, "STATIC", "tuxspeak-hotkey",
            0, 0, 0, 0, 0, HWND_MESSAGE, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        if (hwnd == IntPtr.Zero) { Log("CreateWindowEx failed"); return 1; }

        if (!RegisterHotKey(hwnd, 1, mods, vk)) {
            Log("RegisterHotKey failed for '" + combo + "' (already taken?)");
            return 1;
        }
        Log("registered '" + combo + "' -> " + scriptPath);

        MSG msg;
        while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0) {
            if (msg.message == WM_HOTKEY) Spawn();
            TranslateMessage(ref msg);
            DispatchMessage(ref msg);
        }
        UnregisterHotKey(hwnd, 1);
        DestroyWindow(hwnd);
        return 0;
    }
}
