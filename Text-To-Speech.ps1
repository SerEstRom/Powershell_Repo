# ==============================================================================
# USER CONFIGURATION (Edit defaults here)
# ==============================================================================
[bool]$UseDefaults  = $false  # $true = bypass prompts and use defaults below; $false = prompt (Enter accepts defaults)
$DefaultVoice       = 1       # Index (1-based) or exact/partial voice name
[int]$DefaultRate   = 0       # Speech speed: -10 (slowest) to 10 (fastest)
[int]$DefaultPitch  = 3       # Pitch option [3]: "x-low" [1], "low" [2], "medium" [3], "high" [4], "x-high" [5]
$DefaultAction      = "S"     # "S" = Save .wav + .srt (default), "R" = Read aloud
# ==============================================================================

Add-Type -AssemblyName System.Speech
Add-Type -AssemblyName System.Windows.Forms

# 1. Select the .txt file
$fileDialog = New-Object System.Windows.Forms.OpenFileDialog
$fileDialog.Title = "Select a Text File for Text-to-Speech"
$fileDialog.Filter = "Text Files (*.txt)|*.txt|All Files (*.*)|*.*"

if ($fileDialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) {
    Write-Host "No file selected. Exiting..." -ForegroundColor Yellow
    exit
}

$inputFile = $fileDialog.FileName
$textContent = Get-Content -Path $inputFile -Raw

if ([string]::IsNullOrWhiteSpace($textContent)) {
    Write-Host "The selected file is empty. Exiting..." -ForegroundColor Red
    exit
}

# 2. Initialize SpeechSynthesizer & list enabled voices
$synth = New-Object System.Speech.Synthesis.SpeechSynthesizer
$voices = @($synth.GetInstalledVoices() | Where-Object { $_.Enabled })

if ($voices.Count -eq 0) {
    Write-Host "No enabled voices found. Exiting..." -ForegroundColor Red
    $synth.Dispose()
    exit
}

function Format-SrtTime([TimeSpan]$ts) {
    return "{0:00}:{1:00}:{2:00},{3:000}" -f $ts.Hours, $ts.Minutes, $ts.Seconds, $ts.Milliseconds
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

$resolvedDefaultVoiceNum = Resolve-DefaultVoiceIndex $DefaultVoice $voices
$pitchOptions = @("x-low", "low", "medium", "high", "x-high")

# 3. Main configuration & execution loop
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

    $escapedText = [System.Security.SecurityElement]::Escape($textContent)
    $ssml = @"
<speak version="1.0" xmlns="http://www.w3.org/2001/10/synthesis" xml:lang="en-US">
    <voice name="$selectedVoice">
        <prosody pitch="$selectedPitch">$escapedText</prosody>
    </voice>
</speak>
"@

    $eventSub = $null
    $outputWav = $null

    try {
        if ($action -eq 'R') {
            Write-Host "`nReading aloud with '$selectedVoice'..." -ForegroundColor Cyan
            $synth.SpeakSsml($ssml)
            $completed = $true
        }
        elseif ($action -eq 'S') {
            $directory      = [System.IO.Path]::GetDirectoryName($inputFile)
            $baseName       = [System.IO.Path]::GetFileNameWithoutExtension($inputFile)
            $cleanVoiceName = $selectedVoice -replace '[^a-zA-Z0-9\-]', ''

            $outputWav = Join-Path -Path $directory -ChildPath "${baseName}_${cleanVoiceName}_.wav"
            $outputSrt = Join-Path -Path $directory -ChildPath "${baseName}_${cleanVoiceName}_.srt"

            $wordEvents = [System.Collections.Generic.List[PSCustomObject]]::new()
            $eventSub = Register-ObjectEvent -InputObject $synth -EventName SpeakProgress -Action {
                $Event.MessageData.Add([PSCustomObject]@{
                    Word  = $EventArgs.Text
                    Start = $EventArgs.AudioPosition
                })
            } -MessageData $wordEvents

            Write-Host "`nGenerating audio and synced captions with '$selectedVoice'..." -ForegroundColor Cyan
            $synth.SetOutputToWaveFile($outputWav)
            $synth.SpeakSsml($ssml)
            $synth.SetOutputToDefaultAudioDevice()

            $srtLines = [System.Collections.Generic.List[string]]::new()
            $wordsPerLine = 10
            $captionIndex = 1

            for ($i = 0; $i -lt $wordEvents.Count; $i += $wordsPerLine) {
                $chunk = $wordEvents[$i..([Math]::Min($i + $wordsPerLine - 1, $wordEvents.Count - 1))]
                $startTime = $chunk[0].Start

                if (($i + $wordsPerLine) -lt $wordEvents.Count) {
                    $endTime = $wordEvents[$i + $wordsPerLine].Start
                }
                else {
                    $endTime = $startTime.Add([TimeSpan]::FromSeconds(3))
                }

                $lineText = ($chunk.Word) -join " "
                $srtLines.Add("$captionIndex")
                $srtLines.Add("$(Format-SrtTime $startTime) --> $(Format-SrtTime $endTime)")
                $srtLines.Add($lineText)
                $srtLines.Add("")
                $captionIndex++
            }

            [System.IO.File]::WriteAllLines($outputSrt, $srtLines, [System.Text.Encoding]::UTF8)

            # Embed the full script into the WAV file's internal RIFF INFO comment metadata
            $textBytes = [System.Text.Encoding]::UTF8.GetBytes($textContent + "`0")
            if ($textBytes.Length % 2 -ne 0) { $textBytes += 0 }

            $icmtSize = [BitConverter]::GetBytes([uint32]$textBytes.Length)
            $listSize = [BitConverter]::GetBytes([uint32](4 + 8 + $textBytes.Length))

            $fs = [System.IO.File]::Open($outputWav, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite)
            try {
                $fs.Seek(0, [System.IO.SeekOrigin]::End) | Out-Null
                $fs.Write([System.Text.Encoding]::ASCII.GetBytes("LIST"), 0, 4)
                $fs.Write($listSize, 0, 4)
                $fs.Write([System.Text.Encoding]::ASCII.GetBytes("INFO"), 0, 4)
                $fs.Write([System.Text.Encoding]::ASCII.GetBytes("ICMT"), 0, 4)
                $fs.Write($icmtSize, 0, 4)
                $fs.Write($textBytes, 0, $textBytes.Length)

                $newRiffSize = [BitConverter]::GetBytes([uint32]($fs.Length - 8))
                $fs.Seek(4, [System.IO.SeekOrigin]::Begin) | Out-Null
                $fs.Write($newRiffSize, 0, 4)
            }
            finally {
                $fs.Close()
            }

            Write-Host "Saved WAV audio to:`n$outputWav" -ForegroundColor Green
            Write-Host "Saved SRT captions to:`n$outputSrt" -ForegroundColor Green
            $completed = $true
        }
    }
    catch {
        try { $synth.SetOutputToDefaultAudioDevice() } catch {}

        if ($outputWav -and (Test-Path $outputWav)) {
            Remove-Item -Path $outputWav -Force -ErrorAction SilentlyContinue
        }

        Write-Host "`nVoice '$selectedVoice' failed during synthesis: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Returning to voice and option selection so you can try another voice..." -ForegroundColor Yellow
        $skipPromptsThisPass = $false
    }
    finally {
        if ($eventSub) {
            Unregister-Event -SourceIdentifier $eventSub.Name -ErrorAction SilentlyContinue
            Remove-Job -Id $eventSub.Id -Force -ErrorAction SilentlyContinue
        }
    }
}

$synth.Dispose()
