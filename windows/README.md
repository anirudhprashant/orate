# TuxSpeak for Windows

The same pipeline as the Linux tool, ported: press <kbd>Alt</kbd>+<kbd>Space</kbd>,
speak, press it again. Groq Whisper transcribes, Groq/Gemini polish the text, and a
virtual keyboard types it wherever your cursor is.

```mermaid
flowchart LR
  A(["Alt+Space"]) --> B["Record<br/>ffmpeg / dshow"]
  B --> C["Transcribe<br/>Groq Whisper"]
  C --> D["Polish<br/>Groq gpt-oss-20b"]
  D --> E["Type at cursor<br/>SendInput"]
```

## Requirements

- Windows 10 1803+ (tested on Windows 11, PowerShell 5.1)
- [ffmpeg](https://ffmpeg.org) on PATH (`winget install Gyan.FFmpeg`)
- Two free API keys, no card:

| Key | Does | Get it |
|---|---|---|
| **Groq** | Speech to text (Whisper) | [console.groq.com/keys](https://console.groq.com/keys) |
| **Gemini** | Fallback for cleaning up the text if the Groq call fails | [aistudio.google.com/apikey](https://aistudio.google.com/apikey) |

## Install

```powershell
git clone https://github.com/anirudhprashant/tuxspeak.git
cd tuxspeak\windows
powershell -ExecutionPolicy Bypass -File install.ps1 `
    -GroqKey gsk_... -GeminiKey AIza...
```

The installer compiles the two helper exes into `%LOCALAPPDATA%\TuxSpeak`, stores
the keys in `~\.env`, picks your microphone (edit `"device"` in `config.json`
to change it), and registers the hotkey daemon to start at logon.

Then press <kbd>Alt</kbd>+<kbd>Space</kbd>, speak, press it again.

## How it differs from the Linux version

| | Linux | Windows |
|---|---|---|
| Record | `pw-record` (PipeWire) | `ffmpeg -f dshow` |
| Type | `xhispertoold` via `/dev/uinput` | `SendInput` (tuxspeak-type.exe) |
| Unicode | clipboard + Ctrl+V | clipboard + Ctrl+V (same) |
| Hotkey | desktop settings | `RegisterHotKey` daemon (tuxspeak-hotkey.exe) |
| Silence cancels | yes | yes |
| History | `~/.local/share/xhisper/history.txt` | `%LOCALAPPDATA%\TuxSpeak\history.txt` |

Same behaviour: silence cancels without an API call, polish falls back
Groq → Gemini → raw transcript, long recordings switch to `whisper-large-v3`,
every dictation is saved raw and polished, and a `(recording...)` marker shows in
the text box while recording.

Not ported (Linux-only): hold-to-talk on a bare Alt, `xhisper-gui` popup, Omarchy
bar button. Toggle mode only.

## Commands

Run from any PowerShell window:

| Command | Does |
|---|---|
| `tuxspeak.ps1` | Toggle: start/stop recording (what the hotkey runs) |
| `tuxspeak.ps1 -Last` | Print the last polished dictation |
| `tuxspeak.ps1 -History` | Print the last 500 lines of history |
| `tuxspeak.ps1 -Status` | Show recording state and paths |
| `tuxspeak.ps1 -Stop` | Stop an active recording without processing |
| `tuxspeak.ps1 -ProcessWav <file>` | Run the pipeline on an existing 16 kHz mono WAV |

## Configure

`%LOCALAPPDATA%\TuxSpeak\config.json`:

| Setting | Default | Meaning |
|---|---|---|
| `device` | auto-picked | DirectShow audio capture device name |
| `hotkey` | `Alt+Space` | Chord the daemon listens for (used at install) |
| `longRecordingThreshold` | `1000` | Seconds before switching to the larger Whisper model |
| `silenceThreshold` | `-50` | dB level counted as silence |
| `nonAsciiInitialDelay` | `0.15` | Seconds before the first Unicode paste |
| `nonAsciiDefaultDelay` | `0.025` | Seconds between Unicode pastes |

To change the hotkey after install: `schtasks /Delete /TN TuxSpeak`, edit the
shortcut/task arguments (e.g. `"Ctrl+Alt+D"`), or recreate the logon task:

```powershell
schtasks /Create /TN TuxSpeak /TR "`"$env:LOCALAPPDATA\TuxSpeak\tuxspeak-hotkey.exe`" `"Ctrl+Alt+D`"" /SC ONLOGON /RU $env:USERNAME
```

## Troubleshooting

| Symptom | Fix |
|---|---|
| Nothing happens on the hotkey | Check `%TEMP%\tuxspeak\hotkey.log`; re-run `install.ps1` |
| Recording but no text | Check the Groq key in `~\.env`, then read `%TEMP%\tuxspeak\tuxspeak.log` |
| Text not polished | Check the Groq and Gemini keys. Raw text is typed as a fallback |
| Wrong microphone | Edit `"device"` in `config.json` (names from `ffmpeg -list_devices true -f dshow -i dummy`) |
| Text won't type into an admin window | Windows blocks input injection into elevated apps from a normal process. Run the hotkey daemon and script elevated if you need that |
| Punctuation types wrong characters | The key map is US QWERTY (same as the Linux version) |

## Privacy

Audio is recorded locally and sent only to Groq for transcription. Only the
resulting text goes to Gemini. Nothing else leaves your machine, and there is
no TuxSpeak server.

## Licence

GPL 3.0, same as the rest of the repository.
