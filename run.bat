@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$s=(Get-Content -LiteralPath '%~f0' -Raw -Encoding UTF8) -split '(?m)^#===PS===\s*$',2; iex $s[1]"
pause
exit /b
#===PS===
$baseDir         = (Get-Location).Path
$memoriaPath     = Join-Path $baseDir "memoria.md"
$outLog          = Join-Path $baseDir "server_out.tmp"
$errLog          = Join-Path $baseDir "server_err.tmp"
$memTempPath     = Join-Path $baseDir "memoria_sessao.tmp"
$port            = if ($env:LLM_PORT) { [int]$env:LLM_PORT } else { 18080 }
$ctxSize         = if ($env:LLM_CTX) { [int]$env:LLM_CTX } else { 2048 }
$ctxTrimPct      = 0.80
$maxTurnosJanela = 6
$maxNotasResumo  = 8
$baseUrl         = "http://127.0.0.1:$port"
$inv             = [Globalization.CultureInfo]::InvariantCulture

# Pick the best available llama-server binary (prefers GPU builds if present)
$serverCandidates = @(
    @{ Path = (Join-Path $baseDir "runtime-cuda\llama-server.exe");   Backend = "CUDA" },
    @{ Path = (Join-Path $baseDir "runtime-vulkan\llama-server.exe"); Backend = "Vulkan" },
    @{ Path = (Join-Path $baseDir "runtime-gpu\llama-server.exe");    Backend = "GPU" },
    @{ Path = (Join-Path $baseDir "runtime-cpu\llama-server.exe");    Backend = "CPU" }
)
$serverExe     = $null
$serverBackend = "CPU"
foreach ($cand in $serverCandidates) {
    if (Test-Path -LiteralPath $cand.Path) {
        $serverExe     = $cand.Path
        $serverBackend = $cand.Backend
        break
    }
}

$modelos = @(
    # Standard (censored / aligned)
    @{ File = "lfm3.gguf";                                     Censorship = "censored";   Note = "LFM3 (local)" },
    @{ File = "qwen.gguf";                                     Censorship = "censored";   Note = "Qwen ultra-light (local)" },
    @{ File = "Llama-3.2-1B-Instruct-Q4_K_M.gguf";             Censorship = "censored";   Note = "Llama 3.2 1B" },
    @{ File = "Qwen2.5-1.5B-Instruct-Q4_K_M.gguf";             Censorship = "censored";   Note = "Qwen 2.5 1.5B" },
    @{ File = "SmolLM2-1.7B-Instruct-Q4_K_M.gguf";             Censorship = "censored";   Note = "SmolLM2 1.7B" },
    @{ File = "gemma-3-1b-it-Q4_K_M.gguf";                     Censorship = "censored";   Note = "Gemma 3 1B" },

    # Uncensored (abliterated / Dolphin)
    @{ File = "gemma-3-1b-it-abliterated.q4_k_m.gguf";         Censorship = "uncensored"; Note = "Gemma 3 1B abliterated" },
    @{ File = "Dolphin3.0-Llama3.2-1B-Q4_K_M.gguf";            Censorship = "uncensored"; Note = "Dolphin 3.0 1B" },
    @{ File = "Llama-3.2-1B-Instruct-abliterated.Q4_K_M.gguf"; Censorship = "uncensored"; Note = "Llama 3.2 1B abliterated" },
    @{ File = "Qwen2.5-1.5B-Instruct-abliterated.Q4_K_M.gguf"; Censorship = "uncensored"; Note = "Qwen 2.5 1.5B abliterated" },
    @{ File = "SmolLM2-1.7B-Instruct-abliterated.Q4_K_M.gguf"; Censorship = "uncensored"; Note = "SmolLM2 1.7B abliterated" }
)

if (-not $serverExe) {
    Write-Host "llama-server.exe not found in runtime-cpu, runtime-gpu, runtime-vulkan, or runtime-cuda." -ForegroundColor Red
    exit 1
}

# Detect CPU cores/threads, RAM, and GPU offload support
$physicalCores = [Math]::Max(1, [Environment]::ProcessorCount)
$maxThreads    = [Math]::Max(1, [Environment]::ProcessorCount)
$ramInfoTxt    = ""
$gpuName       = $null
try {
    $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
    if ($cpu -and $cpu.NumberOfCores -gt 0) { $physicalCores = [int]$cpu.NumberOfCores }
    if ($cpu -and $cpu.NumberOfLogicalProcessors -gt 0) { $maxThreads = [int]$cpu.NumberOfLogicalProcessors }
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    if ($os) {
        $freeGB  = ($os.FreePhysicalMemory / 1MB).ToString("0.0", $inv)
        $totalGB = ($os.TotalVisibleMemorySize / 1MB).ToString("0.0", $inv)
        $ramInfoTxt = " | Free RAM: $freeGB/$totalGB GB"
    }
    $gpu = Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($gpu -and $gpu.Name) { $gpuName = $gpu.Name.Trim() }
} catch {}

# Query llama-server for actual GPU compute devices
$hasGpuBackend = $false
$gpuDevices    = @()
try {
    $devOut = & $serverExe --list-devices 2>&1
    foreach ($line in $devOut) {
        $s = [string]$line
        if ($s -match '^\s*\S+:\s+.+' -and $s -notmatch '(?i)available devices|\(none\)') {
            $gpuDevices += $s.Trim()
        }
    }
    if ($gpuDevices.Count -gt 0) { $hasGpuBackend = $true }
} catch {}

[Console]::InputEncoding  = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Net.ServicePointManager]::Expect100Continue = $false

$rxThink = [regex]::new('(?s)</think>\s*(.+)$', [Text.RegularExpressions.RegexOptions]::Compiled)
$rxTempo = [regex]::new('(?i)\b(time|clock|what\s+day|today|current\s+date|date|hora|horas|hor[aá]rio|que\s+dia|hoje|agora)\b', [Text.RegularExpressions.RegexOptions]::Compiled)

function Format-Duration {
    param([TimeSpan]$Ts)
    if ($Ts.TotalHours -ge 1) {
        return ("{0}h {1:D2}m {2:D2}s" -f [int][Math]::Floor($Ts.TotalHours), $Ts.Minutes, $Ts.Seconds)
    }
    if ($Ts.TotalMinutes -ge 1) {
        $totalS = [int][Math]::Round($Ts.TotalSeconds)
        return ("{0}m {1:D2}s" -f [int][Math]::Floor($totalS / 60), ($totalS % 60))
    }
    return ($Ts.TotalSeconds.ToString("0.00", $inv) + " s")
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) {
        return (($Bytes / 1GB).ToString("0.00", $inv) + " GB")
    }
    return ("{0} MB" -f [int][Math]::Floor($Bytes / 1MB))
}

function Read-NewBytes {
    param([string]$Path, [ref]$Position)
    if (-not (Test-Path -LiteralPath $Path)) { return "" }
    $fs = $null
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        if ($fs.Length -le $Position.Value) { return "" }
        [void]$fs.Seek($Position.Value, [IO.SeekOrigin]::Begin)
        $count = [int]($fs.Length - $Position.Value)
        $buf = New-Object byte[] $count
        $read = $fs.Read($buf, 0, $count)
        $Position.Value += $read
        if ($read -gt 0) {
            return [Text.Encoding]::UTF8.GetString($buf, 0, $read)
        }
        return ""
    } catch {
        return ""
    } finally {
        if ($fs) { $fs.Dispose() }
    }
}

function Flush-ServerLogs {
    param([ref]$PosOut, [ref]$PosErr)
    $txtErr = Read-NewBytes -Path $errLog -Position $PosErr
    if ($txtErr) { Write-Host $txtErr -NoNewline -ForegroundColor DarkGray }
    $txtOut = Read-NewBytes -Path $outLog -Position $PosOut
    if ($txtOut) { Write-Host $txtOut -NoNewline -ForegroundColor DarkGray }
}

function Show-MenuGroup {
    param([string]$Title, [string]$TitleColor, [string]$Filter)
    Write-Host ""
    Write-Host ("  -- {0} --" -f $Title) -ForegroundColor $TitleColor
    for ($i = 0; $i -lt $modelos.Count; $i++) {
        $m = $modelos[$i]
        if ($m.Censorship -ne $Filter) { continue }
        $path = Join-Path $baseDir $m.File
        $numTxt = ("[{0,2}]" -f ($i + 1))
        $tagTxt = ("[{0}]" -f $m.Censorship)
        $tagColor = if ($m.Censorship -eq "uncensored") { "Magenta" } else { "Green" }
        $nameCol = $m.File.PadRight(49)

        if (Test-Path -LiteralPath $path) {
            $size = (Format-Size -Bytes (Get-Item -LiteralPath $path).Length).PadLeft(8)
            Write-Host ("  {0} " -f $numTxt) -NoNewline -ForegroundColor Cyan
            Write-Host $nameCol -NoNewline -ForegroundColor White
            Write-Host (" {0}  " -f $size) -NoNewline -ForegroundColor Gray
            Write-Host $tagTxt -NoNewline -ForegroundColor $tagColor
            if ($m.Note) {
                Write-Host ("  ({0})" -f $m.Note) -ForegroundColor DarkGray
            } else {
                Write-Host ""
            }
        } else {
            Write-Host ("  {0} {1} (not found)  {2}" -f $numTxt, $nameCol, $tagTxt) -ForegroundColor DarkGray
        }
    }
}

$gpuStatusTxt = if ($hasGpuBackend) {
    "GPU Ready ($serverBackend)"
} elseif ($gpuName) {
    "CPU only ($gpuName detected; no GPU runtime)"
} else {
    "CPU only"
}

Clear-Host
Write-Host "==================================================================================" -ForegroundColor Cyan
Write-Host "                      LOCAL LLAMA-SERVER  |  MODEL LAUNCHER" -ForegroundColor Cyan
Write-Host ("        CPU: {0} cores / {1} threads  |  Ctx: {2}{3}" -f $physicalCores, $maxThreads, $ctxSize, $ramInfoTxt) -ForegroundColor DarkCyan
Write-Host ("        Backend: {0}" -f $gpuStatusTxt) -ForegroundColor DarkCyan
Write-Host "==================================================================================" -ForegroundColor Cyan

Show-MenuGroup -Title "Standard Models (censored)" -TitleColor "Green" -Filter "censored"
Show-MenuGroup -Title "Uncensored Models (abliterated / Dolphin)" -TitleColor "Magenta" -Filter "uncensored"

Write-Host ""
Write-Host "  [ 0] Exit" -ForegroundColor DarkGray
Write-Host "==================================================================================" -ForegroundColor Cyan

$modelName       = $null
$modelCensorship = $null
$modelPath       = $null

while ($null -eq $modelPath) {
    Write-Host ""
    $choice = Read-Host "Select a model (1-$($modelos.Count), or 0 to exit)"
    if ($null -eq $choice) { exit 0 }
    $choice = $choice.Trim()
    if ($choice -eq "0") { exit 0 }

    $idx = 0
    if ([int]::TryParse($choice, [ref]$idx) -and $idx -ge 1 -and $idx -le $modelos.Count) {
        $sel = $modelos[$idx - 1]
        $candidate = Join-Path $baseDir $sel.File
        if (Test-Path -LiteralPath $candidate) {
            $modelName       = $sel.File
            $modelCensorship = $sel.Censorship
            $modelPath       = $candidate
        } else {
            Write-Host "Model file not found: $($sel.File)" -ForegroundColor Red
        }
    } else {
        Write-Host "Invalid option. Enter a number from 1 to $($modelos.Count), or 0 to exit." -ForegroundColor Yellow
    }
}

# Hardware configuration: default to max available CPU threads, optional GPU offload
$threadsGen   = if ($env:LLM_THREADS) { [Math]::Max(1, [Math]::Min($maxThreads, [int]$env:LLM_THREADS)) } else { $maxThreads }
$threadsBatch = $maxThreads
$gpuLayers    = if ($env:LLM_GPU_LAYERS) { [int]$env:LLM_GPU_LAYERS } else { 0 }

if (-not $env:LLM_THREADS) {
    Write-Host ""
    $tInput = Read-Host ("CPU threads (1-{0}, Enter for max [{0}])" -f $maxThreads)
    if (-not [string]::IsNullOrWhiteSpace($tInput)) {
        $parsed = 0
        if ([int]::TryParse($tInput.Trim(), [ref]$parsed) -and $parsed -ge 1 -and $parsed -le $maxThreads) {
            $threadsGen   = $parsed
            $threadsBatch = $parsed
        } else {
            Write-Host ("Invalid thread count. Using max available: {0}" -f $maxThreads) -ForegroundColor Yellow
            $threadsGen   = $maxThreads
            $threadsBatch = $maxThreads
        }
    }
}

if (-not $env:LLM_GPU_LAYERS) {
    if ($hasGpuBackend) {
        Write-Host ("GPU backend detected ({0}): {1}" -f $serverBackend, ($gpuDevices -join ", ")) -ForegroundColor Green
        $gInput = Read-Host "Use GPU acceleration? (Y/n, Enter = Yes)"
        if ([string]::IsNullOrWhiteSpace($gInput) -or $gInput.Trim() -match '^(?i)y') {
            $gpuLayers = 99
        }
    } elseif ($gpuName) {
        Write-Host ("Note: {0} detected, but current runtime ({1}) has no GPU offload backend. Running on CPU." -f $gpuName, (Split-Path $serverExe -Leaf)) -ForegroundColor DarkGray
    }
}

$mem = if (Test-Path -LiteralPath $memoriaPath) {
    (Get-Content -LiteralPath $memoriaPath -Raw -Encoding UTF8).Trim()
} else {
    "Respond clearly, objectively, and concisely. Do not output internal reasoning."
}

$todayStr = (Get-Date).ToString("dddd, yyyy-MM-dd", $inv)
$sysBase  = "$mem`nToday's date: $todayStr."

$pinnedNotes   = [System.Collections.Generic.List[string]]::new()
$olderSummary  = [System.Collections.Generic.List[string]]::new()
$fullHistory   = [System.Collections.Generic.List[object]]::new()

function Build-SysMsg {
    $sb = [Text.StringBuilder]::new($sysBase)
    if ($pinnedNotes.Count -gt 0) {
        [void]$sb.Append("`n`n# Temporary session memory")
        foreach ($n in $pinnedNotes) { [void]$sb.Append("`n- $n") }
    }
    return $sb.ToString()
}

function Save-MemTemp {
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("# Temporary session memory (started " + (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") + ")")
    if ($pinnedNotes.Count -gt 0) {
        $lines.Add("")
        $lines.Add("## Pinned notes (/mem)")
        foreach ($n in $pinnedNotes) { $lines.Add("- $n") }
    }
    if ($olderSummary.Count -gt 0) {
        $lines.Add("")
        $lines.Add("## Compacted earlier turns")
        foreach ($r in $olderSummary) { $lines.Add("- $r") }
    }
    [IO.File]::WriteAllLines($memTempPath, $lines, [Text.UTF8Encoding]::new($false))
}

function Truncate-Text {
    param([string]$Text, [int]$MaxLen = 90)
    $t = ($Text -replace '\s+', ' ').Trim()
    if ($t.Length -gt $MaxLen) { return $t.Substring(0, $MaxLen - 3) + "..." }
    return $t
}

Remove-Item -LiteralPath $outLog, $errLog, $memTempPath -Force -ErrorAction SilentlyContinue

$sessionStart  = Get-Date
$sessionSw     = [Diagnostics.Stopwatch]::StartNew()
$loadSw        = [Diagnostics.Stopwatch]::StartNew()
$totalTurns    = 0
$totalGen      = 0
$totalPromptNw = 0
$lastCtx       = 0
$proc          = $null
$wc            = $null

$modeTxt = if ($gpuLayers -gt 0) { "GPU (ngl=$gpuLayers)" } else { "CPU ($threadsGen gen / $threadsBatch batch threads)" }

Write-Host ""
Write-Host ("=== Session started: {0} | Model: {1} [{2}] ===" -f $sessionStart.ToString("yyyy-MM-dd HH:mm:ss"), $modelName, $modelCensorship) -ForegroundColor Cyan
Write-Host ("Starting llama-server ({0} | ctx: {1})..." -f $modeTxt, $ctxSize) -ForegroundColor Yellow

$srvArgs = @(
    "-m", "`"$modelPath`"",
    "-c", "$ctxSize",
    "-t", "$threadsGen",
    "-tb", "$threadsBatch",
    "-ngl", "$gpuLayers",
    "-np", "1",
    "--no-ui",
    "--no-warmup",
    "--reasoning", "off",
    "--no-reasoning-preserve",
    "--host", "127.0.0.1",
    "--port", "$port"
)

try {
    $proc = Start-Process -FilePath $serverExe -ArgumentList $srvArgs -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog -PassThru

    $posOut = 0L
    $posErr = 0L
    $ready  = $false

    $wc = [Net.WebClient]::new()
    $wc.Encoding = [Text.Encoding]::UTF8

    for ($i = 0; $i -lt 200; $i++) {
        Flush-ServerLogs -PosOut ([ref]$posOut) -PosErr ([ref]$posErr)

        if ($proc.HasExited) { break }
        try {
            $healthJson = $wc.DownloadString("$baseUrl/health")
            if ($healthJson -match '"status"\s*:\s*"ok"') { $ready = $true; break }
        } catch {}
        Start-Sleep -Milliseconds 150
    }

    Start-Sleep -Milliseconds 100
    Flush-ServerLogs -PosOut ([ref]$posOut) -PosErr ([ref]$posErr)

    $loadSw.Stop()
    $loadEnd = Get-Date

    if (-not $ready) {
        Write-Host ""
        Write-Host "Failed to start llama-server." -ForegroundColor Red
        if ($posErr -eq 0 -and (Test-Path -LiteralPath $errLog)) {
            Get-Content -LiteralPath $errLog -Tail 15 -Encoding UTF8
        }
        exit 1
    }

    $wc.Headers["Content-Type"] = "application/json; charset=utf-8"

    $messages = [System.Collections.Generic.List[object]]::new()
    $messages.Add(@{ role = "system"; content = (Build-SysMsg) })
    Save-MemTemp

    Write-Host ""
    Write-Host ("[ Load   | Start: {0} | End: {1} | Took: {2} ]" -f $sessionStart.ToString("HH:mm:ss"), $loadEnd.ToString("HH:mm:ss"), (Format-Duration -Ts $loadSw.Elapsed)) -ForegroundColor Cyan
    Write-Host ("Temporary memory active (auto-compact at {0}% ctx | file: memoria_sessao.tmp)" -f [int]($ctxTrimPct * 100)) -ForegroundColor DarkCyan
    Write-Host "Ready! (Commands: /mem | /clear | /exit)" -ForegroundColor Cyan

    while ($true) {
        Write-Host ""
        $userInput = Read-Host "You"
        if ($null -eq $userInput -or $userInput -in @("/exit", "/quit", "/sair")) { break }
        if ($userInput -eq "/clear") {
            $fullHistory.Clear()
            $pinnedNotes.Clear()
            $olderSummary.Clear()
            $messages.Clear()
            $messages.Add(@{ role = "system"; content = (Build-SysMsg) })
            Save-MemTemp
            $lastCtx = 0
            Write-Host "Conversation history and temporary memory cleared." -ForegroundColor Yellow
            continue
        }
        if ($userInput -eq "/mem") {
            Write-Host "--- Temporary session memory ---" -ForegroundColor Cyan
            if ($pinnedNotes.Count -eq 0 -and $olderSummary.Count -eq 0) {
                Write-Host "(empty) Use: /mem <fact to remember>" -ForegroundColor DarkGray
            } else {
                foreach ($n in $pinnedNotes) { Write-Host ("  [note] $n") -ForegroundColor White }
                foreach ($r in $olderSummary) { Write-Host ("  [ctx]  $r") -ForegroundColor DarkGray }
            }
            Write-Host ("  Active window: {0}/{1} turns | Total history: {2} turns" -f [int](($messages.Count - 1) / 2), $maxTurnosJanela, [int]($fullHistory.Count / 2)) -ForegroundColor DarkCyan
            continue
        }
        if ($userInput -match '^/mem\s+(.+)$') {
            $note = $Matches[1].Trim()
            if ($note) {
                $pinnedNotes.Add($note)
                $messages[0] = @{ role = "system"; content = (Build-SysMsg) }
                Save-MemTemp
                Write-Host ("Saved to temporary memory: $note") -ForegroundColor Yellow
            }
            continue
        }
        if ([string]::IsNullOrWhiteSpace($userInput)) { continue }

        $messages.Add(@{ role = "user"; content = $userInput })

        $payloadMsgs = $messages
        if ($rxTempo.IsMatch($userInput)) {
            $nowStr = (Get-Date).ToString("dddd, yyyy-MM-dd HH:mm:ss", $inv)
            $payloadMsgs = [System.Collections.Generic.List[object]]::new($messages)
            $payloadMsgs[$payloadMsgs.Count - 1] = @{ role = "user"; content = "$userInput (current local date/time: $nowStr)" }
        }

        $body = @{
            messages          = $payloadMsgs
            temperature       = 0.6
            top_p             = 0.9
            min_p             = 0.05
            repeat_penalty    = 1.15
            repeat_last_n     = 128
            presence_penalty  = 0.2
            frequency_penalty = 0.2
            cache_prompt      = $true
            stream            = $false
        } | ConvertTo-Json -Depth 10 -Compress

        $respStart = Get-Date
        $respSw    = [Diagnostics.Stopwatch]::StartNew()
        Write-Host ("Generating... (start: {0})" -f $respStart.ToString("HH:mm:ss")) -ForegroundColor DarkGray

        try {
            $jsonResp = $wc.UploadString("$baseUrl/v1/chat/completions", "POST", $body)
            $respSw.Stop()
            $respEnd = Get-Date

            $resp = $jsonResp | ConvertFrom-Json
            $text = [string]$resp.choices[0].message.content
            $mThink = $rxThink.Match($text)
            if ($mThink.Success) { $text = $mThink.Groups[1].Value.Trim() }
            $text = $text.Trim()

            $pTokens = if ($null -ne $resp.usage -and $null -ne $resp.usage.prompt_tokens) { [int]$resp.usage.prompt_tokens } else { 0 }
            $cTokens = if ($null -ne $resp.usage -and $null -ne $resp.usage.completion_tokens) { [int]$resp.usage.completion_tokens } else { 0 }
            $tTokens = if ($null -ne $resp.usage -and $null -ne $resp.usage.total_tokens) { [int]$resp.usage.total_tokens } else { $pTokens + $cTokens }

            $cacheN  = $null
            $promptN = $null
            $pSpeed  = $null
            $gSpeed  = $null

            if ($null -ne $resp.timings) {
                if ($null -ne $resp.timings.cache_n) { $cacheN = [int]$resp.timings.cache_n }
                if ($null -ne $resp.timings.prompt_n) { $promptN = [int]$resp.timings.prompt_n }
                if ($null -ne $resp.timings.predicted_n -and $cTokens -eq 0) { $cTokens = [int]$resp.timings.predicted_n }
                if ($null -ne $resp.timings.prompt_per_second) { $pSpeed = [double]$resp.timings.prompt_per_second }
                if ($null -ne $resp.timings.predicted_per_second) { $gSpeed = [double]$resp.timings.predicted_per_second }
                if ($pTokens -eq 0 -and ($null -ne $cacheN -or $null -ne $promptN)) {
                    $pTokens = [int]$cacheN + [int]$promptN
                }
                if ($tTokens -eq 0) { $tTokens = $pTokens + $cTokens }
            }

            if ($null -eq $gSpeed -and $cTokens -gt 0 -and $respSw.Elapsed.TotalSeconds -gt 0) {
                $gSpeed = $cTokens / $respSw.Elapsed.TotalSeconds
            }

            $totalTurns++
            $totalGen += $cTokens
            $newThisTurn = if ($null -ne $promptN) { $promptN } else { $pTokens }
            $totalPromptNw += $newThisTurn
            $lastCtx = $tTokens

            $pSpeedTxt = if ($null -ne $pSpeed) { $pSpeed.ToString("0.0", $inv) + " t/s" } else { "n/a" }
            $gSpeedTxt = if ($null -ne $gSpeed) { $gSpeed.ToString("0.0", $inv) + " t/s" } else { "n/a" }
            $promptDet = if ($null -ne $cacheN -and $null -ne $promptN) { " (cache: $cacheN, new: $promptN)" } else { "" }

            Write-Host ("AI [{0}]: " -f $respEnd.ToString("HH:mm:ss")) -ForegroundColor Green -NoNewline
            Write-Host $text
            Write-Host ("[ Time   | Start: {0} | End: {1} | Took: {2} ]" -f $respStart.ToString("HH:mm:ss"), $respEnd.ToString("HH:mm:ss"), (Format-Duration -Ts $respSw.Elapsed)) -ForegroundColor DarkCyan
            Write-Host ("[ Tokens | Prompt: {0}{1} | Reply: {2} | Ctx: {3}/{4} ]" -f $pTokens, $promptDet, $cTokens, $tTokens, $ctxSize) -ForegroundColor DarkCyan
            Write-Host ("[ Speed  | Prompt: {0} | Gen: {1} ]" -f $pSpeedTxt, $gSpeedTxt) -ForegroundColor DarkCyan

            $messages.Add(@{ role = "assistant"; content = $text })
            $fullHistory.Add(@{ role = "user"; content = $userInput })
            $fullHistory.Add(@{ role = "assistant"; content = $text })

            $ctxLimit = [int]($ctxSize * $ctxTrimPct)
            $maxWindowMsgs = $maxTurnosJanela * 2
            if ($tTokens -ge $ctxLimit -and ($messages.Count - 1) -gt $maxWindowMsgs) {
                $compacted = 0
                while (($messages.Count - 1) -gt $maxWindowMsgs) {
                    $uOld = [string]$messages[1].content
                    $aOld = [string]$messages[2].content
                    $messages.RemoveAt(1)
                    $messages.RemoveAt(1)
                    $olderSummary.Add(("U: {0} | AI: {1}" -f (Truncate-Text $uOld 60), (Truncate-Text $aOld 60)))
                    $compacted++
                }
                while ($olderSummary.Count -gt $maxNotasResumo) { $olderSummary.RemoveAt(0) }
                Save-MemTemp
                Write-Host ("[ Memory | Compacted {0} older turn(s) into memoria_sessao.tmp to preserve KV cache ]" -f $compacted) -ForegroundColor DarkGray
            }
        } catch {
            $respSw.Stop()
            $errMsg = $_.Exception.Message
            if ($_.Exception.InnerException -and $_.Exception.InnerException.Response) {
                try {
                    $sr = [IO.StreamReader]::new($_.Exception.InnerException.Response.GetResponseStream(), [Text.Encoding]::UTF8)
                    $det = $sr.ReadToEnd()
                    $sr.Dispose()
                    if ($det) { $errMsg = "$errMsg | $det" }
                } catch {}
            }
            Write-Host "Error: $errMsg" -ForegroundColor Red
            Write-Host "If the $ctxSize-token context is full, type /clear." -ForegroundColor Yellow
            if ($messages.Count -gt 1) {
                $messages.RemoveAt($messages.Count - 1)
            }
        }
    }
} finally {
    if ($wc) { $wc.Dispose() }
    if ($proc -and -not $proc.HasExited) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        [void]$proc.WaitForExit(2000)
    }
    Remove-Item -LiteralPath $outLog, $errLog, $memTempPath -Force -ErrorAction SilentlyContinue

    $sessionSw.Stop()
    $sessionEnd = Get-Date
    Write-Host ""
    Write-Host "=== Session Summary ===" -ForegroundColor Cyan
    Write-Host ("Model:    {0} [{1}]" -f $modelName, $modelCensorship) -ForegroundColor Gray
    Write-Host ("Mode:     {0}" -f $modeTxt) -ForegroundColor Gray
    Write-Host ("Start:    {0}" -f $sessionStart.ToString("yyyy-MM-dd HH:mm:ss")) -ForegroundColor Gray
    Write-Host ("End:      {0}" -f $sessionEnd.ToString("yyyy-MM-dd HH:mm:ss")) -ForegroundColor Gray
    Write-Host ("Duration: {0}" -f (Format-Duration -Ts $sessionSw.Elapsed)) -ForegroundColor Gray
    Write-Host ("Turns:    {0} | New prompt tokens: {1} | Generated tokens: {2} | Last ctx: {3}/{4}" -f $totalTurns, $totalPromptNw, $totalGen, $lastCtx, $ctxSize) -ForegroundColor Gray
}
