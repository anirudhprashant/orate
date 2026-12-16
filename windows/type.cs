// tuxspeak-type.exe - types text at the cursor on Windows (SendInput).
// ASCII goes as real key events (US QWERTY, like the Linux xhispertool);
// anything else goes through the clipboard and Ctrl+V.
// Modes:
//   type <b64> [delay1ms] [delay2ms]   type text (b64 = UTF-8 bytes of text)
//   type-paced <b64> <delayMs> <countFile> <activeFile>
//                                      type one char at a time, stop when
//                                      activeFile disappears, write chars
//                                      typed to countFile (the recording marker)
//   backspace [n]                      press backspace n times (default 1)
//   paste                              Ctrl+V
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

static class TuxType {
    const uint INPUT_KEYBOARD = 1;
    const uint KEYEVENTF_KEYUP = 0x0002;
    const ushort VK_LSHIFT = 0xA0;
    const ushort VK_LCONTROL = 0xA2;
    const ushort VK_BACK = 0x08;

    [StructLayout(LayoutKind.Sequential)]
    struct INPUT { public uint type; public INPUTUNION u; }

    [StructLayout(LayoutKind.Explicit)]
    struct INPUTUNION {
        [FieldOffset(0)] public KEYBDINPUT ki;
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public HARDWAREINPUT hi;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct KEYBDINPUT {
        public ushort wVk; public ushort wScan; public uint dwFlags;
        public uint time; public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct MOUSEINPUT {
        public int dx; public int dy; public uint mouseData; public uint dwFlags;
        public uint time; public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct HARDWAREINPUT { public uint uMsg; public ushort wParamL; public ushort wParamH; }

    [DllImport("user32.dll", SetLastError = true)]
    static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint uPeriod);

    [DllImport("user32.dll")] static extern bool OpenClipboard(IntPtr hWndNewOwner);
    [DllImport("user32.dll")] static extern bool CloseClipboard();
    [DllImport("user32.dll")] static extern bool EmptyClipboard();
    [DllImport("user32.dll")] static extern IntPtr SetClipboardData(uint uFormat, IntPtr hMem);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalAlloc(uint uFlags, UIntPtr dwBytes);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalLock(IntPtr hMem);
    [DllImport("kernel32.dll")] static extern bool GlobalUnlock(IntPtr hMem);

    static int InputSize() { return Marshal.SizeOf(typeof(INPUT)); }

    static void Send(ushort vk, bool up) {
        INPUT[] a = new INPUT[1];
        a[0].type = INPUT_KEYBOARD;
        a[0].u.ki = new KEYBDINPUT {
            wVk = vk, wScan = 0,
            dwFlags = up ? KEYEVENTF_KEYUP : 0,
            time = 0, dwExtraInfo = IntPtr.Zero
        };
        SendInput(1, a, InputSize());
    }

    // Nearly unpaced: SendInput queues the events in order and the app
    // processes them in sequence, so a run lands in one burst. The only gap
    // is around Shift: apps that detect chords by timing (Firefox drops
    // zero-delay modifier chords) need to see the modifier first. The 1ms
    // sleeps need timeBeginPeriod(1) or Windows rounds them up to ~15.6ms.
    static void TapKey(ushort vk, bool shift) {
        if (shift) { Send(VK_LSHIFT, false); Thread.Sleep(1); }
        Send(vk, false);
        Send(vk, true);
        if (shift) { Thread.Sleep(1); Send(VK_LSHIFT, true); }
    }

    // Ctrl+V with the same pacing as the Linux do_paste().
    static void PasteV() {
        Send(VK_LCONTROL, false); Thread.Sleep(8);
        Send((ushort)'V', false);  Thread.Sleep(8);
        Send((ushort)'V', true);   Thread.Sleep(2);
        Send(VK_LCONTROL, true);   Thread.Sleep(2);
    }

    static void SetClip(string s) {
        for (int i = 0; i < 10; i++) {
            if (OpenClipboard(IntPtr.Zero)) break;
            Thread.Sleep(50);
        }
        EmptyClipboard();
        IntPtr h = GlobalAlloc(0x42, (UIntPtr)((s.Length + 1) * 2)); // GMEM_MOVEABLE|GMEM_ZEROINIT
        IntPtr p = GlobalLock(h);
        char[] c = s.ToCharArray();
        Marshal.Copy(c, 0, p, c.Length);
        Marshal.WriteInt16(p, c.Length * 2, 0);
        GlobalUnlock(h);
        SetClipboardData(13, h); // CF_UNICODETEXT; the system takes ownership
        CloseClipboard();
    }

    // US QWERTY: ASCII code -> virtual key (+ shift flag).
    static bool MapChar(char c, out ushort vk, out bool shift) {
        shift = false;
        if (c >= 'a' && c <= 'z') { vk = (ushort)('A' + (c - 'a')); return true; }
        if (c >= 'A' && c <= 'Z') { vk = (ushort)c; return true; }
        if (c >= '0' && c <= '9') { vk = (ushort)c; return true; }
        switch (c) {
            case ' ':  vk = 0x20; return true;
            case '\n': vk = 0x0D; return true;
            case '\t': vk = 0x09; return true;
            case '-':  vk = 0xBD; return true;
            case '_':  vk = 0xBD; shift = true; return true;
            case '=':  vk = 0xBB; return true;
            case '+':  vk = 0xBB; shift = true; return true;
            case '[':  vk = 0xDB; return true;
            case '{':  vk = 0xDB; shift = true; return true;
            case ']':  vk = 0xDD; return true;
            case '}':  vk = 0xDD; shift = true; return true;
            case '\\': vk = 0xDC; return true;
            case '|':  vk = 0xDC; shift = true; return true;
            case ';':  vk = 0xBA; return true;
            case ':':  vk = 0xBA; shift = true; return true;
            case '\'': vk = 0xDE; return true;
            case '"':  vk = 0xDE; shift = true; return true;
            case '`':  vk = 0xC0; return true;
            case '~':  vk = 0xC0; shift = true; return true;
            case ',':  vk = 0xBC; return true;
            case '<':  vk = 0xBC; shift = true; return true;
            case '.':  vk = 0xBE; return true;
            case '>':  vk = 0xBE; shift = true; return true;
            case '/':  vk = 0xBF; return true;
            case '?':  vk = 0xBF; shift = true; return true;
            case '!':  vk = (ushort)'1'; shift = true; return true;
            case '@':  vk = (ushort)'2'; shift = true; return true;
            case '#':  vk = (ushort)'3'; shift = true; return true;
            case '$':  vk = (ushort)'4'; shift = true; return true;
            case '%':  vk = (ushort)'5'; shift = true; return true;
            case '^':  vk = (ushort)'6'; shift = true; return true;
            case '&':  vk = (ushort)'7'; shift = true; return true;
            case '*':  vk = (ushort)'8'; shift = true; return true;
            case '(':  vk = (ushort)'9'; shift = true; return true;
            case ')':  vk = (ushort)'0'; shift = true; return true;
            default:   vk = 0; return false;
        }
    }

    // Runs of printable ASCII go as key events, non-ASCII runs are pasted
    // from the clipboard in one go. delay1 = ms before the first paste,
    // delay2 = ms between pastes.
    static void TypeText(string text, int delay1, int delay2) {
        StringBuilder run = new StringBuilder();
        StringBuilder nrun = new StringBuilder();
        bool anyPaste = false;
        foreach (char ch in text) {
            if (ch == '\r') continue;
            ushort vk; bool shift;
            if (ch < 128 && MapChar(ch, out vk, out shift)) {
                FlushPaste(nrun, ref anyPaste, delay1, delay2);
                run.Append(ch);
            } else {
                FlushRun(run);
                nrun.Append(ch);
            }
        }
        FlushRun(run);
        FlushPaste(nrun, ref anyPaste, delay1, delay2);
    }

    static void FlushPaste(StringBuilder nrun, ref bool anyPaste, int delay1, int delay2) {
        if (nrun.Length == 0) return;
        SetClip(nrun.ToString());
        Thread.Sleep(anyPaste ? delay2 : delay1);
        anyPaste = true;
        PasteV();
        nrun.Length = 0;
    }

    static void FlushRun(StringBuilder run) {
        if (run.Length == 0) return;
        foreach (char ch in run.ToString()) {
            ushort vk; bool shift;
            if (MapChar(ch, out vk, out shift)) TapKey(vk, shift);
        }
        run.Length = 0;
    }

    // Marker typing: one char at a time, count written per char, stops when
    // the active file is gone (mirrors type_marker_slow in the Linux script).
    // delayMs is 0 in practice; the per-char active-file check stays because
    // a stop racing the marker must stop the typing.
    static void TypePaced(string text, int delayMs, string countFile, string activeFile) {
        int n = 0;
        foreach (char ch in text) {
            if (!File.Exists(activeFile)) break;
            ushort vk; bool shift;
            if (MapChar(ch, out vk, out shift)) TapKey(vk, shift);
            n++;
            File.WriteAllText(countFile, n.ToString());
            if (delayMs > 0) Thread.Sleep(delayMs);
        }
    }

    static void Backspace(int n) {
        for (int i = 0; i < n; i++) {
            Send(VK_BACK, false);
            Send(VK_BACK, true);
        }
    }

    static int Main(string[] args) {
        try {
            timeBeginPeriod(1);   // make the 1ms shift gaps real, not ~15.6ms
            if (args.Length == 0) { Console.Error.WriteLine(usage()); return 1; }
            string cmd = args[0];
            if (cmd == "type" && args.Length >= 3 && args[1] == "--b64") {
                string text = Encoding.UTF8.GetString(Convert.FromBase64String(args[2]));
                int d1 = 150, d2 = 25;
                if (args.Length >= 5) {
                    int.TryParse(args[3], out d1);
                    int.TryParse(args[4], out d2);
                }
                TypeText(text, d1, d2);
            } else if (cmd == "type" && args.Length >= 2) {
                TypeText(args[1], 150, 25);
            } else if (cmd == "type-paced" && args.Length >= 5) {
                string text = Encoding.UTF8.GetString(Convert.FromBase64String(args[1]));
                int delay = int.Parse(args[2]);
                TypePaced(text, delay, args[3], args[4]);
            } else if (cmd == "backspace") {
                int n = 1;
                if (args.Length >= 2) int.TryParse(args[1], out n);
                Backspace(n);
            } else if (cmd == "paste") {
                PasteV();
            } else {
                Console.Error.WriteLine(usage());
                return 1;
            }
            return 0;
        } catch (Exception e) {
            Console.Error.WriteLine("tuxspeak-type: " + e.Message);
            return 1;
        }
    }

    static string usage() {
        return "Usage: tuxspeak-type (type <text>|type --b64 <b64> [d1] [d2]|type-paced <b64> <ms> <count> <active>|backspace [n]|paste)";
    }
}
