@echo off
chcp 65001 >nul
cd /d "%~dp0"
set "LLM_CLI_ARGS=%*"

REM Launch the responsive fixed-header/footer Python TUI by default (pass --classic to skip)
echo %LLM_CLI_ARGS% | find /i "--classic" >nul
if not errorlevel 1 goto :classic
if not exist "%~dp0tui.py" goto :classic
python -c "import textual" >nul 2>&1
if errorlevel 1 (
    echo Tip: For the responsive fixed-header/footer TUI, run: pip install -r requirements.txt
    echo Falling back to classic PowerShell mode...
    echo.
    goto :classic
)
python "%~dp0tui.py" %*
set "RC=%errorlevel%"
if not "%RC%"=="0" (
    pause
) else (
    echo %cmdcmdline% | find /i """%~f0""" >nul && pause
)
exit /b %RC%

:classic
powershell -NoProfile -ExecutionPolicy Bypass -Command "$s=(Get-Content -LiteralPath '%~f0' -Raw -Encoding UTF8) -split '(?m)^#===PS===\s*$',2; iex $s[1]"
set "RC=%errorlevel%"
if not "%RC%"=="0" (
    pause
) else (
    echo %cmdcmdline% | find /i """%~f0""" >nul && pause
)
exit /b %RC%
#===PS===
$baseDir         = (Get-Location).Path
$profilePath     = Join-Path $baseDir "hardware_profile.json"
$benchScript     = Join-Path $baseDir "benchmark-hardware.ps1"
$downloadScript  = Join-Path $baseDir "download-models.ps1"
$runtimeScript   = Join-Path $baseDir "download-runtime.ps1"
$ctxTrimPct      = 0.80
$maxTurnosJanela = 6
$maxNotasResumo  = 8
$inv             = [Globalization.CultureInfo]::InvariantCulture

function Get-EnvInt {
    param([string]$Name, [int]$Default, [int]$Min, [int]$Max)
    $raw = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    $val = 0
    if ([int]::TryParse($raw.Trim(), [ref]$val)) {
        return [Math]::Max($Min, [Math]::Min($Max, $val))
    }
    return $Default
}

function Get-EnvDouble {
    param([string]$Name, [double]$Default, [double]$Min, [double]$Max)
    $raw = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    $norm = $raw.Trim().Replace(",", ".")
    $val = 0.0
    if ([double]::TryParse($norm, [Globalization.NumberStyles]::Float, $inv, [ref]$val)) {
        return [Math]::Max($Min, [Math]::Min($Max, $val))
    }
    return $Default
}

function Get-ServerGpuDevices {
    param([string]$ExePath)
    $found = @()
    if (-not (Test-Path -LiteralPath $ExePath)) { return $found }
    try {
        $devOut = & $ExePath --list-devices 2>&1
        $inDevices = $false
        foreach ($line in $devOut) {
            $s = [string]$line
            if ($s -match '(?i)available devices:') {
                $inDevices = $true
                continue
            }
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

$explicitPort   = -not [string]::IsNullOrWhiteSpace($env:LLM_PORT)
$basePort       = Get-EnvInt -Name "LLM_PORT" -Default 18080 -Min 1024 -Max 65535
$ctxSize        = Get-EnvInt -Name "LLM_CTX" -Default 2048 -Min 512 -Max 131072
$defaultTemp    = Get-EnvDouble -Name "LLM_TEMP" -Default 0.6 -Min 0.0 -Max 2.0
$verboseLogs    = ($env:LLM_VERBOSE -eq "1")
$explicitNgl    = -not [string]::IsNullOrWhiteSpace($env:LLM_GPU_LAYERS)
$envGpuLayers   = Get-EnvInt -Name "LLM_GPU_LAYERS" -Default 0 -Min 0 -Max 999
$serverHost     = if (-not [string]::IsNullOrWhiteSpace($env:LLM_HOST)) { $env:LLM_HOST.Trim() } else { "127.0.0.1" }
$apiKey         = if (-not [string]::IsNullOrWhiteSpace($env:LLM_API_KEY)) { $env:LLM_API_KEY.Trim() } else { $null }
$slots          = Get-EnvInt -Name "LLM_SLOTS" -Default 1 -Min 1 -Max 8
$disableUi      = ($env:LLM_NO_UI -eq "1")
$displayHost    = if ($serverHost -eq "0.0.0.0") { "127.0.0.1" } else { $serverHost }
$interfaceMode  = if (-not [string]::IsNullOrWhiteSpace($env:LLM_INTERFACE) -and $env:LLM_INTERFACE.ToLowerInvariant() -in @("server","api","web")) {
    "server"
} else {
    "terminal"
}

# Dual runtime detection helper (supports live reload after [R])
$cpuRuntimeExe  = Join-Path $baseDir "runtime-cpu\llama-server.exe"
$hasCpuRuntime  = $false
$gpuRuntimeExe  = $null
$gpuBackendName = $null
$gpuDevices     = @()
$runtimesTxt    = ""

function Refresh-Runtimes {
    $script:hasCpuRuntime  = Test-Path -LiteralPath $script:cpuRuntimeExe
    $script:gpuRuntimeExe  = $null
    $script:gpuBackendName = $null
    $script:gpuDevices     = @()

    $gpuCandidates = @(
        @{ Path = (Join-Path $script:baseDir "runtime-cuda\llama-server.exe");   Backend = "CUDA" },
        @{ Path = (Join-Path $script:baseDir "runtime-vulkan\llama-server.exe"); Backend = "Vulkan" },
        @{ Path = (Join-Path $script:baseDir "runtime-gpu\llama-server.exe");    Backend = "GPU" }
    )
    foreach ($cand in $gpuCandidates) {
        if (Test-Path -LiteralPath $cand.Path) {
            $devs = Get-ServerGpuDevices -ExePath $cand.Path
            if ($devs.Count -gt 0) {
                $script:gpuRuntimeExe  = $cand.Path
                $script:gpuBackendName = $cand.Backend
                $script:gpuDevices     = $devs
                break
            }
        }
    }

    $rtList = @()
    if ($script:hasCpuRuntime) { $rtList += "CPU" }
    if ($script:gpuRuntimeExe) { $rtList += $script:gpuBackendName }
    $script:runtimesTxt = $rtList -join " + "
}

Refresh-Runtimes

if (-not $hasCpuRuntime -and -not $gpuRuntimeExe) {
    Write-Host "llama-server.exe not found in runtime-cpu, runtime-vulkan, runtime-cuda, or runtime-gpu." -ForegroundColor Red
    Write-Host "Run .\download-runtime.ps1 to install the recommended runtime." -ForegroundColor Yellow
    exit 1
}

function Load-ModelCatalog {
    $list = [System.Collections.Generic.List[hashtable]]::new()
    $curated = @(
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
    foreach ($item in $curated) { $list.Add($item) }

    $knownFiles = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($m in $list) { [void]$knownFiles.Add($m.File) }
    $diskModels = Get-ChildItem -LiteralPath $baseDir -Filter "*.gguf" -File -ErrorAction SilentlyContinue | Sort-Object Name
    foreach ($f in $diskModels) {
        if (-not $knownFiles.Contains($f.Name)) {
            $inferred = if ($f.Name -match '(?i)abliterated|uncensored|dolphin|heretic|dark|evil') { "uncensored" } else { "censored" }
            $list.Add(@{ File = $f.Name; Censorship = $inferred; Note = "custom local model" })
            [void]$knownFiles.Add($f.Name)
        }
    }
    return $list
}

# Detect CPU cores/threads, RAM, and GPU type
$cpuName       = "Unknown CPU"
$physicalCores = [Math]::Max(1, [Environment]::ProcessorCount)
$maxThreads    = [Math]::Max(1, [Environment]::ProcessorCount)
$ramInfoTxt    = ""
$gpuName       = $null
$gpuType       = "none"
try {
    $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
    if ($cpu) {
        if ($cpu.Name) { $cpuName = $cpu.Name.Trim() }
        if ($cpu.NumberOfCores -gt 0) { $physicalCores = [int]$cpu.NumberOfCores }
        if ($cpu.NumberOfLogicalProcessors -gt 0) { $maxThreads = [int]$cpu.NumberOfLogicalProcessors }
    }
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    if ($os) {
        $freeGB  = ($os.FreePhysicalMemory / 1MB).ToString("0.0", $inv)
        $totalGB = ($os.TotalVisibleMemorySize / 1MB).ToString("0.0", $inv)
        $ramInfoTxt = " | Free RAM: $freeGB/$totalGB GB"
    }
    $gpus = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.Name })
    if ($gpus.Count -gt 0) {
        $discrete = $gpus | Where-Object { $_.Name -match '(?i)NVIDIA|Radeon\s+RX|Intel.*Arc' } | Select-Object -First 1
        $chosenGpu = if ($discrete) { $discrete } else { $gpus[0] }
        $gpuName = $chosenGpu.Name.Trim()
        $gpuType = if ($discrete) { "discrete" } else { "integrated" }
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

# 100% automatic CPU core detection (optional silent env var overrides)
if (-not [string]::IsNullOrWhiteSpace($env:LLM_THREADS)) {
    $threadsGen   = Get-EnvInt -Name "LLM_THREADS" -Default $physicalCores -Min 1 -Max $maxThreads
    $threadsBatch = if (-not [string]::IsNullOrWhiteSpace($env:LLM_THREADS_BATCH)) {
        Get-EnvInt -Name "LLM_THREADS_BATCH" -Default $maxThreads -Min 1 -Max $maxThreads
    } else {
        $threadsGen
    }
} else {
    $threadsGen   = $physicalCores
    $threadsBatch = $maxThreads
}

function Load-HardwareProfile {
    if (-not (Test-Path -LiteralPath $profilePath)) { return $null }
    try {
        $p = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($p -and $p.cpu -eq $cpuName -and $p.recommended_mode) {
            return $p
        }
    } catch {}
    return $null
}

$hwProfile   = Load-HardwareProfile

function Apply-AutoThreads {
    if (-not [string]::IsNullOrWhiteSpace($env:LLM_THREADS)) { return }
    if ($script:hwProfile -and $script:hwProfile.recommended_threads_gen -and $script:hwProfile.recommended_threads_batch) {
        $script:threadsGen   = [Math]::Max(1, [Math]::Min($script:maxThreads, [int]$script:hwProfile.recommended_threads_gen))
        $script:threadsBatch = [Math]::Max(1, [Math]::Min($script:maxThreads, [int]$script:hwProfile.recommended_threads_batch))
    } else {
        $script:threadsGen   = $script:physicalCores
        $script:threadsBatch = $script:maxThreads
    }
}
Apply-AutoThreads

$computeMode = if (-not [string]::IsNullOrWhiteSpace($env:LLM_MODE) -and $env:LLM_MODE.ToLowerInvariant() -in @("auto","cpu","hybrid","gpu")) {
    $env:LLM_MODE.ToLowerInvariant()
} else {
    "auto"
}

function Get-ProfileHybridNgl {
    if ($hwProfile -and $hwProfile.results) {
        $hyb = $hwProfile.results | Where-Object { $_.mode_key -eq "hybrid" -and $_.status -eq "OK" } | Select-Object -First 1
        if ($hyb -and [int]$hyb.ngl -gt 0) { return [int]$hyb.ngl }
    }
    return 14
}

function Resolve-ComputePlan {
    param([string]$RequestedMode)

    $cpuExeFallback = if ($hasCpuRuntime) { $cpuRuntimeExe } else { $gpuRuntimeExe }

    if ($explicitNgl) {
        if ($envGpuLayers -gt 0 -and $gpuRuntimeExe) {
            return @{ Exe = $gpuRuntimeExe; Backend = $gpuBackendName; Ngl = $envGpuLayers; Label = "$gpuBackendName (ngl=$envGpuLayers)"; Source = "LLM_GPU_LAYERS" }
        }
        return @{ Exe = $cpuExeFallback; Backend = "CPU"; Ngl = 0; Label = "CPU"; Source = "LLM_GPU_LAYERS" }
    }

    switch ($RequestedMode) {
        "cpu" {
            return @{ Exe = $cpuExeFallback; Backend = "CPU"; Ngl = 0; Label = "CPU"; Source = "manual" }
        }
        "hybrid" {
            if ($gpuRuntimeExe) {
                $hNgl = Get-ProfileHybridNgl
                return @{ Exe = $gpuRuntimeExe; Backend = $gpuBackendName; Ngl = $hNgl; Label = "Hybrid $gpuBackendName (ngl=$hNgl)"; Source = "manual" }
            }
            return @{ Exe = $cpuExeFallback; Backend = "CPU"; Ngl = 0; Label = "CPU (no GPU runtime)"; Source = "fallback" }
        }
        "gpu" {
            if ($gpuRuntimeExe) {
                return @{ Exe = $gpuRuntimeExe; Backend = $gpuBackendName; Ngl = 99; Label = "GPU $gpuBackendName (ngl=99)"; Source = "manual" }
            }
            return @{ Exe = $cpuExeFallback; Backend = "CPU"; Ngl = 0; Label = "CPU (no GPU runtime)"; Source = "fallback" }
        }
        default {
            if ($hwProfile) {
                $pm = [string]$hwProfile.recommended_mode
                $pn = [int]$hwProfile.recommended_ngl
                if ($pm -eq "gpu" -and $gpuRuntimeExe) {
                    return @{ Exe = $gpuRuntimeExe; Backend = $gpuBackendName; Ngl = $(if ($pn -gt 0) { $pn } else { 99 }); Label = "GPU $gpuBackendName"; Source = "benchmarked" }
                }
                if ($pm -eq "hybrid" -and $gpuRuntimeExe) {
                    $hNgl = if ($pn -gt 0) { $pn } else { Get-ProfileHybridNgl }
                    return @{ Exe = $gpuRuntimeExe; Backend = $gpuBackendName; Ngl = $hNgl; Label = "Hybrid $gpuBackendName (ngl=$hNgl)"; Source = "benchmarked" }
                }
                if ($pm -eq "cpu") {
                    return @{ Exe = $cpuExeFallback; Backend = "CPU"; Ngl = 0; Label = "CPU"; Source = "benchmarked" }
                }
            }
            if ($gpuType -eq "discrete" -and $gpuRuntimeExe) {
                return @{ Exe = $gpuRuntimeExe; Backend = $gpuBackendName; Ngl = 99; Label = "GPU $gpuBackendName"; Source = "auto-dGPU" }
            }
            $src = if ($gpuType -eq "integrated") { "auto-iGPU" } else { "auto-CPU" }
            return @{ Exe = $cpuExeFallback; Backend = "CPU"; Ngl = 0; Label = "CPU"; Source = $src }
        }
    }
}

# Resolve system prompt source: system_prompt.md > memoria.md > built-in default
$sysPromptPath = Join-Path $baseDir "system_prompt.md"
$memoriaPath   = Join-Path $baseDir "memoria.md"
$promptSource  = "built-in default"
$basePromptTxt = "Respond clearly, objectively, and concisely. Do not output internal reasoning."
if (Test-Path -LiteralPath $sysPromptPath) {
    $basePromptTxt = (Get-Content -LiteralPath $sysPromptPath -Raw -Encoding UTF8).Trim()
    $promptSource  = "system_prompt.md"
} elseif (Test-Path -LiteralPath $memoriaPath) {
    $basePromptTxt = (Get-Content -LiteralPath $memoriaPath -Raw -Encoding UTF8).Trim()
    $promptSource  = "memoria.md"
}

[Console]::InputEncoding  = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Net.ServicePointManager]::Expect100Continue = $false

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

function Test-PortInUse {
    param([int]$Port)
    $client = $null
    try {
        $client = [Net.Sockets.TcpClient]::new()
        $ar = $client.BeginConnect("127.0.0.1", $Port, $null, $null)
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
    param([string]$OutPath, [string]$ErrPath, [ref]$PosOut, [ref]$PosErr)
    $txtErr = Read-NewBytes -Path $ErrPath -Position $PosErr
    if ($txtErr) { Write-Host $txtErr -NoNewline -ForegroundColor DarkGray }
    $txtOut = Read-NewBytes -Path $OutPath -Position $PosOut
    if ($txtOut) { Write-Host $txtOut -NoNewline -ForegroundColor DarkGray }
}

function Show-MenuGroup {
    param($List, [string]$Title, [string]$TitleColor, [string]$Filter)
    Write-Host ""
    Write-Host ("  -- {0} --" -f $Title) -ForegroundColor $TitleColor
    for ($i = 0; $i -lt $List.Count; $i++) {
        $m = $List[$i]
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

function Show-ComputeModeBar {
    param([string]$CurrentMode, $AutoPlan)
    $hNgl = Get-ProfileHybridNgl
    $gpuAvail = ($null -ne $gpuRuntimeExe)

    $items = @(
        @{ Key = "auto";   Text = ("[A] Auto ({0})" -f $AutoPlan.Label); Avail = $true },
        @{ Key = "cpu";    Text = "[C] CPU";                             Avail = $true },
        @{ Key = "hybrid"; Text = ("[H] Hybrid (ngl={0})" -f $hNgl);     Avail = $gpuAvail },
        @{ Key = "gpu";    Text = "[G] GPU (Full)";                      Avail = $gpuAvail }
    )

    Write-Host "  Compute: " -NoNewline -ForegroundColor Gray
    foreach ($it in $items) {
        if ($CurrentMode -eq $it.Key) {
            Write-Host ("*" + $it.Text) -NoNewline -ForegroundColor Yellow
        } elseif ($it.Avail) {
            Write-Host (" " + $it.Text) -NoNewline -ForegroundColor White
        } else {
            Write-Host (" " + $it.Text) -NoNewline -ForegroundColor DarkGray
        }
        Write-Host "   " -NoNewline
    }
    Write-Host "|   " -NoNewline -ForegroundColor DarkGray
    Write-Host "[B] Benchmark" -ForegroundColor Cyan
}

function Show-InterfaceModeBar {
    param([string]$CurrentInterface)
    $items = @(
        @{ Key = "terminal"; Text = "[T] Terminal + Web/API" },
        @{ Key = "server";   Text = "[W] Web Browser + Local API Server" }
    )
    Write-Host "  Interface: " -NoNewline -ForegroundColor Gray
    foreach ($it in $items) {
        if ($CurrentInterface -eq $it.Key) {
            Write-Host ("*" + $it.Text) -NoNewline -ForegroundColor Yellow
        } else {
            Write-Host (" " + $it.Text) -NoNewline -ForegroundColor White
        }
        Write-Host "    " -NoNewline
    }
    Write-Host ""
}

function Show-EndpointsBox {
    param(
        [string]$BaseUrl,
        [string]$ModelName,
        [bool]$HasUi,
        [bool]$HasApiKey
    )
    $boxLine = "-" * 96
    Write-Host $boxLine -ForegroundColor DarkCyan
    if ($HasUi) {
        Write-Host "  Web Browser UI : " -NoNewline -ForegroundColor Cyan
        Write-Host $BaseUrl -NoNewline -ForegroundColor Green
        Write-Host "  (click link, or use /web / [O] to open)" -ForegroundColor DarkGray
    } else {
        Write-Host "  Web Browser UI : (disabled via LLM_NO_UI=1)" -ForegroundColor DarkGray
    }
    Write-Host "  Local API Chat : " -NoNewline -ForegroundColor Cyan
    Write-Host "$BaseUrl/v1/chat/completions" -NoNewline -ForegroundColor White
    Write-Host "  (OpenAI-compatible)" -ForegroundColor DarkGray
    Write-Host ("  Local API Base : {0}/v1  |  Models: /v1/models  |  Health: /health" -f $BaseUrl) -ForegroundColor DarkCyan
    if ($HasApiKey) {
        Write-Host "  Auth Header    : Authorization: Bearer <LLM_API_KEY>" -ForegroundColor Yellow
    }
    Write-Host $boxLine -ForegroundColor DarkCyan
}

function Show-ApiExamples {
    param(
        [string]$BaseUrl,
        [string]$ModelName,
        [bool]$HasApiKey
    )
    $authCurl = if ($HasApiKey) { " -H `"Authorization: Bearer `$LLM_API_KEY`"" } else { "" }
    $authPy   = if ($HasApiKey) { "os.environ[`"LLM_API_KEY`"]" } else { "`"not-needed`"" }
    Write-Host "--- Local API Examples (OpenAI-compatible) ---" -ForegroundColor Cyan
    Write-Host "  [curl]" -ForegroundColor Yellow
    Write-Host ("    curl {0}/v1/chat/completions -H `"Content-Type: application/json`"{1} -d `"{{\`"model\`":\`"{2}\`",\`"messages\`":[{{\`"role\`":\`"user\`",\`"content\`":\`"Hello!\`"}}]}}`"" -f $BaseUrl, $authCurl, $ModelName) -ForegroundColor Gray
    Write-Host "  [PowerShell]" -ForegroundColor Yellow
    $psHdr = if ($HasApiKey) { "@{ `"Authorization`" = `"Bearer `$env:LLM_API_KEY`" }" } else { "@{}" }
    Write-Host ("    `$b = @{{ model = `"{0}`"; messages = @(@{{ role = `"user`"; content = `"Hello!`" }}) }} | ConvertTo-Json -Depth 5" -f $ModelName) -ForegroundColor Gray
    Write-Host ("    Invoke-RestMethod `"{0}/v1/chat/completions`" -Method POST -ContentType `"application/json`" -Headers {1} -Body `$b" -f $BaseUrl, $psHdr) -ForegroundColor Gray
    Write-Host "  [Python (openai SDK)]" -ForegroundColor Yellow
    Write-Host ("    from openai import OpenAI; c = OpenAI(base_url=`"{0}/v1`", api_key={1})" -f $BaseUrl, $authPy) -ForegroundColor Gray
    Write-Host ("    print(c.chat.completions.create(model=`"{0}`", messages=[{{`"role`":`"user`",`"content`":`"Hello!`"}}]).choices[0].message.content)" -f $ModelName) -ForegroundColor Gray
}

function Test-LocalApi {
    param([string]$BaseUrl, [string]$ApiKey)
    Write-Host "--- Testing Local API & Web UI ---" -ForegroundColor Cyan
    $wc = $null
    try {
        $wc = [Net.WebClient]::new()
        $wc.Encoding = [Text.Encoding]::UTF8
        if ($ApiKey) { $wc.Headers["Authorization"] = "Bearer $ApiKey" }

        # 1. GET / (Web UI — llama-server serves gzipped HTML)
        try {
            $uiReq = [Net.HttpWebRequest]::Create("$BaseUrl/")
            $uiReq.Method = "GET"
            $uiReq.Timeout = 5000
            $uiReq.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
            if ($ApiKey) { $uiReq.Headers["Authorization"] = "Bearer $ApiKey" }
            $uiResp = $uiReq.GetResponse()
            $uiSr = [IO.StreamReader]::new($uiResp.GetResponseStream(), [Text.Encoding]::UTF8)
            $uiHtml = $uiSr.ReadToEnd()
            $uiSr.Dispose(); $uiResp.Dispose()
            $uiOk = if ($uiHtml -match '(?i)<html|<!doctype') { "200 OK (HTML)" } else { "200 OK" }
            Write-Host ("  GET  /                     -> {0}" -f $uiOk) -ForegroundColor Green
        } catch {
            Write-Host ("  GET  /                     -> {0}" -f $_.Exception.Message) -ForegroundColor Yellow
        }

        # 2. GET /v1/models
        $modelsJson = $wc.DownloadString("$BaseUrl/v1/models")
        $modelsObj  = $modelsJson | ConvertFrom-Json
        $firstId = if ($modelsObj.data -and $modelsObj.data.Count -gt 0) { [string]$modelsObj.data[0].id } else { "n/a" }
        Write-Host ("  GET  /v1/models            -> 200 OK (model: {0})" -f $firstId) -ForegroundColor Green

        # 3. POST /v1/chat/completions
        $wc.Headers["Content-Type"] = "application/json; charset=utf-8"
        $payload = @{
            messages    = @(@{ role = "user"; content = "Reply with OK." })
            max_tokens  = 12
            temperature = 0.0
            stream      = $false
        } | ConvertTo-Json -Depth 5 -Compress
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $chatJson = $wc.UploadString("$BaseUrl/v1/chat/completions", "POST", $payload)
        $sw.Stop()
        $chatObj = $chatJson | ConvertFrom-Json
        $reply = ([string]$chatObj.choices[0].message.content -replace '\s+', ' ').Trim()
        $pTps = if ($chatObj.timings -and $chatObj.timings.prompt_per_second) { ([double]$chatObj.timings.prompt_per_second).ToString("0.0", $inv) } else { "n/a" }
        $gTps = if ($chatObj.timings -and $chatObj.timings.predicted_per_second) { ([double]$chatObj.timings.predicted_per_second).ToString("0.0", $inv) } else { "n/a" }
        Write-Host ("  POST /v1/chat/completions  -> 200 OK ({0}s | prompt {1} t/s | gen {2} t/s)" -f $sw.Elapsed.TotalSeconds.ToString("0.00", $inv), $pTps, $gTps) -ForegroundColor Green
        Write-Host ("  Reply: {0}" -f $reply) -ForegroundColor White
    } catch {
        Write-Host ("  API Test FAILED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    } finally {
        if ($wc) { $wc.Dispose() }
    }
}

function Show-Help {
    Write-Host "--- In-Chat Commands ---" -ForegroundColor Cyan
    Write-Host "  /help              Show this command list" -ForegroundColor Gray
    Write-Host "  /web               Open the Web Browser UI in your default browser" -ForegroundColor Gray
    Write-Host "  /api               Show Local OpenAI-compatible API URLs and code examples" -ForegroundColor Gray
    Write-Host "  /mem               Show temporary session memory and window usage" -ForegroundColor Gray
    Write-Host "  /mem <fact>        Pin a fact to temporary session memory" -ForegroundColor Gray
    Write-Host "  /mem del <n>       Remove pinned note #n" -ForegroundColor Gray
    Write-Host "  /mem clear         Clear pinned notes (keeps chat history)" -ForegroundColor Gray
    Write-Host "  /temp [0.0-2.0]    Show or change sampling temperature live" -ForegroundColor Gray
    Write-Host "  /stats             Show session stats and average generation speed" -ForegroundColor Gray
    Write-Host "  /save [filename]   Export conversation to Markdown (default: chat_TIMESTAMP.md)" -ForegroundColor Gray
    Write-Host "  /switch            Stop current server and pick another model" -ForegroundColor Gray
    Write-Host "  /clear             Clear chat history and temporary session memory" -ForegroundColor Gray
    Write-Host "  /exit              Stop llama-server and exit (aliases: /quit, /sair)" -ForegroundColor Gray
}

function Invoke-ChatStream {
    param(
        [string]$Url,
        [string]$JsonBody,
        [Diagnostics.Stopwatch]$Stopwatch,
        [DateTime]$StartTime,
        [string]$ApiKey
    )

    $req = [Net.HttpWebRequest]::Create($Url)
    $req.Method = "POST"
    $req.ContentType = "application/json; charset=utf-8"
    if ($ApiKey) { $req.Headers["Authorization"] = "Bearer $ApiKey" }
    $req.KeepAlive = $true
    $req.Timeout = 300000
    $req.ReadWriteTimeout = 300000

    $bytes = [Text.Encoding]::UTF8.GetBytes($JsonBody)
    $req.ContentLength = $bytes.Length
    $reqStream = $req.GetRequestStream()
    try {
        $reqStream.Write($bytes, 0, $bytes.Length)
    } finally {
        $reqStream.Dispose()
    }

    $resp = $null
    $sr   = $null
    $replySb       = [Text.StringBuilder]::new()
    $usage         = $null
    $timings       = $null
    $ttft          = $null
    $headerPrinted = $false
    $inThink       = $false
    $pending       = ""
    $openTag       = "<think>"
    $closeTag      = "</think>"

    try {
        $resp = $req.GetResponse()
        $sr   = [IO.StreamReader]::new($resp.GetResponseStream(), [Text.Encoding]::UTF8)

        while ($null -ne ($line = $sr.ReadLine())) {
            if (-not $line.StartsWith("data: ")) { continue }
            $payload = $line.Substring(6)
            if ($payload -eq "[DONE]") { break }

            $chunk = $payload | ConvertFrom-Json
            if ($null -ne $chunk.usage) { $usage = $chunk.usage }
            if ($null -ne $chunk.timings) { $timings = $chunk.timings }

            if ($null -eq $chunk.choices -or $chunk.choices.Count -eq 0) { continue }
            $delta = $chunk.choices[0].delta.content
            if ([string]::IsNullOrEmpty($delta)) { continue }

            $outPiece = ""
            if (-not $headerPrinted) {
                $pending += $delta
                if ($inThink) {
                    $closeIdx = $pending.IndexOf($closeTag, [StringComparison]::OrdinalIgnoreCase)
                    if ($closeIdx -ge 0) {
                        $inThink = $false
                        $after = $pending.Substring($closeIdx + $closeTag.Length).TrimStart()
                        $pending = ""
                        if ($after.Length -gt 0) {
                            $outPiece = $after
                        }
                    }
                } else {
                    $trimmedStart = $pending.TrimStart()
                    if ($trimmedStart.Length -eq 0) { continue }
                    if ($trimmedStart.StartsWith($openTag, [StringComparison]::OrdinalIgnoreCase)) {
                        $inThink = $true
                        $closeIdx = $trimmedStart.IndexOf($closeTag, [StringComparison]::OrdinalIgnoreCase)
                        if ($closeIdx -ge 0) {
                            $inThink = $false
                            $after = $trimmedStart.Substring($closeIdx + $closeTag.Length).TrimStart()
                            $pending = ""
                            if ($after.Length -gt 0) { $outPiece = $after }
                        } else {
                            $pending = $trimmedStart
                        }
                    } elseif ($openTag.StartsWith($trimmedStart, [StringComparison]::OrdinalIgnoreCase)) {
                        continue
                    } else {
                        $outPiece = $trimmedStart
                        $pending = ""
                    }
                }
            } else {
                $outPiece = $delta
            }

            if ($outPiece.Length -gt 0) {
                if (-not $headerPrinted) {
                    $ttft = $Stopwatch.Elapsed
                    Write-Host ("AI [{0}]: " -f (Get-Date).ToString("HH:mm:ss")) -ForegroundColor Green -NoNewline
                    $headerPrinted = $true
                }
                Write-Host $outPiece -NoNewline
                [void]$replySb.Append($outPiece)
            }
        }

        if (-not $headerPrinted -and -not $inThink -and $pending.Trim().Length -gt 0) {
            $ttft = $Stopwatch.Elapsed
            $finalText = $pending.Trim()
            Write-Host ("AI [{0}]: " -f (Get-Date).ToString("HH:mm:ss")) -ForegroundColor Green -NoNewline
            Write-Host $finalText -NoNewline
            [void]$replySb.Append($finalText)
            $headerPrinted = $true
        }

        if ($headerPrinted) { Write-Host "" }
    } finally {
        if ($sr) { $sr.Dispose() }
        if ($resp) { $resp.Dispose() }
    }

    return [PSCustomObject]@{
        Text    = $replySb.ToString().Trim()
        Usage   = $usage
        Timings = $timings
        TTFT    = $ttft
    }
}

# Support CLI flags: --bench / -b, --server / --api / --web
if (-not [string]::IsNullOrWhiteSpace($env:LLM_CLI_ARGS)) {
    if ($env:LLM_CLI_ARGS -match '(^|\s)(--server|--api|--web)(\s|$)') {
        $interfaceMode = "server"
    }
    if ($env:LLM_CLI_ARGS -match '(^|\s)(--bench|-b)(\s|$)') {
        if (Test-Path -LiteralPath $benchScript) {
            Write-Host ""
            & $benchScript -Ctx $ctxSize
            $hwProfile = Load-HardwareProfile
            Apply-AutoThreads
            Write-Host ""
        } else {
            Write-Host "benchmark-hardware.ps1 not found." -ForegroundColor Red
        }
    }
}

$exitApp = $false
$modelos = Load-ModelCatalog

while (-not $exitApp) {
    $modelName       = $null
    $modelCensorship = $null
    $modelPath       = $null

    while ($null -eq $modelPath -and -not $exitApp) {
        $installedCount = 0
        foreach ($m in $modelos) {
            if (Test-Path -LiteralPath (Join-Path $baseDir $m.File)) { $installedCount++ }
        }
        $plan = Resolve-ComputePlan -RequestedMode $computeMode
        $autoPlan = Resolve-ComputePlan -RequestedMode "auto"
        $gpuHdr = if ($gpuName) { "$gpuName ($gpuType)" } else { "None detected" }
        $sep = "=" * 96
        $dash = "-" * 96

        $modeBadge = $plan.Source
        if ($computeMode -eq "auto" -and $hwProfile -and $null -ne $hwProfile.recommended_gen_tps -and $null -ne $hwProfile.recommended_prompt_tps) {
            $pwrTag = if ($hwProfile.power_source) { " on $($hwProfile.power_source)" } else { "" }
            $modeBadge = ("benchmarked{0}: {1} t/s gen | {2} t/s prompt" -f $pwrTag, ([double]$hwProfile.recommended_gen_tps).ToString("0.0", $inv), ([double]$hwProfile.recommended_prompt_tps).ToString("0.0", $inv))
        }

        try { Clear-Host } catch {}
        Write-Host $sep -ForegroundColor Cyan
        Write-Host "                     LOCAL LLAMA-SERVER v1.1.0  |  MODEL LAUNCHER" -ForegroundColor Cyan
        Write-Host ("       CPU: {0} cores / {1} threads (auto: {2} gen / {3} batch)  |  Ctx: {4}{5}" -f $physicalCores, $maxThreads, $threadsGen, $threadsBatch, $ctxSize, $ramInfoTxt) -ForegroundColor DarkCyan
        Write-Host ("       GPU: {0}  |  Runtimes: {1}" -f $gpuHdr, $runtimesTxt) -ForegroundColor DarkCyan
        Write-Host ("       Active: {0} ({1})  |  Models: {2}/{3} installed" -f $plan.Label, $modeBadge, $installedCount, $modelos.Count) -ForegroundColor DarkCyan
        Write-Host $dash -ForegroundColor DarkCyan
        Show-ComputeModeBar -CurrentMode $computeMode -AutoPlan $autoPlan
        Show-InterfaceModeBar -CurrentInterface $interfaceMode
        Write-Host $sep -ForegroundColor Cyan

        if (-not $hwProfile) {
            Write-Host "  Tip: No hardware benchmark yet — press [B] to auto-detect the best CPU/Hybrid/GPU setup!" -ForegroundColor Yellow
        }

        Show-MenuGroup -List $modelos -Title "Standard Models (censored)" -TitleColor "Green" -Filter "censored"
        Show-MenuGroup -List $modelos -Title "Uncensored Models (abliterated / Dolphin)" -TitleColor "Magenta" -Filter "uncensored"

        Write-Host ""
        Write-Host $dash -ForegroundColor DarkCyan
        Write-Host "  [ D] Download Models (download-models.ps1)   [ R] Install/Update Runtime   [ 0] Exit" -ForegroundColor DarkCyan
        Write-Host $sep -ForegroundColor Cyan
        Write-Host ""

        $choice = Read-Host "Select model (1-$($modelos.Count)) or action (A/C/H/G, T/W, B, D, R, 0)"
        if ($null -eq $choice) { $exitApp = $true; break }
        $cTrim = $choice.Trim()
        $cUp   = $cTrim.ToUpperInvariant()

        if ($cUp -eq "0") { $exitApp = $true; break }
        if ($cUp -eq "T") { $interfaceMode = "terminal"; continue }
        if ($cUp -eq "W") { $interfaceMode = "server"; continue }
        if ($cUp -eq "A") { $computeMode = "auto"; continue }
        if ($cUp -eq "C") { $computeMode = "cpu"; continue }
        if ($cUp -eq "H") {
            if ($gpuRuntimeExe) {
                $computeMode = "hybrid"
            } else {
                Write-Host "No GPU runtime installed. Press [R] to install Vulkan GPU runtime." -ForegroundColor Yellow
                Start-Sleep -Seconds 2
            }
            continue
        }
        if ($cUp -eq "G") {
            if ($gpuRuntimeExe) {
                $computeMode = "gpu"
            } else {
                Write-Host "No GPU runtime installed. Press [R] to install Vulkan GPU runtime." -ForegroundColor Yellow
                Start-Sleep -Seconds 2
            }
            continue
        }
        if ($cUp -eq "M") {
            $cycle = @("auto", "cpu", "hybrid", "gpu")
            $curPos = [Array]::IndexOf($cycle, $computeMode)
            $computeMode = $cycle[($curPos + 1) % $cycle.Count]
            continue
        }
        if ($cUp -eq "B") {
            if (Test-Path -LiteralPath $benchScript) {
                Write-Host ""
                & $benchScript -Ctx $ctxSize
                $hwProfile = Load-HardwareProfile
                Apply-AutoThreads
                Write-Host ""
                [void](Read-Host "Press Enter to return to menu")
            } else {
                Write-Host "benchmark-hardware.ps1 not found." -ForegroundColor Red
                Start-Sleep -Seconds 2
            }
            continue
        }
        if ($cUp -eq "R") {
            if (Test-Path -LiteralPath $runtimeScript) {
                Write-Host ""
                & $runtimeScript
                Refresh-Runtimes
                Write-Host ""
                [void](Read-Host "Press Enter to return to menu")
            } else {
                Write-Host "download-runtime.ps1 not found." -ForegroundColor Red
                Start-Sleep -Seconds 2
            }
            continue
        }
        if ($cUp -eq "D") {
            if (Test-Path -LiteralPath $downloadScript) {
                Write-Host ""
                & $downloadScript
                $modelos = Load-ModelCatalog
                Write-Host ""
                [void](Read-Host "Press Enter to return to menu")
            } else {
                Write-Host "download-models.ps1 not found." -ForegroundColor Red
                Start-Sleep -Seconds 2
            }
            continue
        }

        $idx = 0
        if ([int]::TryParse($cTrim, [ref]$idx) -and $idx -ge 1 -and $idx -le $modelos.Count) {
            $sel = $modelos[$idx - 1]
            $candidate = Join-Path $baseDir $sel.File
            if (Test-Path -LiteralPath $candidate) {
                $modelName       = $sel.File
                $modelCensorship = $sel.Censorship
                $modelPath       = $candidate
            } else {
                Write-Host "Model file not found: $($sel.File) (press [D] to download)" -ForegroundColor Red
                Start-Sleep -Seconds 2
            }
        } else {
            Write-Host "Invalid option. Enter 1-$($modelos.Count), A/C/H/G, T/W, B, D, R, or 0." -ForegroundColor Yellow
            Start-Sleep -Seconds 1
        }
    }
    if ($exitApp) { break }

    $activePlan = Resolve-ComputePlan -RequestedMode $computeMode
    $serverExe  = $activePlan.Exe
    $gpuLayers  = [int]$activePlan.Ngl

    # Resolve free port
    $port = $basePort
    if ($explicitPort) {
        if (Test-PortInUse -Port $port) {
            Write-Host ("Error: Port {0} (LLM_PORT) is already in use." -f $port) -ForegroundColor Red
            exit 1
        }
    } else {
        $foundPort = $false
        for ($p = $basePort; $p -lt ($basePort + 20); $p++) {
            if (-not (Test-PortInUse -Port $p)) {
                if ($p -ne $basePort) {
                    Write-Host ("Port {0} is busy; switching automatically to port {1}." -f $basePort, $p) -ForegroundColor Yellow
                }
                $port = $p
                $foundPort = $true
                break
            }
        }
        if (-not $foundPort) {
            Write-Host ("Error: No free port found in range {0}-{1}." -f $basePort, ($basePort + 19)) -ForegroundColor Red
            exit 1
        }
    }
    $baseUrl     = "http://${displayHost}:$port"
    $outLog      = Join-Path $baseDir "server_out_$port.tmp"
    $errLog      = Join-Path $baseDir "server_err_$port.tmp"
    $memTempPath = Join-Path $baseDir "memoria_sessao_$port.tmp"
    $memTempFile = Split-Path -Leaf $memTempPath

    $todayStr = (Get-Date).ToString("dddd, yyyy-MM-dd", $inv)
    $sysBase  = "$basePromptTxt`nToday's date: $todayStr."

    $pinnedNotes  = [System.Collections.Generic.List[string]]::new()
    $olderSummary = [System.Collections.Generic.List[string]]::new()
    $fullHistory  = [System.Collections.Generic.List[object]]::new()
    $temperature  = $defaultTemp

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
    $totalGenTimeS = 0.0
    $lastCtx       = 0
    $switchModel   = $false
    $proc          = $null
    $healthWc      = $null

    $modeTxt = if ($gpuLayers -gt 0) {
        "$($activePlan.Backend) (ngl=$gpuLayers | auto $threadsGen/$threadsBatch threads)"
    } else {
        "CPU (auto $threadsGen gen / $threadsBatch batch threads)"
    }

    Write-Host ""
    Write-Host ("=== Session started: {0} | Model: {1} [{2}] ===" -f $sessionStart.ToString("yyyy-MM-dd HH:mm:ss"), $modelName, $modelCensorship) -ForegroundColor Cyan
    Write-Host ("Starting llama-server ({0} | ctx: {1} | port: {2} | prompt: {3})..." -f $modeTxt, $ctxSize, $port, $promptSource) -ForegroundColor Yellow

    $uiFlag = if ($disableUi) { "--no-ui" } else { "--ui" }
    $srvArgs = @(
        "-m", "`"$modelPath`"",
        "-c", "$ctxSize",
        "-t", "$threadsGen",
        "-tb", "$threadsBatch",
        "-ngl", "$gpuLayers",
        "-np", "$slots",
        $uiFlag,
        "--no-warmup",
        "--reasoning", "off",
        "--no-reasoning-preserve",
        "--host", "$serverHost",
        "--port", "$port"
    )
    if ($apiKey) {
        $srvArgs += @("--api-key", $apiKey)
    }

    try {
        $proc = Start-Process -FilePath $serverExe -ArgumentList $srvArgs -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog -PassThru

        $posOut = 0L
        $posErr = 0L
        $ready  = $false

        $healthWc = [Net.WebClient]::new()
        $healthWc.Encoding = [Text.Encoding]::UTF8
        if ($apiKey) { $healthWc.Headers["Authorization"] = "Bearer $apiKey" }

        for ($i = 0; $i -lt 240; $i++) {
            if ($verboseLogs) {
                Flush-ServerLogs -OutPath $outLog -ErrPath $errLog -PosOut ([ref]$posOut) -PosErr ([ref]$posErr)
            }
            if ($proc.HasExited) { break }
            try {
                $healthJson = $healthWc.DownloadString("$baseUrl/health")
                if ($healthJson -match '"status"\s*:\s*"ok"') { $ready = $true; break }
            } catch {}
            Start-Sleep -Milliseconds 150
        }

        if ($verboseLogs) {
            Start-Sleep -Milliseconds 100
            Flush-ServerLogs -OutPath $outLog -ErrPath $errLog -PosOut ([ref]$posOut) -PosErr ([ref]$posErr)
        }

        $loadSw.Stop()
        $loadEnd = Get-Date

        if (-not $ready) {
            Write-Host ""
            Write-Host "Failed to start llama-server." -ForegroundColor Red
            if (Test-Path -LiteralPath $errLog) {
                Get-Content -LiteralPath $errLog -Tail 20 -Encoding UTF8
            }
            exit 1
        }

        $messages = [System.Collections.Generic.List[object]]::new()
        $messages.Add(@{ role = "system"; content = (Build-SysMsg) })
        Save-MemTemp

        Write-Host ""
        Write-Host ("[ Ready  | Load: {0} ({1} -> {2}) | Mode: {3} ({4}) | Temp: {5} ]" -f (Format-Duration -Ts $loadSw.Elapsed), $sessionStart.ToString("HH:mm:ss"), $loadEnd.ToString("HH:mm:ss"), $activePlan.Label, $activePlan.Source, $temperature.ToString("0.00", $inv)) -ForegroundColor Cyan
        Show-EndpointsBox -BaseUrl $baseUrl -ModelName $modelName -HasUi (-not $disableUi) -HasApiKey ([bool]$apiKey)

        if ($interfaceMode -eq "server") {
            Write-Host "Server mode active — leave this window open while using the browser or Local API." -ForegroundColor Yellow
            Write-Host ""
            Show-ApiExamples -BaseUrl $baseUrl -ModelName $modelName -HasApiKey ([bool]$apiKey)

            while ($true) {
                Write-Host ""
                $srvAction = Read-Host "Server action ([O] Open Browser, [T] Test API, [C] Code Examples, [S] Switch, [Q] Quit)"
                if ($null -eq $srvAction) { $exitApp = $true; break }
                $sa = $srvAction.Trim().ToUpperInvariant()
                if ($sa -in @("Q", "0", "/EXIT", "/QUIT", "/SAIR")) { $exitApp = $true; break }
                if ($sa -in @("S", "/SWITCH")) { $switchModel = $true; break }
                if ($sa -eq "O") {
                    if ($disableUi) {
                        Write-Host "Web UI is disabled (LLM_NO_UI=1)." -ForegroundColor Yellow
                    } else {
                        Start-Process $baseUrl
                        Write-Host ("Opened {0} in your default browser." -f $baseUrl) -ForegroundColor Green
                    }
                    continue
                }
                if ($sa -eq "T") {
                    Test-LocalApi -BaseUrl $baseUrl -ApiKey $apiKey
                    continue
                }
                if ($sa -eq "C") {
                    Show-ApiExamples -BaseUrl $baseUrl -ModelName $modelName -HasApiKey ([bool]$apiKey)
                    continue
                }
                Write-Host "Enter O, T, C, S, or Q." -ForegroundColor Yellow
            }
        } else {
            Write-Host ("Memory: auto-compact at {0}% ctx (file: {1})" -f [int]($ctxTrimPct * 100), $memTempFile) -ForegroundColor DarkCyan
            Write-Host "Type /web to open browser | /api for API examples | /help for commands | /exit to quit" -ForegroundColor Cyan

            while ($true) {
                Write-Host ""
                $userInput = Read-Host "You"
                if ($null -eq $userInput -or $userInput -in @("/exit", "/quit", "/sair")) {
                    $exitApp = $true
                    break
                }
                if ($userInput -eq "/switch") {
                    $switchModel = $true
                    break
                }
                if ($userInput -in @("/web", "/browser", "/open")) {
                    if ($disableUi) {
                        Write-Host "Web UI is disabled (LLM_NO_UI=1)." -ForegroundColor Yellow
                    } else {
                        Start-Process $baseUrl
                        Write-Host ("Opened {0} in your default browser." -f $baseUrl) -ForegroundColor Green
                    }
                    continue
                }
                if ($userInput -eq "/api") {
                    Show-EndpointsBox -BaseUrl $baseUrl -ModelName $modelName -HasUi (-not $disableUi) -HasApiKey ([bool]$apiKey)
                    Show-ApiExamples -BaseUrl $baseUrl -ModelName $modelName -HasApiKey ([bool]$apiKey)
                    continue
                }
                if ($userInput -eq "/help") {
                    Show-Help
                    continue
                }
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
                    Write-Host "  (empty) Use: /mem <fact to remember>" -ForegroundColor DarkGray
                } else {
                    for ($nIdx = 0; $nIdx -lt $pinnedNotes.Count; $nIdx++) {
                        Write-Host ("  [note #{0}] {1}" -f ($nIdx + 1), $pinnedNotes[$nIdx]) -ForegroundColor White
                    }
                    foreach ($r in $olderSummary) {
                        Write-Host ("  [ctx]     {0}" -f $r) -ForegroundColor DarkGray
                    }
                }
                Write-Host ("  Active window: {0}/{1} turns | Total history: {2} turns" -f [int](($messages.Count - 1) / 2), $maxTurnosJanela, [int]($fullHistory.Count / 2)) -ForegroundColor DarkCyan
                continue
            }
            if ($userInput -eq "/mem clear") {
                $pinnedNotes.Clear()
                $messages[0] = @{ role = "system"; content = (Build-SysMsg) }
                Save-MemTemp
                Write-Host "Pinned notes cleared (chat history preserved)." -ForegroundColor Yellow
                continue
            }
            if ($userInput -match '^/mem\s+del\s+(\d+)$') {
                $delIdx = [int]$Matches[1] - 1
                if ($delIdx -ge 0 -and $delIdx -lt $pinnedNotes.Count) {
                    $removed = $pinnedNotes[$delIdx]
                    $pinnedNotes.RemoveAt($delIdx)
                    $messages[0] = @{ role = "system"; content = (Build-SysMsg) }
                    Save-MemTemp
                    Write-Host ("Removed note #{0}: {1}" -f ($delIdx + 1), $removed) -ForegroundColor Yellow
                } else {
                    Write-Host ("Invalid note index. Valid range: 1-{0}" -f $pinnedNotes.Count) -ForegroundColor Yellow
                }
                continue
            }
            if ($userInput -match '^/mem\s+(.+)$') {
                $note = $Matches[1].Trim()
                if ($note) {
                    $pinnedNotes.Add($note)
                    $messages[0] = @{ role = "system"; content = (Build-SysMsg) }
                    Save-MemTemp
                    Write-Host ("Saved to temporary memory (note #{0}): {1}" -f $pinnedNotes.Count, $note) -ForegroundColor Yellow
                }
                continue
            }
            if ($userInput -eq "/temp") {
                Write-Host ("Current temperature: {0} (use: /temp 0.0-2.0)" -f $temperature.ToString("0.00", $inv)) -ForegroundColor Cyan
                continue
            }
            if ($userInput -match '^/temp\s+(\S+)$') {
                $tRaw = $Matches[1].Replace(",", ".")
                $tNew = 0.0
                if ([double]::TryParse($tRaw, [Globalization.NumberStyles]::Float, $inv, [ref]$tNew) -and $tNew -ge 0.0 -and $tNew -le 2.0) {
                    $temperature = $tNew
                    Write-Host ("Temperature updated to {0}." -f $temperature.ToString("0.00", $inv)) -ForegroundColor Yellow
                } else {
                    Write-Host "Invalid temperature. Enter a number between 0.0 and 2.0." -ForegroundColor Yellow
                }
                continue
            }
            if ($userInput -eq "/stats") {
                $avgGen = if ($totalGenTimeS -gt 0 -and $totalGen -gt 0) { ($totalGen / $totalGenTimeS).ToString("0.0", $inv) + " t/s" } else { "n/a" }
                $ctxPct = ($lastCtx / [double]$ctxSize * 100.0).ToString("0.0", $inv)
                Write-Host "--- Session Stats ---" -ForegroundColor Cyan
                Write-Host ("  Model:     {0} [{1}]" -f $modelName, $modelCensorship) -ForegroundColor Gray
                Write-Host ("  Mode:      {0} | Temp: {1}" -f $modeTxt, $temperature.ToString("0.00", $inv)) -ForegroundColor Gray
                Write-Host ("  Turns:     {0} | Pinned notes: {1} | Compacted: {2}" -f $totalTurns, $pinnedNotes.Count, $olderSummary.Count) -ForegroundColor Gray
                Write-Host ("  Context:   {0}/{1} ({2}%)" -f $lastCtx, $ctxSize, $ctxPct) -ForegroundColor Gray
                Write-Host ("  Tokens:    {0} new prompt | {1} generated | Avg gen: {2}" -f $totalPromptNw, $totalGen, $avgGen) -ForegroundColor Gray
                Write-Host ("  Elapsed:   {0}" -f (Format-Duration -Ts $sessionSw.Elapsed)) -ForegroundColor Gray
                continue
            }
            if ($userInput -match '^/save(?:\s+(.+))?$') {
                if ($fullHistory.Count -eq 0) {
                    Write-Host "Nothing to save yet." -ForegroundColor Yellow
                    continue
                }
                $saveArg = if ($Matches[1]) { $Matches[1].Trim() } else { "chat_" + (Get-Date).ToString("yyyy-MM-dd_HHmmss") + ".md" }
                $safeName = [IO.Path]::GetFileName($saveArg)
                if ([string]::IsNullOrWhiteSpace($safeName)) { $safeName = "chat_" + (Get-Date).ToString("yyyy-MM-dd_HHmmss") + ".md" }
                if (-not $safeName.EndsWith(".md", [StringComparison]::OrdinalIgnoreCase)) { $safeName += ".md" }
                $savePath = Join-Path $baseDir $safeName

                $mdLines = [System.Collections.Generic.List[string]]::new()
                $mdLines.Add("# Chat Export — $modelName")
                $mdLines.Add("")
                $mdLines.Add("- **Date:** " + (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"))
                $mdLines.Add("- **Model:** ``$modelName`` ($modelCensorship)")
                $mdLines.Add("- **Mode:** $modeTxt | **Context:** $ctxSize | **Temperature:** " + $temperature.ToString("0.00", $inv))
                if ($pinnedNotes.Count -gt 0) {
                    $mdLines.Add("")
                    $mdLines.Add("## Pinned Memory")
                    foreach ($n in $pinnedNotes) { $mdLines.Add("- $n") }
                }
                $mdLines.Add("")
                $mdLines.Add("## Transcript")
                foreach ($entry in $fullHistory) {
                    $roleTitle = if ($entry.role -eq "user") { "You" } else { "AI" }
                    $mdLines.Add("")
                    $mdLines.Add("### $roleTitle")
                    $mdLines.Add([string]$entry.content)
                }
                [IO.File]::WriteAllLines($savePath, $mdLines, [Text.UTF8Encoding]::new($false))
                Write-Host ("Conversation saved to {0}" -f $safeName) -ForegroundColor Green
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
                temperature       = $temperature
                top_p             = 0.9
                min_p             = 0.05
                repeat_penalty    = 1.15
                repeat_last_n     = 128
                presence_penalty  = 0.2
                frequency_penalty = 0.2
                cache_prompt      = $true
                stream            = $true
                stream_options    = @{ include_usage = $true }
            } | ConvertTo-Json -Depth 10 -Compress

            $respStart = Get-Date
            $respSw    = [Diagnostics.Stopwatch]::StartNew()

            try {
                $result = Invoke-ChatStream -Url "$baseUrl/v1/chat/completions" -JsonBody $body -Stopwatch $respSw -StartTime $respStart -ApiKey $apiKey
                $respSw.Stop()
                $respEnd = Get-Date

                $text    = $result.Text
                $usage   = $result.Usage
                $timings = $result.Timings
                $ttft    = $result.TTFT

                $pTokens = if ($null -ne $usage -and $null -ne $usage.prompt_tokens) { [int]$usage.prompt_tokens } else { 0 }
                $cTokens = if ($null -ne $usage -and $null -ne $usage.completion_tokens) { [int]$usage.completion_tokens } else { 0 }
                $tTokens = if ($null -ne $usage -and $null -ne $usage.total_tokens) { [int]$usage.total_tokens } else { $pTokens + $cTokens }

                $cacheN  = $null
                $promptN = $null
                $pSpeed  = $null
                $gSpeed  = $null

                if ($null -ne $timings) {
                    if ($null -ne $timings.cache_n) { $cacheN = [int]$timings.cache_n }
                    if ($null -ne $timings.prompt_n) { $promptN = [int]$timings.prompt_n }
                    if ($null -ne $timings.predicted_n -and $cTokens -eq 0) { $cTokens = [int]$timings.predicted_n }
                    if ($null -ne $timings.prompt_per_second) { $pSpeed = [double]$timings.prompt_per_second }
                    if ($null -ne $timings.predicted_per_second) { $gSpeed = [double]$timings.predicted_per_second }
                    if ($null -ne $timings.predicted_ms) { $totalGenTimeS += ([double]$timings.predicted_ms / 1000.0) }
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

                $ttftTxt   = if ($null -ne $ttft) { Format-Duration -Ts $ttft } else { "n/a" }
                $pSpeedTxt = if ($null -ne $pSpeed) { $pSpeed.ToString("0.0", $inv) + " t/s" } else { "n/a" }
                $gSpeedTxt = if ($null -ne $gSpeed) { $gSpeed.ToString("0.0", $inv) + " t/s" } else { "n/a" }
                $promptDet = if ($null -ne $cacheN -and $null -ne $promptN) { " (cache: $cacheN, new: $promptN)" } else { "" }
                $ctxPctTxt = ($tTokens / [double]$ctxSize * 100.0).ToString("0.0", $inv)

                Write-Host ("[ Time   | TTFT: {0} | Total: {1} | {2} -> {3} ]" -f $ttftTxt, (Format-Duration -Ts $respSw.Elapsed), $respStart.ToString("HH:mm:ss"), $respEnd.ToString("HH:mm:ss")) -ForegroundColor DarkCyan
                Write-Host ("[ Tokens | Prompt: {0}{1} | Reply: {2} | Ctx: {3}/{4} ({5}%) ]" -f $pTokens, $promptDet, $cTokens, $tTokens, $ctxSize, $ctxPctTxt) -ForegroundColor DarkCyan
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
                    Write-Host ("[ Memory | Compacted {0} older turn(s) into {1} to preserve KV cache ]" -f $compacted, $memTempFile) -ForegroundColor DarkGray
                }
            } catch {
                $respSw.Stop()
                $errMsg = $_.Exception.Message
                if ($_.Exception.InnerException -and $_.Exception.InnerException.Response) {
                    try {
                        $errSr = [IO.StreamReader]::new($_.Exception.InnerException.Response.GetResponseStream(), [Text.Encoding]::UTF8)
                        $det = $errSr.ReadToEnd()
                        $errSr.Dispose()
                        if ($det) { $errMsg = "$errMsg | $det" }
                    } catch {}
                } elseif ($_.Exception.Response) {
                    try {
                        $errSr = [IO.StreamReader]::new($_.Exception.Response.GetResponseStream(), [Text.Encoding]::UTF8)
                        $det = $errSr.ReadToEnd()
                        $errSr.Dispose()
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
        }
    } finally {
        if ($healthWc) { $healthWc.Dispose() }
        if ($proc -and -not $proc.HasExited) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            [void]$proc.WaitForExit(3000)
        }
        Remove-Item -LiteralPath $outLog, $errLog, $memTempPath -Force -ErrorAction SilentlyContinue

        $sessionSw.Stop()
        $sessionEnd = Get-Date
        $avgGenSummary = if ($totalGenTimeS -gt 0 -and $totalGen -gt 0) { ($totalGen / $totalGenTimeS).ToString("0.0", $inv) + " t/s" } else { "n/a" }
        Write-Host ""
        Write-Host "=== Session Summary ===" -ForegroundColor Cyan
        Write-Host ("Model:    {0} [{1}]" -f $modelName, $modelCensorship) -ForegroundColor Gray
        Write-Host ("Mode:     {0}" -f $modeTxt) -ForegroundColor Gray
        Write-Host ("Start:    {0}" -f $sessionStart.ToString("yyyy-MM-dd HH:mm:ss")) -ForegroundColor Gray
        Write-Host ("End:      {0}" -f $sessionEnd.ToString("yyyy-MM-dd HH:mm:ss")) -ForegroundColor Gray
        Write-Host ("Duration: {0}" -f (Format-Duration -Ts $sessionSw.Elapsed)) -ForegroundColor Gray
        Write-Host ("Turns:    {0} | New prompt: {1} | Generated: {2} (avg {3}) | Last ctx: {4}/{5}" -f $totalTurns, $totalPromptNw, $totalGen, $avgGenSummary, $lastCtx, $ctxSize) -ForegroundColor Gray
    }

    if (-not $switchModel) { break }
}
