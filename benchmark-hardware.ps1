param(
    [string]$Model,
    [int]$Ctx = 2048,
    [int]$Port = 18095,
    [int]$MaxTokens = 0,
    [int]$MaxSeconds = 0,
    [switch]$NoSave
)

$benchSw     = [Diagnostics.Stopwatch]::StartNew()
$baseDir     = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$inv         = [Globalization.CultureInfo]::InvariantCulture
$profilePath = Join-Path $baseDir "hardware_profile.json"

function Test-PortInUse {
    param([int]$CheckPort)
    $client = $null
    try {
        $client = [Net.Sockets.TcpClient]::new()
        $ar = $client.BeginConnect("127.0.0.1", $CheckPort, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(100)) {
            $client.EndConnect($ar)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        if ($client) { $client.Dispose() }
    }
}

function Find-FreePort {
    param([int]$StartPort)
    for ($p = $StartPort; $p -lt ($StartPort + 25); $p++) {
        if (-not (Test-PortInUse -CheckPort $p)) { return $p }
    }
    throw "No free port found in range $StartPort-$($StartPort + 24)."
}

function Get-ServerGpuDevices {
    param([string]$ExePath)
    $found = @()
    if (-not (Test-Path -LiteralPath $ExePath)) { return $found }
    try {
        $out = & $ExePath --list-devices 2>&1
        $inDevices = $false
        foreach ($line in $out) {
            $s = [string]$line
            if ($s -match '(?i)available devices:') { $inDevices = $true; continue }
            if ($inDevices) {
                if ([string]::IsNullOrWhiteSpace($s)) { continue }
                if ($s -notmatch '^\s+') { break }
                if ($s -match '(?i)^\s+(CUDA|ROCm|Vulkan|Metal|SYCL|OpenCL|HIP|RPC|KOMPUTE)\d*:\s+.+' -and $s -notmatch '(?i)\(none\)') {
                    $found += $s.Trim()
                }
            }
        }
    } catch {}
    return $found
}

# Detect CPU, RAM, and GPU (with integrated vs discrete classification)
$cpuName        = "Unknown CPU"
$physicalCores  = [Math]::Max(1, [Environment]::ProcessorCount)
$logicalThreads = [Math]::Max(1, [Environment]::ProcessorCount)
$totalRamGB     = 0.0
$freeRamGB      = 0.0
$gpuName        = "None detected"
$gpuType        = "none"
$powerSource    = "AC / Desktop"

try {
    $bat = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($bat) {
        $powerSource = if ($bat.BatteryStatus -eq 1) { "Battery" } else { "AC" }
    }
    $cpuObj = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
    if ($cpuObj) {
        if ($cpuObj.Name) { $cpuName = $cpuObj.Name.Trim() }
        if ($cpuObj.NumberOfCores -gt 0) { $physicalCores = [int]$cpuObj.NumberOfCores }
        if ($cpuObj.NumberOfLogicalProcessors -gt 0) { $logicalThreads = [int]$cpuObj.NumberOfLogicalProcessors }
    }
    $osObj = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    if ($osObj) {
        $totalRamGB = [Math]::Round($osObj.TotalVisibleMemorySize / 1MB, 1)
        $freeRamGB  = [Math]::Round($osObj.FreePhysicalMemory / 1MB, 1)
    }
    $gpus = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.Name })
    if ($gpus.Count -gt 0) {
        $discrete = $gpus | Where-Object { $_.Name -match '(?i)NVIDIA|Radeon\s+RX|Intel.*Arc' } | Select-Object -First 1
        $chosen   = if ($discrete) { $discrete } else { $gpus[0] }
        $gpuName  = $chosen.Name.Trim()
        if ($chosen.Name -match '(?i)NVIDIA|Radeon\s+RX|Intel.*Arc') {
            $gpuType = "discrete"
        } elseif ($chosen.Name -match '(?i)Intel.*(Iris|UHD|HD\s+Graphics)|Radeon\(TM\)\s+Graphics|Vega\s+\d+|AMD\s+Radeon\s+Graphics') {
            $gpuType = "integrated"
        } else {
            $gpuType = "integrated"
        }
    }
} catch {}

if (Get-Command vulkaninfo.exe -ErrorAction SilentlyContinue) {
    try {
        $vkSum = (& vulkaninfo.exe --summary 2>&1) -join "`n"
        if ($vkSum -match 'PHYSICAL_DEVICE_TYPE_DISCRETE_GPU') {
            $gpuType = "discrete"
        } elseif ($vkSum -match 'PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU') {
            $gpuType = "integrated"
        }
    } catch {}
}

# Locate CPU and GPU runtimes
$cpuExe = Join-Path $baseDir "runtime-cpu\llama-server.exe"
$hasCpuRuntime = Test-Path -LiteralPath $cpuExe

$gpuCandidates = @(
    @{ Path = (Join-Path $baseDir "runtime-cuda\llama-server.exe");   Backend = "CUDA" },
    @{ Path = (Join-Path $baseDir "runtime-vulkan\llama-server.exe"); Backend = "Vulkan" },
    @{ Path = (Join-Path $baseDir "runtime-gpu\llama-server.exe");    Backend = "GPU" }
)
$gpuExe        = $null
$gpuBackend    = $null
$gpuDeviceList = @()
foreach ($c in $gpuCandidates) {
    if (Test-Path -LiteralPath $c.Path) {
        $devs = Get-ServerGpuDevices -ExePath $c.Path
        if ($devs.Count -gt 0) {
            $gpuExe        = $c.Path
            $gpuBackend    = $c.Backend
            $gpuDeviceList = $devs
            break
        }
    }
}

if (-not $hasCpuRuntime -and -not $gpuExe) {
    Write-Host "No llama-server.exe runtime found. Run .\download-runtime.ps1 first." -ForegroundColor Red
    exit 1
}

# Select benchmark model
$modelFile = $null
if (-not [string]::IsNullOrWhiteSpace($Model)) {
    $exact = Join-Path $baseDir $Model
    if (Test-Path -LiteralPath $exact) {
        $modelFile = Get-Item -LiteralPath $exact
    } else {
        $modelFile = Get-ChildItem -LiteralPath $baseDir -Filter "*.gguf" -File | Where-Object { $_.Name -ilike "*$Model*" } | Select-Object -First 1
    }
    if (-not $modelFile) {
        Write-Host "Model not found matching: $Model" -ForegroundColor Red
        exit 1
    }
} else {
    $preferred = Join-Path $baseDir "Qwen2.5-1.5B-Instruct-Q4_K_M.gguf"
    if (Test-Path -LiteralPath $preferred) {
        $modelFile = Get-Item -LiteralPath $preferred
    } else {
        $allModels = Get-ChildItem -LiteralPath $baseDir -Filter "*.gguf" -File | Sort-Object Length
        $modelFile = $allModels | Where-Object { $_.Length -ge 500MB } | Select-Object -First 1
        if (-not $modelFile) { $modelFile = $allModels | Select-Object -First 1 }
    }
    if (-not $modelFile) {
        Write-Host "No .gguf models found in $baseDir. Run .\download-models.ps1 first." -ForegroundColor Red
        exit 1
    }
}

if ($MaxTokens -le 0) {
    $MaxTokens = if ($powerSource -eq "Battery") { 32 } else { 64 }
}
if ($MaxSeconds -le 0) {
    $MaxSeconds = if ($powerSource -eq "Battery") { 30 } else { 60 }
}

$modelSizeMB = [Math]::Round($modelFile.Length / 1MB, 1)

Write-Host "===========================================================================================" -ForegroundColor Cyan
Write-Host "                LOCAL-LLM  |  HARDWARE BENCHMARK (CPU vs HYBRID vs GPU)" -ForegroundColor Cyan
Write-Host "===========================================================================================" -ForegroundColor Cyan
Write-Host ("  CPU:     {0} ({1} cores / {2} threads)" -f $cpuName, $physicalCores, $logicalThreads) -ForegroundColor Gray
Write-Host ("  Power:   {0}  |  Budget: {1}s max  |  MaxTokens: {2}" -f $powerSource, $MaxSeconds, $MaxTokens) -ForegroundColor Gray
Write-Host ("  RAM:     {0} GB free / {1} GB total" -f $freeRamGB.ToString("0.0", $inv), $totalRamGB.ToString("0.0", $inv)) -ForegroundColor Gray
Write-Host ("  GPU:     {0} ({1})" -f $gpuName, $gpuType) -ForegroundColor Gray
Write-Host ("  Model:   {0} ({1} MB)  |  Ctx: {2}  |  MaxTokens: {3}" -f $modelFile.Name, $modelSizeMB.ToString("0.0", $inv), $Ctx, $MaxTokens) -ForegroundColor Gray
Write-Host ("  Threads: auto ({0} gen / {1} batch)" -f $physicalCores, $logicalThreads) -ForegroundColor Gray
if ($gpuExe) {
    Write-Host ("  GPU RT:  {0} ({1})" -f $gpuBackend, ($gpuDeviceList -join "; ")) -ForegroundColor Green
} else {
    Write-Host "  GPU RT:  not installed (run .\download-runtime.ps1 to enable GPU testing)" -ForegroundColor Yellow
}
Write-Host "===========================================================================================" -ForegroundColor Cyan
Write-Host ""

$benchPrompt = "Explain clearly in a concise paragraph the main trade-offs between running a small quantized language model on CPU versus an integrated GPU inside a thin-and-light laptop. Cover memory bandwidth, shared system RAM, thermal throttling, battery consumption, and why testing both modes matters in practice."

function Run-BenchCase {
    param(
        [string]$ModeKey,
        [string]$ModeLabel,
        [string]$ExePath,
        [string]$BackendName,
        [int]$Ngl,
        [int]$ThreadsGen = $physicalCores,
        [int]$ThreadsBatch = $logicalThreads
    )
    $p = Find-FreePort -StartPort $Port
    $outTmp = Join-Path $baseDir "bench_out_$p.tmp"
    $errTmp = Join-Path $baseDir "bench_err_$p.tmp"
    Remove-Item -LiteralPath $outTmp, $errTmp -Force -ErrorAction SilentlyContinue

    Write-Host ("  Testing {0,-18} [{1,-6} ngl={2,2} t={3}/{4}] ..." -f $ModeLabel, $BackendName, $Ngl, $ThreadsGen, $ThreadsBatch) -NoNewline -ForegroundColor Yellow

    $srvArgs = @(
        "-m", "`"$($modelFile.FullName)`"",
        "-c", "$Ctx",
        "-t", "$ThreadsGen",
        "-tb", "$ThreadsBatch",
        "-ngl", "$Ngl",
        "-np", "1",
        "--no-ui",
        "--no-warmup",
        "--reasoning", "off",
        "--no-reasoning-preserve",
        "--host", "127.0.0.1",
        "--port", "$p"
    )

    $proc = $null
    $wc   = $null
    $detectedLayers = 0

    try {
        $loadSw = [Diagnostics.Stopwatch]::StartNew()
        $proc = Start-Process -FilePath $ExePath -ArgumentList $srvArgs -WindowStyle Hidden -RedirectStandardOutput $outTmp -RedirectStandardError $errTmp -PassThru

        $wc = [Net.WebClient]::new()
        $wc.Encoding = [Text.Encoding]::UTF8
        $ready = $false
        $maxPolls = [Math]::Max(20, [Math]::Min(100, [int](($MaxSeconds - $benchSw.Elapsed.TotalSeconds) / 0.15)))
        for ($i = 0; $i -lt $maxPolls; $i++) {
            if ($proc.HasExited) { break }
            try {
                if ($wc.DownloadString("http://127.0.0.1:$p/health") -match '"status"\s*:\s*"ok"') {
                    $ready = $true
                    break
                }
            } catch {}
            Start-Sleep -Milliseconds 150
        }
        $loadSw.Stop()
        if (-not $ready) {
            Write-Host " FAILED (server did not start)" -ForegroundColor Red
            return [PSCustomObject]@{
                ModeKey = $ModeKey; Mode = $ModeLabel; Backend = $BackendName; NGL = $Ngl
                ThreadsGen = $ThreadsGen; ThreadsBatch = $ThreadsBatch
                LoadSec = 0.0; PromptMs = 0.0; PromptTps = 0.0; GenMs = 0.0; GenTps = 0.0
                TotalSec = 9999.0; RamMB = 0; Layers = 0; Status = "FAILED"
            }
        }

        $wc.Headers["Content-Type"] = "application/json; charset=utf-8"

        # Warmup request so Vulkan shaders compile before timing
        $warmBody = @{
            messages     = @(@{ role = "user"; content = "Hi" })
            max_tokens   = 4
            temperature  = 0.0
            cache_prompt = $false
            stream       = $false
        } | ConvertTo-Json -Depth 5 -Compress
        [void]$wc.UploadString("http://127.0.0.1:$p/v1/chat/completions", "POST", $warmBody)

        # Standard benchmark request
        $benchBody = @{
            messages = @(
                @{ role = "system"; content = "Respond concisely and accurately." },
                @{ role = "user";   content = $benchPrompt }
            )
            max_tokens   = $MaxTokens
            temperature  = 0.0
            seed         = 42
            cache_prompt = $false
            stream       = $false
        } | ConvertTo-Json -Depth 5 -Compress

        $wallSw = [Diagnostics.Stopwatch]::StartNew()
        $respJson = $wc.UploadString("http://127.0.0.1:$p/v1/chat/completions", "POST", $benchBody)
        $wallSw.Stop()

        $resp = $respJson | ConvertFrom-Json
        $pMs  = [double]$resp.timings.prompt_ms
        $pTps = [double]$resp.timings.prompt_per_second
        $gMs  = [double]$resp.timings.predicted_ms
        $gTps = [double]$resp.timings.predicted_per_second
        $totS = ($pMs + $gMs) / 1000.0
        if ($totS -le 0) { $totS = $wallSw.Elapsed.TotalSeconds }

        $ramMB = 0
        try {
            $proc.Refresh()
            $ramMB = [int][Math]::Round($proc.WorkingSet64 / 1MB)
        } catch {}

        # Extract total layer count from server stderr log if available
        if (Test-Path -LiteralPath $errTmp) {
            try {
                $errTxt = Get-Content -LiteralPath $errTmp -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                if ($errTxt -match 'offloading\s+\d+\s+repeating layers.*|offloaded\s+\d+/(\d+)\s+layers') {
                    if ($Matches[1]) { $detectedLayers = [int]$Matches[1] }
                }
                if ($detectedLayers -eq 0 -and $errTxt -match 'n_layer\s*=\s*(\d+)') {
                    $detectedLayers = [int]$Matches[1]
                }
                if ($detectedLayers -eq 0 -and $errTxt -match 'block_count\s*=\s*(\d+)') {
                    $detectedLayers = [int]$Matches[1]
                }
            } catch {}
        }

        Write-Host (" OK  (load {0}s | prompt {1} t/s | gen {2} t/s | total {3}s)" -f `
            $loadSw.Elapsed.TotalSeconds.ToString("0.0", $inv), `
            $pTps.ToString("0.0", $inv), `
            $gTps.ToString("0.0", $inv), `
            $totS.ToString("0.00", $inv)) -ForegroundColor Green

        return [PSCustomObject]@{
            ModeKey      = $ModeKey
            Mode         = $ModeLabel
            Backend      = $BackendName
            NGL          = $Ngl
            ThreadsGen   = $ThreadsGen
            ThreadsBatch = $ThreadsBatch
            LoadSec      = [Math]::Round($loadSw.Elapsed.TotalSeconds, 2)
            PromptMs     = [Math]::Round($pMs, 1)
            PromptTps    = [Math]::Round($pTps, 1)
            GenMs        = [Math]::Round($gMs, 1)
            GenTps       = [Math]::Round($gTps, 1)
            TotalSec     = [Math]::Round($totS, 2)
            RamMB        = $ramMB
            Layers       = $detectedLayers
            Status       = "OK"
        }
    } catch {
        Write-Host (" FAILED ({0})" -f $_.Exception.Message) -ForegroundColor Red
        return [PSCustomObject]@{
            ModeKey = $ModeKey; Mode = $ModeLabel; Backend = $BackendName; NGL = $Ngl
            ThreadsGen = $ThreadsGen; ThreadsBatch = $ThreadsBatch
            LoadSec = 0.0; PromptMs = 0.0; PromptTps = 0.0; GenMs = 0.0; GenTps = 0.0
            TotalSec = 9999.0; RamMB = 0; Layers = 0; Status = "FAILED"
        }
    } finally {
        if ($wc) { $wc.Dispose() }
        if ($proc -and -not $proc.HasExited) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            [void]$proc.WaitForExit(3000)
        }
        Remove-Item -LiteralPath $outTmp, $errTmp -Force -ErrorAction SilentlyContinue
    }
}

$results = [System.Collections.Generic.List[object]]::new()

# 1. CPU baseline (prefer dedicated runtime-cpu if present)
$cpuRunExe = if ($hasCpuRuntime) { $cpuExe } else { $gpuExe }
$cpuRes = Run-BenchCase -ModeKey "cpu" -ModeLabel "CPU" -ExePath $cpuRunExe -BackendName "CPU" -Ngl 0 -ThreadsGen $physicalCores -ThreadsBatch $logicalThreads
$results.Add($cpuRes)

# 2. Hybrid (50% GPU) and 3. Full GPU (if GPU runtime available), else CPU thread comparison
if ($gpuExe) {
    $totalLayers = if ($cpuRes.Layers -gt 0) { $cpuRes.Layers } else { 28 }
    $hybridNgl   = [Math]::Max(4, [int][Math]::Round($totalLayers / 2.0))

    $gpuFullRes = $null
    if ($benchSw.Elapsed.TotalSeconds -lt ($MaxSeconds - 4)) {
        $gpuFullRes = Run-BenchCase -ModeKey "gpu" -ModeLabel "GPU (Full)" -ExePath $gpuExe -BackendName $gpuBackend -Ngl 99 -ThreadsGen $physicalCores -ThreadsBatch $logicalThreads
        if ($gpuFullRes.Layers -gt 0 -and $cpuRes.Layers -eq 0) {
            $totalLayers = $gpuFullRes.Layers
            $hybridNgl   = [Math]::Max(4, [int][Math]::Round($totalLayers / 2.0))
        }
    } else {
        Write-Host ("[SKIP] Time budget ({0}s) reached; skipping GPU (Full)." -f $MaxSeconds) -ForegroundColor Yellow
    }

    if ($benchSw.Elapsed.TotalSeconds -lt ($MaxSeconds - 4)) {
        $hybridLabel = "Hybrid ($hybridNgl/$totalLayers)"
        $hybridRes = Run-BenchCase -ModeKey "hybrid" -ModeLabel $hybridLabel -ExePath $gpuExe -BackendName $gpuBackend -Ngl $hybridNgl -ThreadsGen $physicalCores -ThreadsBatch $logicalThreads
        $results.Add($hybridRes)
    } else {
        Write-Host ("[SKIP] Time budget ({0}s) reached; skipping Hybrid." -f $MaxSeconds) -ForegroundColor Yellow
    }

    if ($gpuFullRes) {
        $results.Add($gpuFullRes)
    }
} elseif ($logicalThreads -gt $physicalCores -and $benchSw.Elapsed.TotalSeconds -lt ($MaxSeconds - 4)) {
    $cpuAllRes = Run-BenchCase -ModeKey "cpu" -ModeLabel "CPU (all threads)" -ExePath $cpuRunExe -BackendName "CPU" -Ngl 0 -ThreadsGen $logicalThreads -ThreadsBatch $logicalThreads
    $results.Add($cpuAllRes)
}

Write-Host ""
Write-Host "-------------------------------------------------------------------------------------------" -ForegroundColor Cyan
Write-Host ("  {0,-18} | {1,-7} | {2,3} | {3,6} | {4,10} | {5,8} | {6,10} | {7,7} | {8}" -f "Mode", "Backend", "NGL", "Load", "Prompt t/s", "Gen t/s", "Turn Total", "RAM", "Status") -ForegroundColor Cyan
Write-Host "-------------------------------------------------------------------------------------------" -ForegroundColor Cyan

foreach ($r in $results) {
    $col = if ($r.Status -eq "OK") { "White" } else { "Red" }
    $loadTxt   = if ($r.Status -eq "OK") { $r.LoadSec.ToString("0.00", $inv) + "s" } else { "-" }
    $promptTxt = if ($r.Status -eq "OK") { $r.PromptTps.ToString("0.0", $inv) } else { "-" }
    $genTxt    = if ($r.Status -eq "OK") { $r.GenTps.ToString("0.0", $inv) } else { "-" }
    $totTxt    = if ($r.Status -eq "OK") { $r.TotalSec.ToString("0.00", $inv) + "s" } else { "-" }
    $ramTxt    = if ($r.Status -eq "OK") { "$($r.RamMB)MB" } else { "-" }
    Write-Host ("  {0,-18} | {1,-7} | {2,3} | {3,6} | {4,10} | {5,8} | {6,10} | {7,7} | {8}" -f $r.Mode, $r.Backend, $r.NGL, $loadTxt, $promptTxt, $genTxt, $totTxt, $ramTxt, $r.Status) -ForegroundColor $col
}
Write-Host "-------------------------------------------------------------------------------------------" -ForegroundColor Cyan

$okResults = @($results | Where-Object { $_.Status -eq "OK" })
if ($okResults.Count -eq 0) {
    Write-Host "All benchmark modes failed. Verify your runtimes and model file." -ForegroundColor Red
    exit 1
}

$winner = $okResults | Sort-Object TotalSec, @{ Expression = "GenTps"; Descending = $true } | Select-Object -First 1
$cpuBaseline = $okResults | Where-Object { $_.ModeKey -eq "cpu" } | Select-Object -First 1

$memoryTradeoff = $false
$igpuMinorGain  = $false
$igpuMinSpeedup = if ($powerSource -eq "Battery") { 1.10 } else { 1.05 }
$igpuMinPct     = [Math]::Round(($igpuMinSpeedup - 1.0) * 100)

if ($cpuBaseline -and $winner.ModeKey -ne "cpu") {
    $turnSpeedup   = ($cpuBaseline.TotalSec / $winner.TotalSec)
    $promptSpeedup = if ($cpuBaseline.PromptTps -gt 0) { $winner.PromptTps / $cpuBaseline.PromptTps } else { 1.0 }
    $genSpeedup    = if ($cpuBaseline.GenTps -gt 0) { $winner.GenTps / $cpuBaseline.GenTps } else { 1.0 }
    $ramDiff       = $winner.RamMB - $cpuBaseline.RamMB
    $loadRatio     = if ($cpuBaseline.LoadSec -gt 0) { $winner.LoadSec / $cpuBaseline.LoadSec } else { 1.0 }
    $pctGain       = [Math]::Round(($turnSpeedup - 1.0) * 100.0, 1)

    if ($gpuType -eq "integrated" -and $turnSpeedup -lt $igpuMinSpeedup -and $loadRatio -gt 1.15) {
        $igpuMinorGain = $true
        $origWinner = $winner
        $winner = $cpuBaseline
        Write-Host ""
        Write-Host ("=== Recommendation: CPU (-ngl 0) [smart iGPU verdict] ===") -ForegroundColor Green
        Write-Host ("  Note (iGPU): {0} was only {1}% faster than CPU (threshold: {2}% on {3}) while taking {4}x longer to load." -f $origWinner.Mode, $pctGain.ToString("0.0", $inv), $igpuMinPct, $powerSource, $loadRatio.ToString("0.0", $inv)) -ForegroundColor Yellow
        Write-Host "  Recommending CPU for faster startup and efficiency (press [M] in run.bat to test Hybrid/GPU anytime)." -ForegroundColor DarkCyan
    } elseif ($gpuType -eq "integrated" -and $totalRamGB -le 8.5 -and $turnSpeedup -lt 1.05 -and $ramDiff -gt 300) {
        $memoryTradeoff = $true
        $origWinner = $winner
        $winner = $cpuBaseline
        Write-Host ""
        Write-Host ("=== Recommendation: CPU (-ngl 0) ===") -ForegroundColor Green
        Write-Host ("  Note (iGPU): {0} is <5% faster than CPU while using +{1} MB RAM on {2} GB system. Preferring CPU to save memory." -f $origWinner.Mode, $ramDiff, $totalRamGB) -ForegroundColor Yellow
    } else {
        Write-Host ""
        Write-Host ("=== Recommendation: {0} ({1}, -ngl {2}) ===" -f $winner.Mode, $winner.Backend, $winner.NGL) -ForegroundColor Green
        Write-Host ("  Speed vs CPU: {0}x faster turn total | {1}x prompt | {2}x generation" -f `
            $turnSpeedup.ToString("0.00", $inv), `
            $promptSpeedup.ToString("0.00", $inv), `
            $genSpeedup.ToString("0.00", $inv)) -ForegroundColor Gray
        if ($gpuType -eq "integrated") {
            Write-Host ("  Note (iGPU): Integrated GPU shares system RAM ({0} GB total). {1} delivered the best real-world turn time." -f $totalRamGB, $winner.Mode) -ForegroundColor DarkCyan
        }
    }
} else {
    Write-Host ""
    Write-Host ("=== Recommendation: {0} ({1}, -ngl {2}, t={3}/{4}) ===" -f $winner.Mode, $winner.Backend, $winner.NGL, $winner.ThreadsGen, $winner.ThreadsBatch) -ForegroundColor Green
    if ($cpuBaseline -and $okResults.Count -gt 1) {
        $bestGpu = $okResults | Where-Object { $_.ModeKey -ne "cpu" } | Sort-Object TotalSec | Select-Object -First 1
        if ($bestGpu) {
            $slowerRatio = ($bestGpu.TotalSec / $cpuBaseline.TotalSec)
            Write-Host ("  CPU wins: {0}x faster total turn than {1} on this {2} GPU laptop." -f $slowerRatio.ToString("0.00", $inv), $bestGpu.Mode, $gpuType) -ForegroundColor Gray
        }
    }
}

if (-not $NoSave) {
    $profile = [ordered]@{
        generated_at              = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        power_source              = $powerSource
        max_seconds               = $MaxSeconds
        max_tokens                = $MaxTokens
        cpu                       = $cpuName
        physical_cores            = $physicalCores
        logical_threads           = $logicalThreads
        total_ram_gb              = $totalRamGB
        gpu                       = $gpuName
        gpu_type                  = $gpuType
        benchmark_model           = $modelFile.Name
        recommended_mode          = $winner.ModeKey
        recommended_backend       = $winner.Backend
        recommended_ngl           = [int]$winner.NGL
        recommended_threads_gen   = [int]$winner.ThreadsGen
        recommended_threads_batch = [int]$winner.ThreadsBatch
        recommended_load_sec      = $winner.LoadSec
        recommended_prompt_tps    = $winner.PromptTps
        recommended_gen_tps       = $winner.GenTps
        recommended_total_sec     = $winner.TotalSec
        igpu_minor_gain_override  = $igpuMinorGain
        memory_tradeoff_applied   = $memoryTradeoff
        results                   = @($results | ForEach-Object {
            [ordered]@{
                mode       = $_.Mode
                mode_key   = $_.ModeKey
                backend    = $_.Backend
                ngl        = $_.NGL
                load_sec   = $_.LoadSec
                prompt_tps = $_.PromptTps
                gen_tps    = $_.GenTps
                total_sec  = $_.TotalSec
                ram_mb     = $_.RamMB
                status     = $_.Status
            }
        })
    }
    $profileJson = $profile | ConvertTo-Json -Depth 6
    [IO.File]::WriteAllText($profilePath, $profileJson, [Text.UTF8Encoding]::new($false))
    Write-Host ("  Saved profile: {0}" -f $profilePath) -ForegroundColor Cyan
}
Write-Host ""
