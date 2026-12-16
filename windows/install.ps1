<#
  install.ps1 - TuxSpeak Windows installer.
  Copies the scripts, compiles the typer and hotkey daemons, stores API keys,
  picks the microphone, and registers the hotkey daemon at logon.

  Usage:
    powershell -ExecutionPolicy Bypass -File install.ps1 `
        [-GroqKey <key>] [-GeminiKey <key>] [-Device "<dshow name>"] `
        [-Hotkey "Alt+Space"] [-NoStartup] [-NoStart]

  Keys are read from an existing ~\.env if present; otherwise pass them with
  -GroqKey/-GeminiKey or add GROQ_API_KEY=/GEMINI_API_KEY= to ~\.env later.
#>
param(
    [string]$GroqKey,
    [string]$GeminiKey,
    [string]$Device,
    [string]$Hotkey = 'Alt+Space',
    [switch]$NoStartup,
    [switch]$NoStart
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dir = Join-Path $env:LOCALAPPDATA 'TuxSpeak'
$utf8 = New-Object Text.UTF8Encoding($false)

function Fail([string]$msg) { Write-Host "ERROR: $msg" -ForegroundColor Red; exit 1 }

# Native tools write to stderr on purpose (ffmpeg -list_devices, schtasks
# errors); under EAP=Stop those become terminating errors, so run them
# with EAP=Continue and capture everything.
function Invoke-Native([string]$Exe, [string[]]$ArgList) {
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { return (& $Exe @ArgList 2>&1 | Out-String) }
    finally { $ErrorActionPreference = $eap }
}

# ---- dependencies -----------------------------------------------------------

Write-Host 'Checking dependencies...'
if (-not (Get-Command ffmpeg.exe -ErrorAction SilentlyContinue)) {
    Fail 'ffmpeg not found. Install it first: winget install Gyan.FFmpeg'
}
$csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = 'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path $csc)) { Fail 'csc.exe not found (.NET Framework 4.x required)' }
if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
    Fail 'curl.exe not found (it ships with Windows 10 1803+; check PATH)'
}
Write-Host '  ffmpeg, curl, csc OK'

# ---- files ------------------------------------------------------------------

Write-Host "Installing to $dir ..."
New-Item -ItemType Directory -Force -Path $dir | Out-Null
if ($here -ne $dir) { Copy-Item (Join-Path $here 'tuxspeak.ps1') $dir -Force }

Write-Host 'Compiling tuxspeak-type.exe...'
& $csc /nologo /target:exe /out:"$dir\tuxspeak-type.exe" (Join-Path $here 'type.cs')
if ($LASTEXITCODE -ne 0) { Fail 'type.cs failed to compile' }

Write-Host 'Compiling tuxspeak-hotkey.exe...'
& $csc /nologo /target:winexe /out:"$dir\tuxspeak-hotkey.exe" (Join-Path $here 'hotkey.cs')
if ($LASTEXITCODE -ne 0) { Fail 'hotkey.cs failed to compile' }

# ---- API keys ---------------------------------------------------------------

$envFile = Join-Path $env:USERPROFILE '.env'
if (-not (Test-Path $envFile)) { New-Item -ItemType File -Path $envFile | Out-Null }
$content = Get-Content $envFile -Raw -ErrorAction SilentlyContinue
if (-not $content) { $content = '' }
if ($GroqKey -and ($content -notmatch 'GROQ_API_KEY')) {
    [IO.File]::AppendAllText($envFile, "GROQ_API_KEY=$GroqKey`r`n", $utf8)
}
if ($GeminiKey -and ($content -notmatch 'GEMINI_API_KEY')) {
    [IO.File]::AppendAllText($envFile, "GEMINI_API_KEY=$GeminiKey`r`n", $utf8)
}
$content = Get-Content $envFile -Raw -ErrorAction SilentlyContinue
$haveGroq = $content -match 'GROQ_API_KEY\s*='
$haveGemini = $content -match 'GEMINI_API_KEY\s*='
if ($haveGroq -and $haveGemini) {
    Write-Host '  API keys present in ~\.env'
} else {
    Write-Host '  API keys still missing. Add to ~\.env:' -ForegroundColor Yellow
    if (-not $haveGroq) { Write-Host '    GROQ_API_KEY=...   (console.groq.com/keys)' }
    if (-not $haveGemini) { Write-Host '    GEMINI_API_KEY=... (aistudio.google.com/apikey)' }
}

# ---- microphone -------------------------------------------------------------

if (-not $Device) {
    $existing = Join-Path $dir 'config.json'
    if (Test-Path $existing) {
        try {
            $Device = ([IO.File]::ReadAllText($existing) | ConvertFrom-Json).device
        } catch { }
    }
}
if (-not $Device) {
    Write-Host 'Looking for microphones...'
    $list = Invoke-Native 'ffmpeg' @('-hide_banner', '-list_devices', 'true', '-f', 'dshow', '-i', 'dummy')
    $devs = @([regex]::Matches($list, '"([^"]+)" \(audio\)') | ForEach-Object { $_.Groups[1].Value })
    if ($devs.Count -eq 0) { Fail 'no DirectShow audio capture devices found' }
    if ($devs.Count -eq 1) {
        $Device = $devs[0]
    } else {
        $Device = $devs | Where-Object { $_ -match 'Headset|Mic' } | Select-Object -First 1
        if (-not $Device) { $Device = $devs[0] }
        Write-Host '  Multiple microphones found, picked:' -ForegroundColor Yellow
        $devs | ForEach-Object { $mark = if ($_ -eq $Device) { ' *' } else { '' }; Write-Host "    $_$mark" }
        Write-Host '  To change it, edit "device" in config.json'
    }
}
Write-Host "  Microphone: $Device"

# ---- config -----------------------------------------------------------------

$config = @{
    device = $Device
    hotkey = $Hotkey
    longRecordingThreshold = 1000
    silenceThreshold = -50
    nonAsciiInitialDelay = 0.15
    nonAsciiDefaultDelay = 0.025
    transcriptionPrompt = ''
}
[IO.File]::WriteAllText((Join-Path $dir 'config.json'),
    ($config | ConvertTo-Json), (New-Object Text.UTF8Encoding($true)))
Write-Host "  Config: $(Join-Path $dir 'config.json')"

# ---- hotkey daemon at logon -------------------------------------------------

$exe = Join-Path $dir 'tuxspeak-hotkey.exe'
$taskOk = $false
if (-not $NoStartup) {
    $taskName = 'TuxSpeak'
    $tr = '"' + $exe + '" "' + $Hotkey + '"'
    $out = Invoke-Native 'schtasks' @('/Create', '/F', '/TN', $taskName, '/TR', $tr, '/SC', 'ONLOGON', '/RU', $env:USERNAME)
    if ($LASTEXITCODE -eq 0) {
        $taskOk = $true
        Write-Host "  Logon task '$taskName' created"
    } else {
        Write-Host "  Scheduled task failed ($($out.Trim())) - using Startup shortcut" -ForegroundColor Yellow
        $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'TuxSpeak.lnk'
        $w = New-Object -ComObject WScript.Shell
        $s = $w.CreateShortcut($lnk)
        $s.TargetPath = $exe
        $s.Arguments = '"' + $Hotkey + '"'
        $s.Save()
        Write-Host "  Startup shortcut: $lnk"
    }
}

# ---- start now --------------------------------------------------------------

if (-not $NoStart) {
    $started = $false
    if ($taskOk) {
        $run = Invoke-Native 'schtasks' @('/Run', '/TN', 'TuxSpeak')
        if ($LASTEXITCODE -eq 0) { $started = $true }
    }
    if (-not $started) {
        try {
            Start-Process -FilePath $exe -ArgumentList ('"' + $Hotkey + '"') -WindowStyle Hidden
            $started = $true
        } catch { }
    }
    if ($started) {
        $hotkeyPid = $null
        for ($i = 0; $i -lt 30 -and -not $hotkeyPid; $i++) {
            Start-Sleep -Milliseconds 200
            $hotkeyPid = Get-Process tuxspeak-hotkey -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        if ($hotkeyPid) {
            $exp = Get-Process explorer -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($exp -and $hotkeyPid.SessionId -eq $exp.SessionId) {
                Write-Host "  Hotkey daemon running in your session (pid $($hotkeyPid.Id))" -ForegroundColor Green
            } else {
                Write-Host "  Hotkey daemon running (pid $($hotkeyPid.Id), session $($hotkeyPid.SessionId))" -ForegroundColor Yellow
                if ($exp) { Write-Host "  Your desktop is session $($exp.SessionId) - it will attach at next logon" -ForegroundColor Yellow }
            }
        } else {
            Write-Host '  Hotkey daemon did not start - check %TEMP%\tuxspeak\hotkey.log' -ForegroundColor Yellow
        }
    } else {
        Write-Host '  Could not start the hotkey daemon now - it starts at next logon' -ForegroundColor Yellow
    }
}

Write-Host ''
Write-Host 'TuxSpeak installed.' -ForegroundColor Green
Write-Host 'Press ' -NoNewline
Write-Host $Hotkey -ForegroundColor Cyan -NoNewline
Write-Host ', speak, press it again. Text lands at your cursor.'
Write-Host "Files: $dir"
Write-Host "Log:   $env:TEMP\tuxspeak\tuxspeak.log"
