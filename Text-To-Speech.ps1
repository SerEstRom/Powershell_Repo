# ==============================================================================
# USER CONFIGURATION (Edit defaults here)
# ==============================================================================
[bool]$UseDefaults  = $false  # $true = bypass prompts and use defaults below; $false = prompt (Enter accepts defaults)
$DefaultVoice       = 1       # Index (1-based) or exact/partial voice name
[int]$DefaultRate   = 0       # Speech speed: -10 (slowest) to 10 (fastest)
[int]$DefaultPitch  = 3       # Pitch option [3]: "x-low" [1], "low" [2], "medium" [3], "high" [4], "x-high" [5]
$DefaultAction      = "S"     # "S" = Save .wav + .srt (default), "R" = Read aloud

# --- Caption / video options ---
[int]$CaptionMaxWords      = 8          # Max words per caption line in the SRT
[int]$ChunkMaxChars        = 3000       # Text is spoken in chunks of about this many characters, then joined
$ChapterKeywords           = "Section,Module,Chapter"  # Comma-separated. A line STARTING with one of these becomes a chapter ("" = no chapters)
[bool]$CreateVideo         = $true      # Wanted default for .mp4. Automatically treated as $false if ffmpeg is not found
$BackgroundColor           = "black"    # ffmpeg color name or hex like 0x1E1E1E (used when no image is set)
$BackgroundImage           = ""         # Full path to .png/.jpg (leave "" for solid color), e.g. "C:\Images\bg.jpg"
[int]$VideoWidth           = 1920
[int]$VideoHeight          = 1080
[int]$CaptionFontSize      = 18         # libass units (relative to a 288px-tall canvas); 16-24 is typical
[bool]$BurnCaptions        = $true      # $true = captions burned into video; $false = video without captions
[bool]$PauseAtEnd          = $true      # $true = wait for Enter before the window closes
# ==============================================================================

# Any unexpected error: show it and keep the window open
trap {
    Write-Host "`nUNEXPECTED ERROR: $($_.Exception.Message)" -ForegroundColor Red
    if ($_.ScriptStackTrace) { Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray }
    Read-Host "Press Enter to close"
    break
}

Add-Type -AssemblyName System.Speech
Add-Type -AssemblyName System.Windows.Forms

# Native word-timing capture (PowerShell's event queue can't deliver events during a blocking Speak call).
# If this fails to compile, we fall back to estimated caption timing.
$captureAvailable = $false
try {
    if (-not ('WordCapture' -as [type])) {
        $speechDll = [System.Speech.Synthesis.SpeechSynthesizer].Assembly.Location
        Add-Type -ReferencedAssemblies $speechDll -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Speech.Synthesis;

public class WordCapture {
    public List<string> Words = new List<string>();
    public List<TimeSpan> Starts = new List<TimeSpan>();
    public void Attach(SpeechSynthesizer s) { s.SpeakProgress += OnProgress; }
    public void Detach(SpeechSynthesizer s) { s.SpeakProgress -= OnProgress; }
    private void OnProgress(object sender, SpeakProgressEventArgs e) {
        Words.Add(e.Text);
        Starts.Add(e.AudioPosition);
    }
}
"@
    }
    $captureAvailable = $true
}
catch {
    Write-Host "Word-timing helper could not be compiled: $($_.Exception.Message)" -ForegroundColor Yellow
    Write-Host "Captions will use estimated timing instead." -ForegroundColor Yellow
}

function Exit-Script {
    if ($PauseAtEnd) { Read-Host "`nPress Enter to close" | Out-Null }
    exit
}

# ==============================================================================
# ffmpeg detection / setup
# ==============================================================================
$script:FfmpegPath    = $null
$script:FfmpegHasSubs = $false

# Returns the path of a working ffmpeg (verified by actually running it), or $null
function Find-Ffmpeg {
    $candidates = New-Object System.Collections.Generic.List[string]

    $cmd = Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $candidates.Add($cmd.Source) }

    $fixed = @(
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links\ffmpeg.exe",
        "$env:ProgramData\chocolatey\bin\ffmpeg.exe",
        "$env:SystemDrive\ffmpeg\bin\ffmpeg.exe",
        "$env:ProgramFiles\ffmpeg\bin\ffmpeg.exe",
        "$env:USERPROFILE\scoop\shims\ffmpeg.exe"
    )
    foreach ($f in $fixed) { if ($f -and (Test-Path -LiteralPath $f)) { $candidates.Add($f) } }

    $wingetRoot = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages"
    if (Test-Path -LiteralPath $wingetRoot) {
        $hit = Get-ChildItem -LiteralPath $wingetRoot -Filter ffmpeg.exe -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { $candidates.Add($hit.FullName) }
    }

    foreach ($p in $candidates) {
        try {
            $prev = $ErrorActionPreference; $ErrorActionPreference = "Continue"
            $o = & $p -hide_banner -version 2>&1
            $code = $LASTEXITCODE
            $ErrorActionPreference = $prev
            if ($code -eq 0 -and (($o | Select-Object -First 1) -match 'ffmpeg version')) { return $p }
        }
        catch { $ErrorActionPreference = "Stop" }
    }
    return $null
}

# Burned-in captions need ffmpeg's "subtitles" filter (libass). Most full builds have it.
function Test-FfmpegSubtitles([string]$path) {
    try {
        $prev = $ErrorActionPreference; $ErrorActionPreference = "Continue"
        $o = (& $path -hide_banner -filters 2>&1) -join "`n"
        $ErrorActionPreference = $prev
        return ($o -match '(?m)\bsubtitles\b')
    }
    catch { return $false }
}

function Show-FfmpegInstructions {
    Write-Host "`n--- How to install ffmpeg (Windows) ---" -ForegroundColor Cyan
    Write-Host " Option 1 (easiest): open a terminal and run"
    Write-Host "     winget install --id Gyan.FFmpeg -e" -ForegroundColor White
    Write-Host " Option 2 (Chocolatey):"
    Write-Host "     choco install ffmpeg" -ForegroundColor White
    Write-Host " Option 3 (manual):"
    Write-Host "     1. Download 'ffmpeg-release-essentials.zip' from https://www.gyan.dev/ffmpeg/builds/"
    Write-Host "     2. Extract it, e.g. to C:\ffmpeg"
    Write-Host "     3. Add C:\ffmpeg\bin to your PATH (Start > 'Edit the system environment variables' > Environment Variables > Path > New)"
    Write-Host " Then close and reopen PowerShell, and verify with:  ffmpeg -version"
    Write-Host "(This script also finds ffmpeg in C:\ffmpeg\bin and in winget/Chocolatey/Scoop folders even if PATH isn't set.)" -ForegroundColor DarkGray
}

function Install-Ffmpeg {
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $winget) {
        Write-Host "winget was not found on this PC, so I can't install automatically." -ForegroundColor Yellow
        Show-FfmpegInstructions
        return
    }
    Write-Host "`nInstalling ffmpeg with winget (this can take a minute)..." -ForegroundColor Cyan
    try {
        $prev = $ErrorActionPreference; $ErrorActionPreference = "Continue"
        & winget install --id Gyan.FFmpeg -e --accept-source-agreements --accept-package-agreements
        $ErrorActionPreference = $prev
    }
    catch {
        Write-Host "winget install failed: $($_.Exception.Message)" -ForegroundColor Red
    }
    # Pick up the new PATH in this session
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
}

$script:FfmpegPath = Find-Ffmpeg

if (-not $script:FfmpegPath -and $CreateVideo) {
    Write-Host "`nffmpeg was not found (or does not run). It is only needed for the optional .mp4 video." -ForegroundColor Yellow
    if ($UseDefaults) {
        Write-Host "UseDefaults is on, so video creation is skipped. WAV + SRT will still be made." -ForegroundColor Yellow
    }
    else {
        while (-not $script:FfmpegPath) {
            Write-Host "`n  [I] Install ffmpeg now with winget"
            Write-Host "  [H] Show install instructions"
            Write-Host "  [C] I installed it, check again"
            Write-Host "  [S] Skip video (default)"
            $choice = (Read-Host "Choose I / H / C / S [Default: S]").Trim().ToUpper()
            if ([string]::IsNullOrWhiteSpace($choice) -or $choice -eq 'S') { break }

            switch ($choice) {
                'I' { Install-Ffmpeg;           $script:FfmpegPath = Find-Ffmpeg }
                'H' { Show-FfmpegInstructions }
                'C' { $script:FfmpegPath = Find-Ffmpeg }
                default { Write-Host "Please enter I, H, C or S." -ForegroundColor Yellow }
            }

            if (-not $script:FfmpegPath -and ($choice -eq 'I' -or $choice -eq 'C')) {
                Write-Host "ffmpeg still not detected. You may need to restart PowerShell after installing." -ForegroundColor Yellow
            }
        }
    }
}

if ($script:FfmpegPath) {
    $script:FfmpegHasSubs = Test-FfmpegSubtitles $script:FfmpegPath
    Write-Host "ffmpeg ready: $($script:FfmpegPath)" -ForegroundColor DarkGray
    if ($BurnCaptions -and -not $script:FfmpegHasSubs) {
        Write-Host "This ffmpeg build lacks the 'subtitles' filter; videos will be made without burned-in captions." -ForegroundColor Yellow
    }
}
else {
    Write-Host "Video creation disabled (no ffmpeg). Default video option is now OFF." -ForegroundColor Yellow
}

# Effective default for the video option: wanted AND possible
$defaultMakeVideo = ($CreateVideo -and [bool]$script:FfmpegPath)

# ==============================================================================
# 1. Select the .txt file
# ==============================================================================
$fileDialog = New-Object System.Windows.Forms.OpenFileDialog
$fileDialog.Title = "Select a Text File for Text-to-Speech"
$fileDialog.Filter = "Text Files (*.txt)|*.txt|All Files (*.*)|*.*"

if ($fileDialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) {
    Write-Host "No file selected. Exiting..." -ForegroundColor Yellow
    Exit-Script
}

$inputFile = $fileDialog.FileName
$textContent = Get-Content -Path $inputFile -Raw

if ([string]::IsNullOrWhiteSpace($textContent)) {
    Write-Host "The selected file is empty. Exiting..." -ForegroundColor Red
    Exit-Script
}

# ==============================================================================
# 2. Initialize SpeechSynthesizer & list enabled voices
# ==============================================================================
$synth = New-Object System.Speech.Synthesis.SpeechSynthesizer
$voices = @($synth.GetInstalledVoices() | Where-Object { $_.Enabled })

if ($voices.Count -eq 0) {
    Write-Host "No enabled voices found. Exiting..." -ForegroundColor Red
    $synth.Dispose()
    Exit-Script
}

function Format-SrtTime([TimeSpan]$ts) {
    $hours = [int][Math]::Floor($ts.TotalHours)
    return ("{0:00}:{1:00}:{2:00},{3:000}" -f $hours, $ts.Minutes, $ts.Seconds, $ts.Milliseconds)
}

function Resolve-DefaultVoiceIndex($defaultVoiceSetting, $voiceList) {
    $num = 0
    if ([int]::TryParse("$defaultVoiceSetting", [ref]$num) -and $num -ge 1 -and $num -le $voiceList.Count) {
        return $num
    }
    if (-not [string]::IsNullOrWhiteSpace("$defaultVoiceSetting")) {
        for ($idx = 0; $idx -lt $voiceList.Count; $idx++) {
            if ($voiceList[$idx].VoiceInfo.Name -like "*$defaultVoiceSetting*") {
                return ($idx + 1)
            }
        }
    }
    return 1
}

# Reads duration (seconds) from a PCM WAV by walking the chunks to find "data"
function Get-WavDuration([string]$path) {
    $fs = [System.IO.File]::OpenRead($path)
    try {
        $br = New-Object System.IO.BinaryReader($fs)
        $null = $br.ReadBytes(12)   # RIFF, size, WAVE
        $byteRate = 0; $dataSize = 0
        while ($fs.Position + 8 -le $fs.Length) {
            $id   = [System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
            $size = $br.ReadUInt32()
            if ($id -eq "fmt ") {
                $null = $br.ReadBytes(8)           # format, channels, sample rate
                $byteRate = $br.ReadUInt32()
                $null = $br.ReadBytes([int]$size - 12)
            }
            elseif ($id -eq "data") {
                $dataSize = [double]$size
                break
            }
            else {
                $null = $br.ReadBytes([int]$size)
            }
        }
        if ($byteRate -le 0) { return 0 }
        return [double]($dataSize / $byteRate)
    }
    finally { $fs.Close() }
}

# Builds SRT lines from word timings
function New-SrtFromWords($words, $starts, [TimeSpan]$totalDuration, [int]$maxWords) {
    $lines = New-Object System.Collections.Generic.List[string]
    $idx = 1
    for ($i = 0; $i -lt $words.Count; $i += $maxWords) {
        $last  = [Math]::Min($i + $maxWords - 1, $words.Count - 1)
        $start = [TimeSpan]$starts[$i]
        if (($last + 1) -lt $words.Count) { $end = [TimeSpan]$starts[$last + 1] } else { $end = $totalDuration }
        if ($end -le $start) { $end = $start.Add([TimeSpan]::FromSeconds(1)) }
        $chunkWords = @()
        for ($j = $i; $j -le $last; $j++) { $chunkWords += [string]$words[$j] }
        $lines.Add("$idx")
        $lines.Add("$(Format-SrtTime $start) --> $(Format-SrtTime $end)")
        $lines.Add(($chunkWords -join " "))
        $lines.Add("")
        $idx++
    }
    return ,$lines
}

# Fallback: estimate timings by character share when no word events were captured
function New-SrtEstimated([string]$text, [TimeSpan]$totalDuration, [int]$maxWords) {
    $words = @($text -split '\s+' | Where-Object { $_ })
    if ($words.Count -eq 0) { return ,(New-Object System.Collections.Generic.List[string]) }
    $totalChars = 0
    foreach ($w in $words) { $totalChars += $w.Length + 1 }
    $starts = New-Object System.Collections.Generic.List[TimeSpan]
    $acc = 0
    foreach ($w in $words) {
        $starts.Add([TimeSpan]::FromSeconds($totalDuration.TotalSeconds * $acc / $totalChars))
        $acc += $w.Length + 1
    }
    return ,(New-SrtFromWords $words $starts $totalDuration $maxWords)
}

function New-Ssml([string]$text) {
    $esc = [System.Security.SecurityElement]::Escape($text)
    return @"
<speak version="1.0" xmlns="http://www.w3.org/2001/10/synthesis" xml:lang="en-US">
    <voice name="$selectedVoice">
        <prosody pitch="$selectedPitch">$esc</prosody>
    </voice>
</speak>
"@
}

# Splits text into chunks of roughly $max characters at sentence/paragraph boundaries
function Split-TextChunks([string]$text, [int]$max) {
    $sentences = [regex]::Split($text, '(?<=[.!?])\s+|\r?\n\s*\r?\n')
    $chunks = New-Object System.Collections.Generic.List[string]
    $sb = New-Object System.Text.StringBuilder
    foreach ($s in $sentences) {
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        if ($sb.Length -gt 0 -and ($sb.Length + $s.Length + 1) -gt $max) {
            $chunks.Add($sb.ToString().Trim()); [void]$sb.Clear()
        }
        [void]$sb.Append($s.Trim() + " ")
    }
    if ($sb.Length -gt 0) { $chunks.Add($sb.ToString().Trim()) }
    return ,$chunks.ToArray()
}

# Returns the fmt bytes and PCM data bytes of a WAV file
function Read-WavParts([string]$path) {
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $pos = 12; $fmt = $null; $data = $null
    while ($pos + 8 -le $bytes.Length) {
        $id   = [System.Text.Encoding]::ASCII.GetString($bytes, $pos, 4)
        $size = [int64][BitConverter]::ToUInt32($bytes, $pos + 4)
        if ($id -eq "fmt ") {
            $fmt = New-Object byte[] $size
            [Array]::Copy($bytes, $pos + 8, $fmt, 0, $size)
        }
        elseif ($id -eq "data") {
            $len = [Math]::Min($size, $bytes.Length - ($pos + 8))
            $data = New-Object byte[] $len
            [Array]::Copy($bytes, $pos + 8, $data, 0, $len)
            break
        }
        $pos += 8 + $size + ($size % 2)
    }
    return @{ Fmt = $fmt; Data = $data }
}

# Concatenates several WAVs (same format) into one
function Join-WavFiles($files, [string]$out) {
    $list = New-Object System.Collections.Generic.List[byte[]]
    $total = [int64]0; $fmt = $null
    foreach ($f in $files) {
        $p = Read-WavParts $f
        if (-not $fmt) { $fmt = $p.Fmt }
        $list.Add($p.Data); $total += $p.Data.Length
    }
    $fs = [System.IO.File]::Create($out)
    try {
        $bw = New-Object System.IO.BinaryWriter($fs)
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes("RIFF"))
        $bw.Write([uint32](4 + 8 + $fmt.Length + 8 + $total))
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes("WAVE"))
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes("fmt "))
        $bw.Write([uint32]$fmt.Length)
        $bw.Write([byte[]]$fmt)
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes("data"))
        $bw.Write([uint32]$total)
        foreach ($d in $list) { $bw.Write([byte[]]$d) }
        $bw.Flush()
    }
    finally { $fs.Close() }
}

# Splits text into sections at lines that START with one of the keywords (case-insensitive, whole word).
# Each section: Title (the header line, or $null for no chapter) and Text (what gets spoken).
function Split-IntoSections([string]$text, $keywords) {
    $kws = @($keywords | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    $sections = New-Object System.Collections.Generic.List[object]
    if ($kws.Count -eq 0) {
        $sections.Add([PSCustomObject]@{ Title = $null; Text = $text })
        return ,$sections.ToArray()
    }

    $pattern = '^\s*(?:' + (($kws | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')\b'
    $curTitle = $null
    $sb = New-Object System.Text.StringBuilder

    foreach ($line in ($text -split '\r?\n')) {
        if ($line -match $pattern) {
            if ($sb.ToString().Trim().Length -gt 0) {
                # Text before the first header becomes an "Introduction" chapter
                $t = if ($curTitle) { $curTitle } else { "Introduction" }
                $sections.Add([PSCustomObject]@{ Title = $t; Text = $sb.ToString() })
            }
            [void]$sb.Clear()
            $curTitle = $line.Trim()
            $spoken = $curTitle
            if ($spoken -notmatch '[.!?:;]$') { $spoken += "." }   # gives the voice a natural pause after the header
            [void]$sb.AppendLine($spoken)
        }
        else {
            [void]$sb.AppendLine($line)
        }
    }
    if ($sb.ToString().Trim().Length -gt 0) {
        $sections.Add([PSCustomObject]@{ Title = $curTitle; Text = $sb.ToString() })
    }
    return ,$sections.ToArray()
}

function Format-ChapterTime([TimeSpan]$ts) {
    return ("{0:00}:{1:00}:{2:00}" -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
}

# Builds WAV "cue " + "LIST adtl" chunks so editors (Audacity, Reaper, etc.) show chapter markers
function Get-WavChapterBytes($chapters, [byte[]]$fmt) {
    $sampleRate = [double][BitConverter]::ToUInt32($fmt, 4)
    $n = $chapters.Count

    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)

    # cue chunk
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes("cue "))
    $bw.Write([uint32](4 + 24 * $n))
    $bw.Write([uint32]$n)
    for ($i = 0; $i -lt $n; $i++) {
        $off = [uint32][Math]::Round($chapters[$i].Start.TotalSeconds * $sampleRate)
        $bw.Write([uint32]($i + 1))                                   # cue point ID
        $bw.Write($off)                                               # play order position
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes("data"))     # chunk id
        $bw.Write([uint32]0)                                          # chunk start
        $bw.Write([uint32]0)                                          # block start
        $bw.Write($off)                                               # sample offset
    }

    # LIST adtl with one label per cue point
    $lab = New-Object System.IO.MemoryStream
    $lw = New-Object System.IO.BinaryWriter($lab)
    for ($i = 0; $i -lt $n; $i++) {
        $tb = [System.Text.Encoding]::UTF8.GetBytes([string]$chapters[$i].Title + "`0")
        $lw.Write([System.Text.Encoding]::ASCII.GetBytes("labl"))
        $lw.Write([uint32](4 + $tb.Length))
        $lw.Write([uint32]($i + 1))
        $lw.Write($tb)
        if ($tb.Length % 2 -ne 0) { $lw.Write([byte]0) }
    }
    $lw.Flush()
    $labBytes = $lab.ToArray()

    $bw.Write([System.Text.Encoding]::ASCII.GetBytes("LIST"))
    $bw.Write([uint32](4 + $labBytes.Length))
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes("adtl"))
    $bw.Write($labBytes)
    $bw.Flush()
    return ,$ms.ToArray()
}

function New-CaptionedVideo {
    param($WavPath, $SrtPath, $VideoPath, [double]$Duration, $Chapters)

    if (-not $script:FfmpegPath) {
        Write-Host "ffmpeg not available - skipping video." -ForegroundColor Yellow
        return
    }

    $useImage = (-not [string]::IsNullOrWhiteSpace($BackgroundImage)) -and (Test-Path -LiteralPath $BackgroundImage)
    if ((-not [string]::IsNullOrWhiteSpace($BackgroundImage)) -and -not $useImage) {
        Write-Host "Background image not found ('$BackgroundImage'). Using solid color instead." -ForegroundColor Yellow
    }

    $doBurn = $BurnCaptions -and $script:FfmpegHasSubs

    # Work from a temp folder so the subtitles filter never sees awkward Windows paths
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("tts_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    Copy-Item -LiteralPath $SrtPath -Destination (Join-Path $tmp "cap.srt")

    # Chapter metadata (real MP4 chapters, shown in VLC, mpv, Plex, etc.)
    $chapArgs = @()
    if ($Chapters -and $Chapters.Count -gt 0) {
        $meta = New-Object System.Collections.Generic.List[string]
        $meta.Add(";FFMETADATA1")
        for ($i = 0; $i -lt $Chapters.Count; $i++) {
            $startMs = [int64][Math]::Round($Chapters[$i].Start.TotalMilliseconds)
            if (($i + 1) -lt $Chapters.Count) { $endMs = [int64][Math]::Round($Chapters[$i + 1].Start.TotalMilliseconds) }
            else { $endMs = [int64][Math]::Round($Duration * 1000) }
            if ($endMs -le $startMs) { $endMs = $startMs + 1 }
            $safeTitle = ([string]$Chapters[$i].Title) -replace '([=;#\\])', '\$1'
            $meta.Add("[CHAPTER]")
            $meta.Add("TIMEBASE=1/1000")
            $meta.Add("START=$startMs")
            $meta.Add("END=$endMs")
            $meta.Add("title=$safeTitle")
        }
        [System.IO.File]::WriteAllLines((Join-Path $tmp "chap.txt"), [string[]]$meta.ToArray(), (New-Object System.Text.UTF8Encoding($false)))
        $chapArgs = @("-i", "chap.txt", "-map_chapters", "2")
    }

    $vw = $VideoWidth; $vh = $VideoHeight
    $style = "FontSize=$CaptionFontSize,Alignment=2,Outline=2,Shadow=0,MarginV=30,PrimaryColour=&HFFFFFF&"
    $subFilter = "subtitles=cap.srt:force_style='$style'"

    if ($useImage) {
        $vf = "scale=${vw}:${vh}:force_original_aspect_ratio=decrease,pad=${vw}:${vh}:(ow-iw)/2:(oh-ih)/2:color=${BackgroundColor},format=yuv420p"
        $inputArgs = @("-loop", "1", "-framerate", "15", "-i", $BackgroundImage)
    }
    else {
        $vf = "format=yuv420p"
        $inputArgs = @("-f", "lavfi", "-i", "color=c=${BackgroundColor}:s=${vw}x${vh}:r=15")
    }
    if ($doBurn) { $vf = "$vf,$subFilter" }

    $durText = ($Duration + 0.5).ToString("F3", [Globalization.CultureInfo]::InvariantCulture)
    $ffArgs = @("-y", "-loglevel", "error") + $inputArgs + @("-i", $WavPath) + $chapArgs + @(
        "-vf", $vf,
        "-c:v", "libx264", "-tune", "stillimage", "-preset", "veryfast",
        "-c:a", "aac", "-b:a", "192k",
        "-t", $durText,
        $VideoPath
    )

    Write-Host "`nBuilding video with ffmpeg..." -ForegroundColor Cyan
    Push-Location $tmp
    try {
        $prevEAP = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $out = & $script:FfmpegPath @ffArgs 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prevEAP
        if ($code -ne 0) {
            Write-Host "ffmpeg failed:`n$($out | Select-Object -Last 8 | Out-String)" -ForegroundColor Red
        }
        else {
            Write-Host "Saved MP4 video to:`n$VideoPath" -ForegroundColor Green
        }
    }
    finally {
        Pop-Location
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$resolvedDefaultVoiceNum = Resolve-DefaultVoiceIndex $DefaultVoice $voices
$pitchOptions = @("x-low", "low", "medium", "high", "x-high")

# ==============================================================================
# 3. Main configuration & execution loop
# ==============================================================================
$completed = $false
$skipPromptsThisPass = $UseDefaults

while (-not $completed) {
    Write-Host "`nAvailable Voices:" -ForegroundColor Cyan
    for ($i = 0; $i -lt $voices.Count; $i++) {
        Write-Host "[$($i + 1)] $($voices[$i].VoiceInfo.Name)"
    }

    # Select voice
    $voiceSelected = $false
    while (-not $voiceSelected) {
        if ($skipPromptsThisPass) {
            $selection = "$resolvedDefaultVoiceNum"
        }
        else {
            $selection = Read-Host "`nEnter the number of the voice to use (1-$($voices.Count)) [Default = $($resolvedDefaultVoiceNum)]"
            if ([string]::IsNullOrWhiteSpace($selection)) { $selection = "$resolvedDefaultVoiceNum" }
        }

        $parsedNum = 0
        if ([int]::TryParse($selection, [ref]$parsedNum) -and $parsedNum -ge 1 -and $parsedNum -le $voices.Count) {
            $candidateVoice = $voices[$parsedNum - 1].VoiceInfo.Name
            try {
                $synth.SelectVoice($candidateVoice)
                $selectedVoice = $candidateVoice
                $voiceSelected = $true
            }
            catch {
                Write-Host "Could not load '$candidateVoice': $($_.Exception.Message)" -ForegroundColor Red
                Write-Host "Please choose a different voice." -ForegroundColor Yellow
                $skipPromptsThisPass = $false
            }
        }
        else {
            Write-Host "Invalid selection. Enter a whole number between 1 and $($voices.Count)." -ForegroundColor Yellow
            $skipPromptsThisPass = $false
        }
    }

    # Speech speed (-10 to 10)
    while ($true) {
        if ($skipPromptsThisPass) {
            $rateInput = "$DefaultRate"
        }
        else {
            $rateInput = Read-Host "`nEnter speech speed (-10 = slowest, 0 = normal, 10 = fastest) [Default: $($DefaultRate)]"
            if ([string]::IsNullOrWhiteSpace($rateInput)) { $rateInput = "$DefaultRate" }
        }

        $parsedRate = 0
        if ([int]::TryParse($rateInput, [ref]$parsedRate) -and $parsedRate -ge -10 -and $parsedRate -le 10) {
            $synth.Rate = $parsedRate
            break
        }
        Write-Host "Invalid speed. Enter a whole number from -10 to 10." -ForegroundColor Yellow
        $skipPromptsThisPass = $false
    }

    # Speech pitch (1 to 5)
    Write-Host "`nPitch Options: [1] x-low  [2] low  [3] standard  [4] high  [5] x-high" -ForegroundColor Cyan
    while ($true) {
        if ($skipPromptsThisPass) {
            $pitchInput = "$DefaultPitch"
        }
        else {
            $pitchInput = Read-Host "Select pitch (1-5) [Default: $($DefaultPitch)]"
            if ([string]::IsNullOrWhiteSpace($pitchInput)) { $pitchInput = "$DefaultPitch" }
        }

        $parsedPitch = 0
        if ([int]::TryParse($pitchInput, [ref]$parsedPitch) -and $parsedPitch -ge 1 -and $parsedPitch -le 5) {
            $selectedPitch = $pitchOptions[$parsedPitch - 1]
            break
        }
        Write-Host "Invalid pitch. Enter a number from 1 to 5." -ForegroundColor Yellow
        $skipPromptsThisPass = $false
    }

    # Read aloud or Save
    while ($true) {
        if ($skipPromptsThisPass) {
            $action = "$DefaultAction".Trim().ToUpper()
        }
        else {
            $rawAction = Read-Host "`nDo you want to [R]ead aloud or [S]ave to .wav + captions? (R/S) [Default: $($DefaultAction)]"
            if ([string]::IsNullOrWhiteSpace($rawAction)) {
                $action = "$DefaultAction".Trim().ToUpper()
            }
            else {
                $action = $rawAction.Trim().ToUpper()
            }
        }

        if ($action -in @('R', 'S')) {
            break
        }
        Write-Host "Invalid choice. Enter R to Read aloud, S to Save, or press Enter for Save." -ForegroundColor Yellow
        $skipPromptsThisPass = $false
    }

    # Video prompt (only when saving AND ffmpeg is usable)
    $makeVideo = $defaultMakeVideo
    if ($action -eq 'S' -and $script:FfmpegPath -and -not $skipPromptsThisPass) {
        $vDefault = if ($defaultMakeVideo) { "Y" } else { "N" }
        $vIn = Read-Host "Also create an .mp4 video with background + captions? (Y/N) [Default: $vDefault]"
        if (-not [string]::IsNullOrWhiteSpace($vIn)) { $makeVideo = ($vIn.Trim().ToUpper() -eq "Y") }
    }

    # Chapter keywords (only when saving)
    $activeKeywords = $ChapterKeywords
    if ($action -eq 'S' -and -not $skipPromptsThisPass) {
        $kwDefault = if ([string]::IsNullOrWhiteSpace($ChapterKeywords)) { "none" } else { $ChapterKeywords }
        $kIn = Read-Host "Chapter keywords - lines starting with these become chapters (comma-separated, '-' = none) [Default: $kwDefault]"
        if (-not [string]::IsNullOrWhiteSpace($kIn)) {
            if ($kIn.Trim() -eq '-') { $activeKeywords = "" } else { $activeKeywords = $kIn }
        }
    }
    $keywordList = @("$activeKeywords" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })

    # ---- Read aloud mode ----
    if ($action -eq 'R') {
        try {
            Write-Host "`nReading aloud with '$selectedVoice'..." -ForegroundColor Cyan
            $synth.SpeakSsml((New-Ssml $textContent))
            $completed = $true
        }
        catch {
            Write-Host "`nVoice '$selectedVoice' failed: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "Returning to voice selection..." -ForegroundColor Yellow
            $skipPromptsThisPass = $false
        }
        continue
    }

    # ---- Save mode ----
    $directory      = [System.IO.Path]::GetDirectoryName($inputFile)
    $baseName       = [System.IO.Path]::GetFileNameWithoutExtension($inputFile)
    $cleanVoiceName = $selectedVoice -replace '[^a-zA-Z0-9\-]', ''

    $outputWav = Join-Path -Path $directory -ChildPath "${baseName}_${cleanVoiceName}_.wav"
    $outputSrt = Join-Path -Path $directory -ChildPath "${baseName}_${cleanVoiceName}_.srt"
    $outputMp4 = Join-Path -Path $directory -ChildPath "${baseName}_${cleanVoiceName}_.mp4"

    $capture  = $null
    $synthOk  = $false
    $tmpDir   = $null
    $chapters = New-Object System.Collections.Generic.List[object]
    $wavFmt   = $null

    # Step A: synthesis in chunks. A failure here means "try another voice".
    try {
        if ($captureAvailable) {
            $capture = New-Object WordCapture
            $capture.Attach($synth)
        }

        # Split at chapter headers first, then chunk each section, so every chapter starts on a chunk boundary
        $sections = @(Split-IntoSections $textContent $keywordList)
        $chunkItems = New-Object System.Collections.Generic.List[object]
        foreach ($sec in $sections) {
            $sub = @(Split-TextChunks $sec.Text $ChunkMaxChars)
            for ($s = 0; $s -lt $sub.Count; $s++) {
                $chTitle = $null
                if ($s -eq 0) { $chTitle = $sec.Title }
                $chunkItems.Add([PSCustomObject]@{ Text = $sub[$s]; Chapter = $chTitle })
            }
        }
        $chunks = @($chunkItems | ForEach-Object { $_.Text })
        $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("tts_" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tmpDir | Out-Null

        Write-Host "`nGenerating audio with '$selectedVoice' ($($chunks.Count) chunks)..." -ForegroundColor Cyan
        $partFiles = @()
        $offset = [TimeSpan]::Zero

        for ($c = 0; $c -lt $chunks.Count; $c++) {
            $part = Join-Path $tmpDir ("part{0:0000}.wav" -f $c)
            if ($chunkItems[$c].Chapter) {
                $chapters.Add([PSCustomObject]@{ Title = $chunkItems[$c].Chapter; Start = $offset })
                Write-Host "    Chapters: $($chunkItems[$c].Chapter)" -ForegroundColor DarkGray
            }
            Write-Host "  Chunk $($c + 1) of $($chunks.Count)" -ForegroundColor DarkGray
            $before = 0
            if ($capture) { $before = $capture.Words.Count }

            $synth.SetOutputToWaveFile($part)
            $synth.SpeakSsml((New-Ssml $chunks[$c]))
            $synth.SetOutputToDefaultAudioDevice()

            $p = Read-WavParts $part
            if (-not $wavFmt) { $wavFmt = $p.Fmt }
            $partDur = [TimeSpan]::FromSeconds($p.Data.Length / [double][BitConverter]::ToUInt32($p.Fmt, 8))

            # Word times restart at 0 for each chunk, so shift them by the audio so far
            if ($capture) {
                for ($k = $before; $k -lt $capture.Words.Count; $k++) {
                    $capture.Starts[$k] = $capture.Starts[$k].Add($offset)
                }
            }
            $offset = $offset.Add($partDur)
            $partFiles += $part
        }

        Join-WavFiles $partFiles $outputWav
        $synthOk = $true
    }
    catch {
        Write-Host "`nVoice '$selectedVoice' failed during synthesis: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Returning to voice and option selection so you can try another voice..." -ForegroundColor Yellow
        $skipPromptsThisPass = $false
    }
    finally {
        try { $synth.SetOutputToDefaultAudioDevice() } catch {}
        if ($capture) { try { $capture.Detach($synth) } catch {} }
        if ($tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    if (-not $synthOk) {
        if (Test-Path -LiteralPath $outputWav) { Remove-Item -LiteralPath $outputWav -Force -ErrorAction SilentlyContinue }
        continue
    }

    # Audio is good from here on; the WAV is never deleted by later errors.
    $completed = $true
    Write-Host "Saved WAV audio to:`n$outputWav" -ForegroundColor Green

    # Step B: captions
    $durSeconds = 0
    try {
        $durSeconds = Get-WavDuration $outputWav
        if ($durSeconds -le 0) {
            if ($capture -and $capture.Starts.Count -gt 0) { $durSeconds = $capture.Starts[$capture.Starts.Count - 1].TotalSeconds + 2 }
            else { $durSeconds = 10 }
        }
        $totalDuration = [TimeSpan]::FromSeconds($durSeconds)

        if ($capture -and $capture.Words.Count -gt 0) {
            Write-Host "Captured $($capture.Words.Count) word timings." -ForegroundColor DarkGray
            $srtLines = New-SrtFromWords $capture.Words $capture.Starts $totalDuration $CaptionMaxWords
        }
        else {
            Write-Host "No word timing events available; using estimated caption timing." -ForegroundColor Yellow
            $srtLines = New-SrtEstimated $textContent $totalDuration $CaptionMaxWords
        }

        [System.IO.File]::WriteAllLines($outputSrt, [string[]]@($srtLines), (New-Object System.Text.UTF8Encoding($false)))
        Write-Host "Saved SRT captions to:`n$outputSrt" -ForegroundColor Green
    }
    catch {
        Write-Host "`nSRT creation failed: $($_.Exception.Message)" -ForegroundColor Red
        if ($_.ScriptStackTrace) { Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray }
    }

    # Step B2: chapter list (YouTube-style timestamps)
    if ($chapters.Count -gt 0) {
        try {
            $outputChap = Join-Path -Path $directory -ChildPath "${baseName}_${cleanVoiceName}_chapters.txt"
            $chapLines = @()
            foreach ($ch in $chapters) { $chapLines += "$(Format-ChapterTime $ch.Start) $($ch.Title)" }
            [System.IO.File]::WriteAllLines($outputChap, [string[]]$chapLines, (New-Object System.Text.UTF8Encoding($false)))
            Write-Host "Saved $($chapters.Count) chapters to:`n$outputChap" -ForegroundColor Green
        }
        catch {
            Write-Host "`nCould not write chapter list: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    elseif ($keywordList.Count -gt 0) {
        Write-Host "No lines started with: $($keywordList -join ', ') - no chapters created." -ForegroundColor Yellow
    }

    # Step C: embed the script text in the WAV (after duration was measured)
    try {
        $textBytes = [System.Text.Encoding]::UTF8.GetBytes($textContent + "`0")
        if ($textBytes.Length % 2 -ne 0) { $textBytes += [byte]0 }

        $icmtSize = [BitConverter]::GetBytes([uint32]$textBytes.Length)
        $listSize = [BitConverter]::GetBytes([uint32](4 + 8 + $textBytes.Length))

        $fs = [System.IO.File]::Open($outputWav, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite)
        try {
            $null = $fs.Seek(0, [System.IO.SeekOrigin]::End)

            # Chapter markers (cue points + labels)
            if ($chapters.Count -gt 0 -and $wavFmt) {
                $chapBytes = Get-WavChapterBytes $chapters $wavFmt
                $fs.Write($chapBytes, 0, $chapBytes.Length)
            }

            $fs.Write([System.Text.Encoding]::ASCII.GetBytes("LIST"), 0, 4)
            $fs.Write($listSize, 0, 4)
            $fs.Write([System.Text.Encoding]::ASCII.GetBytes("INFO"), 0, 4)
            $fs.Write([System.Text.Encoding]::ASCII.GetBytes("ICMT"), 0, 4)
            $fs.Write($icmtSize, 0, 4)
            $fs.Write($textBytes, 0, $textBytes.Length)

            $newRiffSize = [BitConverter]::GetBytes([uint32]($fs.Length - 8))
            $null = $fs.Seek(4, [System.IO.SeekOrigin]::Begin)
            $fs.Write($newRiffSize, 0, 4)
        }
        finally {
            $fs.Close()
        }
    }
    catch {
        Write-Host "`nCould not embed text metadata in WAV (audio is fine): $($_.Exception.Message)" -ForegroundColor Yellow
    }

    # Step D: video
    if ($makeVideo -and $script:FfmpegPath -and (Test-Path -LiteralPath $outputSrt)) {
        try {
            New-CaptionedVideo -WavPath $outputWav -SrtPath $outputSrt -VideoPath $outputMp4 -Duration $durSeconds -Chapters $chapters
        }
        catch {
            Write-Host "`nVideo creation failed: $($_.Exception.Message)" -ForegroundColor Red
        }
    }
}

$synth.Dispose()
Pause
