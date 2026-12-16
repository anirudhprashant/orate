#Requires -Version 5.1
<#
  tuxspeak.ps1 - Windows port of TuxSpeak: record -> Groq Whisper -> polish -> type.
  Toggle: run once to start recording, again to stop and type the result.

  Parameters (none = toggle):
    -Toggle          start/stop recording (what the hotkey runs)
    -Stop            stop an active recording without processing (idle = no-op)
    -Last            print the last polished dictation
    -History         print the last 500 lines of history
    -Status          show recording state and paths
    -ProcessWav <f>  run the pipeline on an existing 16 kHz mono WAV
#>
param(
    [switch]$Toggle,
    [switch]$Stop,
    [switch]$Last,
    [switch]$History,
    [switch]$Status,
    [string]$ProcessWav
)

$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ErrorActionPreference = 'Continue'   # ffmpeg/schtasks write to stderr on purpose
$Work = Join-Path $env:TEMP 'tuxspeak'
New-Item -ItemType Directory -Force -Path $Work | Out-Null
$Wav = Join-Path $Work 'recording.wav'
$PidFile = Join-Path $Work 'recording.pid'
$StopReq = Join-Path $Work 'stop.request'
$MarkerActive = Join-Path $Work 'marker.active'
$MarkerCount = Join-Path $Work 'marker.count'
$Log = Join-Path $Work 'tuxspeak.log'
$HistoryFile = Join-Path $Dir 'history.txt'
$Typer = Join-Path $Dir 'tuxspeak-type.exe'
$CfgFile = Join-Path $Dir 'config.json'
$EnvFile = Join-Path $env:USERPROFILE '.env'
$Marker = '(recording...)'
$Utf8NoBom = New-Object Text.UTF8Encoding($false)

function Write-Log([string]$Message) {
    try {
        if ((Test-Path $Log) -and (Get-Item $Log).Length -gt 524288) {
            Set-Content -Path $Log -Value '' -NoNewline
        }
        $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        [IO.File]::AppendAllText($Log, $line + "`r`n", $Utf8NoBom)
    } catch { }
}

# ---- configuration ----------------------------------------------------------

$Cfg = $null
if (Test-Path $CfgFile) {
    try { $Cfg = [IO.File]::ReadAllText($CfgFile) | ConvertFrom-Json }
    catch { Write-Log "config read failed: $_" }
}

function CfgVal([string]$Name, $Default) {
    if ($Cfg -and ($Cfg.PSObject.Properties.Name -contains $Name)) {
        $v = $Cfg.$Name
        if ($null -ne $v -and "$v" -ne '') { return $v }
    }
    return $Default
}

# ---- API keys from ~/.env ---------------------------------------------------

if (Test-Path $EnvFile) {
    foreach ($line in ([IO.File]::ReadAllText($EnvFile) -split "`r?`n")) {
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $val = $Matches[2].Trim().Trim("'`"")
            Set-Item -Path ('env:' + $Matches[1]) -Value $val
        }
    }
}

$Curl = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source

# ---- helpers ----------------------------------------------------------------

function Get-RecordingPid {
    if (-not (Test-Path $PidFile)) { return 0 }
    $n = 0
    if ([int]::TryParse((Get-Content $PidFile -Raw -ErrorAction SilentlyContinue), [ref]$n)) { return $n }
    return 0
}

function Test-RecordingAlive {
    $n = Get-RecordingPid
    if ($n -le 0) { return $false }
    return [bool](Get-Process -Id $n -ErrorAction SilentlyContinue)
}

# Atomically claim the marker: rename succeeds only for the first caller.
function Claim-Marker {
    $taken = $MarkerActive + '.taken'
    try {
        [IO.File]::Move($MarkerActive, $taken)
        [IO.File]::Delete($taken)
        return $true
    } catch { return $false }
}

function Read-MarkerCount {
    $n = 0
    if (Test-Path $MarkerCount) {
        [void][int]::TryParse((Get-Content $MarkerCount -Raw -ErrorAction SilentlyContinue), [ref]$n)
        Remove-Item $MarkerCount -Force -ErrorAction SilentlyContinue
    }
    return $n
}

function Get-Device {
    $d = [string](CfgVal 'device' '')
    if ($d) { return $d }
    $list = & ffmpeg -hide_banner -list_devices true -f dshow -i dummy 2>&1 | Out-String
    $devs = @([regex]::Matches($list, '"([^"]+)" \(audio\)') | ForEach-Object { $_.Groups[1].Value })
    if ($devs.Count -eq 0) { return $null }
    $pick = $devs | Where-Object { $_ -match 'Headset|Mic' } | Select-Object -First 1
    if (-not $pick) { $pick = $devs[0] }
    return $pick
}

function Save-History([string]$Text, [string]$Raw) {
    try {
        $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $entry = "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━`r`n$ts`r`n`r`nPolished:`r`n$Text`r`n`r`nRaw transcription:`r`n$Raw`r`n`r`n"
        [IO.File]::AppendAllText($HistoryFile, $entry, $Utf8NoBom)
    } catch { Write-Log "history write failed: $_" }
}

# ---- pipeline ---------------------------------------------------------------

function Invoke-Transcribe([string]$Path, [string]$Model) {
    if (-not $env:GROQ_API_KEY) { Write-Log 'GROQ_API_KEY missing'; return '' }
    if (-not $Curl) { Write-Log 'curl.exe not found'; return '' }
    $resp = Join-Path $Work ('resp-' + [guid]::NewGuid().ToString('N') + '.json')
    $prompt = [string](CfgVal 'transcriptionPrompt' '')
    $a = @('-sS', '--max-time', '30', '-X', 'POST', 'https://api.groq.com/openai/v1/audio/transcriptions',
        '-H', "Authorization: Bearer $env:GROQ_API_KEY",
        '-H', 'Content-Type: multipart/form-data',
        '-F', "file=@$Path", '-F', "model=$Model", '-F', "prompt=$prompt",
        '-o', $resp)
    & $Curl @a | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Log "transcribe curl failed ($LASTEXITCODE)"; return '' }
    try {
        $o = [IO.File]::ReadAllText($resp, [Text.Encoding]::UTF8) | ConvertFrom-Json
        return ([string]$o.text).Trim()
    } catch { Write-Log "transcribe parse failed: $_"; return '' }
    finally { Remove-Item $resp -Force -ErrorAction SilentlyContinue }
}

function Get-PolishPrompt([string]$Raw) {
    return "Fix any obvious spelling, grammar, or transcription errors in this dictated text. Do NOT rephrase, restructure sentences, or change the tone. Preserve the original wording as much as possible. Only fix things that are clearly wrong. Return ONLY the corrected text, no explanations:`n`n$Raw"
}

function Invoke-GroqPolish([string]$PromptText) {
    $body = @{
        model = 'openai/gpt-oss-20b'
        reasoning_effort = 'low'
        max_completion_tokens = 2048
        messages = @(@{ role = 'user'; content = $PromptText })
    } | ConvertTo-Json -Depth 6
    $bodyFile = Join-Path $Work 'polish-groq.json'
    [IO.File]::WriteAllText($bodyFile, $body, $Utf8NoBom)
    $resp = Join-Path $Work 'polish-groq-resp.json'
    $a = @('-sS', '--max-time', '8', '-X', 'POST',
        'https://api.groq.com/openai/v1/chat/completions',
        '-H', "Authorization: Bearer $env:GROQ_API_KEY",
        '-H', 'Content-Type: application/json',
        '-d', "@$bodyFile", '-o', $resp)
    & $Curl @a | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Log "groq polish curl failed ($LASTEXITCODE)"; return '' }
    try {
        $o = [IO.File]::ReadAllText($resp, [Text.Encoding]::UTF8) | ConvertFrom-Json
        return [string]$o.choices[0].message.content
    } catch { Write-Log "groq polish parse failed: $_"; return '' }
    finally { Remove-Item $resp -Force -ErrorAction SilentlyContinue }
}

function Invoke-GeminiPolish([string]$PromptText) {
    $body = @{ contents = @(@{ parts = @(@{ text = $PromptText }) }) } | ConvertTo-Json -Depth 6
    $bodyFile = Join-Path $Work 'polish-gemini.json'
    [IO.File]::WriteAllText($bodyFile, $body, $Utf8NoBom)
    $resp = Join-Path $Work 'polish-gemini-resp.json'
    $a = @('-sS', '--max-time', '10', '-X', 'POST',
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-lite:generateContent',
        '-H', "x-goog-api-key: $env:GEMINI_API_KEY",
        '-H', 'Content-Type: application/json',
        '-d', "@$bodyFile", '-o', $resp)
    & $Curl @a | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Log "gemini polish curl failed ($LASTEXITCODE)"; return '' }
    try {
        $o = [IO.File]::ReadAllText($resp, [Text.Encoding]::UTF8) | ConvertFrom-Json
        return [string]$o.candidates[0].content.parts[0].text
    } catch { Write-Log "gemini polish parse failed: $_"; return '' }
    finally { Remove-Item $resp -Force -ErrorAction SilentlyContinue }
}

function Clean-Polish([string]$s) {
    if (-not $s) { return '' }
    $s = $s -replace '^```', '' -replace '```$', ''
    $s = $s -replace '^[([{]+', ''
    return $s.Trim()
}

function Invoke-Polish([string]$Raw) {
    $p = Get-PolishPrompt $Raw
    $out = ''
    if ($env:GROQ_API_KEY) { $out = Clean-Polish (Invoke-GroqPolish $p) }
    if (-not $out -and $env:GEMINI_API_KEY) { $out = Clean-Polish (Invoke-GeminiPolish $p) }
    return $out
}

function Test-Silent([string]$Path) {
    $threshold = [double](CfgVal 'silenceThreshold' -50)
    $out = & ffmpeg -hide_banner -i $Path -af volumedetect -f null NUL 2>&1 | Out-String
    if ($out -match 'max_volume:\s*(-?[0-9.]+)\s*dB') {
        $max = [double]$Matches[1]
        return ($max -lt $threshold)
    }
    return $false
}

function Type-Text([string]$Text) {
    if (-not (Test-Path $Typer)) { Write-Log "typer missing: $Typer"; return }
    $Text = $Text -replace "`r`n", "`n" -replace "`r", ''
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text))
    $d1 = [int]([double](CfgVal 'nonAsciiInitialDelay' 0.15) * 1000)
    $d2 = [int]([double](CfgVal 'nonAsciiDefaultDelay' 0.025) * 1000)
    & $Typer type --b64 $b64 $d1 $d2
}

function Process-Recording([string]$Path, [switch]$KeepFile) {
    if (-not (Test-Silent $Path)) {
        $secs = [math]::Floor((Get-Item $Path).Length / 32000)
        $model = 'whisper-large-v3-turbo'
        if ($secs -gt [int](CfgVal 'longRecordingThreshold' 1000)) { $model = 'whisper-large-v3' }
        $raw = Invoke-Transcribe $Path $model
        Write-Log "raw transcription: [$raw]"
        # Quiet rooms can squeak past the dB gate and come back as "." or a
        # hallucinated fragment - only type things that contain actual words.
        if ($raw -and ($raw -match '[\p{L}\p{N}]')) {
            $polished = Invoke-Polish $raw
            if (-not $polished) { $polished = $raw }
            Write-Log "polished: [$polished]"
            Type-Text $polished
            Save-History $polished $raw
        } elseif ($raw) {
            Write-Log "no words in transcription, cancelled: [$raw]"
        }
    } else {
        Write-Log 'silent recording, cancelled'
    }
    if (-not $KeepFile) { Remove-Item $Path -Force -ErrorAction SilentlyContinue }
}

# ---- recording control ------------------------------------------------------

# Erase a marker the hotkey daemon may already have typed (start failed).
function Undo-Marker {
    if (Claim-Marker) {
        Start-Sleep -Milliseconds 200
        $n = Read-MarkerCount
        if ($n -gt 0 -and (Test-Path $Typer)) { & $Typer backspace $n }
    }
}

function Start-Recording {
    if (Test-RecordingAlive) { Write-Log 'already recording'; return }
    if (Test-Path $PidFile) { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue }
    Remove-Item $StopReq -Force -ErrorAction SilentlyContinue

    $device = Get-Device
    if (-not $device) { Write-Log 'no audio capture device found'; Undo-Marker; return }
    Write-Log "starting recording on '$device'"

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'ffmpeg'
    $psi.Arguments = '-hide_banner -loglevel error -f dshow -i "audio=' + $device +
        '" -ac 1 -ar 16000 -y "' + $Wav + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    try { $p = [Diagnostics.Process]::Start($psi) }
    catch { Write-Log "ffmpeg start failed: $_"; Undo-Marker; return }

    # Give the Alt+Space chord time to release (parity with the Linux script).
    Start-Sleep -Milliseconds 250
    if ($p.HasExited) {
        $err = $p.StandardError.ReadToEnd()
        Write-Log "ffmpeg exited immediately: $err"
        Undo-Marker
        return
    }

    [IO.File]::WriteAllText($PidFile, $p.Id.ToString())

    # The hotkey daemon writes marker.active and types the marker itself at
    # keypress (so it shows up before PowerShell even finishes starting);
    # only set it up here when started directly from a terminal.
    if (-not (Test-Path $MarkerActive)) {
        [IO.File]::WriteAllText($MarkerActive, '')
        [IO.File]::WriteAllText($MarkerCount, '0')
        if (Test-Path $Typer) {
            $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Marker))
            & $Typer type-paced $b64 10 $MarkerCount $MarkerActive
        }
    }

    # Wait until stopped; a stop request is a 'q' on ffmpeg's stdin so the
    # WAV header gets written properly.
    $byRequest = $false
    while (-not $p.HasExited) {
        if (Test-Path $StopReq) {
            Remove-Item $StopReq -Force -ErrorAction SilentlyContinue
            $byRequest = $true
            try { $p.StandardInput.WriteLine('q') } catch { Write-Log "stdin write failed: $_" }
        }
        Start-Sleep -Milliseconds 100
    }
    $p.WaitForExit()
    $err = $p.StandardError.ReadToEnd()
    if ($err) { Write-Log "ffmpeg stderr: $err" }
    Remove-Item $PidFile -Force -ErrorAction SilentlyContinue

    # ffmpeg died on its own (device error): erase the marker here, since no
    # stop invocation will do it.
    if (-not $byRequest -and (Claim-Marker)) {
        Start-Sleep -Milliseconds 200
        $n = Read-MarkerCount
        if ($n -gt 0 -and (Test-Path $Typer)) { & $Typer backspace $n }
    }
    Write-Log 'recording ended'
}

function Stop-And-Process {
    if (-not (Test-RecordingAlive)) {
        if (Test-Path $PidFile) { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue }
        Write-Log 'stop requested but nothing is recording'
        return
    }
    Write-Log 'stopping recording'
    $claimed = Claim-Marker
    [IO.File]::WriteAllText($StopReq, '')

    $deadline = (Get-Date).AddSeconds(10)
    while ((Test-Path $PidFile) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
    }
    if (Test-Path $PidFile) {
        $n = Get-RecordingPid
        if ($n -gt 0) { Stop-Process -Id $n -Force -ErrorAction SilentlyContinue }
        Remove-Item $PidFile -Force -ErrorAction SilentlyContinue
        Write-Log "ffmpeg did not stop gracefully (pid $n)"
    }
    Start-Sleep -Milliseconds 300

    if ($claimed) {
        Start-Sleep -Milliseconds 200
        $bs = Read-MarkerCount
        if ($bs -gt 0 -and (Test-Path $Typer)) { & $Typer backspace $bs }
    }

    if (Test-Path $Wav) { Process-Recording $Wav }
}

# ---- commands ---------------------------------------------------------------

if ($Last) {
    if (-not (Test-Path $HistoryFile)) { Write-Output 'No history found.'; exit 0 }
    $content = [IO.File]::ReadAllText($HistoryFile)
    $m = [regex]::Matches($content, '(?m)^Polished:\r?\n(.+)$')
    if ($m.Count -gt 0) { Write-Output $m[$m.Count - 1].Groups[1].Value }
    exit 0
}

if ($History) {
    if (-not (Test-Path $HistoryFile)) {
        Write-Output 'No history found yet. Start dictating to build history.'
        exit 0
    }
    Get-Content $HistoryFile -Tail 500
    exit 0
}

if ($Status) {
    $state = if (Test-RecordingAlive) { 'recording (pid ' + (Get-RecordingPid) + ')' } else { 'idle' }
    Write-Output "state:   $state"
    Write-Output "wav:     $Wav"
    Write-Output "history: $HistoryFile"
    Write-Output "log:     $Log"
    exit 0
}

if ($ProcessWav) {
    if (-not (Test-Path $ProcessWav)) { Write-Error "not found: $ProcessWav"; exit 1 }
    Process-Recording $ProcessWav -KeepFile
    exit 0
}

if ($Stop) {
    Stop-And-Process
    exit 0
}

# default: toggle
Write-Log 'toggle'
if (Test-RecordingAlive) { Stop-And-Process } else { Start-Recording }
