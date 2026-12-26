param(
    [switch]$All,
    [switch]$Censored,
    [switch]$Uncensored,
    [string]$Tier,
    [string]$Model,
    [switch]$Force
)

$baseDir     = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$catalogPath = Join-Path $baseDir "models_catalog.json"
$inv         = [Globalization.CultureInfo]::InvariantCulture

if (-not (Test-Path -LiteralPath $catalogPath)) {
    Write-Host "Error: models_catalog.json not found in $baseDir" -ForegroundColor Red
    exit 1
}

if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
    Write-Host "Error: curl.exe is required (included with Windows 10/11)." -ForegroundColor Red
    exit 1
}

# Detect host RAM & GPU VRAM for compatibility gating
$totalRamGB = 0.0
$gpuType    = "integrated"
$gpuVramGB  = 0.0
try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    if ($os) { $totalRamGB = [Math]::Round($os.TotalVisibleMemorySize / 1MB, 1) }
    $gpus = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.Name })
    $discrete = $gpus | Where-Object { $_.Name -match '(?i)NVIDIA|Radeon\s+RX|Intel.*Arc' } | Select-Object -First 1
    if ($discrete) { $gpuType = "discrete" }
} catch {}

foreach ($rt in @("runtime-cuda", "runtime-vulkan", "runtime-gpu")) {
    $exe = Join-Path $baseDir "$rt\llama-server.exe"
    if (Test-Path -LiteralPath $exe) {
        try {
            $out = & $exe --list-devices 2>&1
            foreach ($line in $out) {
                if ([string]$line -match '\((\d+)\s*MiB') {
                    $v = [Math]::Round([int]$Matches[1] / 1024.0, 2)
                    if ($v -gt $gpuVramGB) { $gpuVramGB = $v }
                }
            }
        } catch {}
        if ($gpuVramGB -gt 0) { break }
    }
}

function Test-ModelCompatible {
    param($Entry)
    $minV = [double]$Entry.min_vram_gb
    $minR = [double]$Entry.min_ram_gb
    if ($gpuType -eq "discrete" -and $gpuVramGB -ge $minV) { return $true }
    if ($totalRamGB -ge $minR) { return $true }
    return $false
}

$rawCatalog = Get-Content -LiteralPath $catalogPath -Raw -Encoding UTF8 | ConvertFrom-Json
$catalog = @($rawCatalog | Where-Object { -not [string]::IsNullOrWhiteSpace($_.url) })

function Format-MB {
    param([long]$Bytes)
    return (([double]$Bytes / 1MB).ToString("0.0", $inv) + " MB")
}

function Download-Entry {
    param($Entry)
    $dest = Join-Path $baseDir $Entry.file
    $compat = Test-ModelCompatible -Entry $Entry
    if (-not $compat -and -not $Force) {
        Write-Host ("[SKIP] {0} ({1} tier) is incompatible with this PC (needs {2}GB VRAM or {3}GB RAM). Use -Force to override." -f $Entry.file, $Entry.tier, $Entry.min_vram_gb, $Entry.min_ram_gb) -ForegroundColor Yellow
        return $false
    }
    if (-not $Force -and (Test-Path -LiteralPath $dest)) {
        $existingLen = (Get-Item -LiteralPath $dest).Length
        if ($existingLen -gt 10MB) {
            Write-Host ("[SKIP] {0} already installed ({1}). Use -Force to re-download." -f $Entry.file, (Format-MB -Bytes $existingLen)) -ForegroundColor DarkGray
            return $true
        }
    }

    Write-Host ""
    Write-Host ("[DOWN] {0} [{1} | {2}] (~{3} MB)" -f $Entry.file, $Entry.tier, $Entry.censorship, $Entry.approx_mb) -ForegroundColor Cyan
    Write-Host ("       Source: {0}" -f $Entry.source) -ForegroundColor DarkGray

    & curl.exe -L --fail --retry 3 -C - --progress-bar -o $dest $Entry.url
    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $dest)) {
        $len = (Get-Item -LiteralPath $dest).Length
        if ($len -gt 10MB) {
            Write-Host ("[ OK ] {0} ({1})" -f $Entry.file, (Format-MB -Bytes $len)) -ForegroundColor Green
            return $true
        }
    }

    Write-Host ("[FAIL] Could not download {0} (exit code {1})." -f $Entry.file, $LASTEXITCODE) -ForegroundColor Red
    return $false
}

function Show-TierGroup {
    param([string]$TierName, [string]$Color)
    $items = @()
    for ($i = 0; $i -lt $catalog.Count; $i++) {
        if ($catalog[$i].tier -eq $TierName) { $items += @{ Idx = $i; Entry = $catalog[$i] } }
    }
    if ($items.Count -eq 0) { return }
    Write-Host ""
    Write-Host ("  -- {0} VRAM / PC Tier --" -f $TierName) -ForegroundColor $Color
    foreach ($it in $items) {
        $e = $it.Entry
        $numTxt = ("[{0,2}]" -f ($it.Idx + 1))
        $nameCol = $e.file.PadRight(48)
        $dest = Join-Path $baseDir $e.file
        $compat = Test-ModelCompatible -Entry $e

        if ((Test-Path -LiteralPath $dest) -and (Get-Item -LiteralPath $dest).Length -gt 10MB) {
            $sizeTxt = (Format-MB -Bytes (Get-Item -LiteralPath $dest).Length).PadLeft(10)
            Write-Host ("  {0} " -f $numTxt) -NoNewline -ForegroundColor Cyan
            Write-Host $nameCol -NoNewline -ForegroundColor White
            Write-Host (" {0}  " -f $sizeTxt) -NoNewline -ForegroundColor Gray
            Write-Host "[installed]" -ForegroundColor Green
        } elseif (-not $compat) {
            $sizeTxt = ("~" + $e.approx_mb + " MB").PadLeft(10)
            Write-Host ("  {0} {1} {2}  " -f $numTxt, $nameCol, $sizeTxt) -NoNewline -ForegroundColor DarkGray
            Write-Host ("[incompatible: {0}GB VRAM / {1}GB RAM]" -f $e.min_vram_gb, $e.min_ram_gb) -ForegroundColor DarkRed
        } else {
            $sizeTxt = ("~" + $e.approx_mb + " MB").PadLeft(10)
            Write-Host ("  {0} " -f $numTxt) -NoNewline -ForegroundColor Cyan
            Write-Host $nameCol -NoNewline -ForegroundColor Gray
            Write-Host (" {0}  " -f $sizeTxt) -NoNewline -ForegroundColor DarkGray
            Write-Host ("[available | {0}]" -f $e.censorship) -ForegroundColor Yellow
        }
    }
}

$selected = @()
if ($All) {
    $selected = $catalog
} elseif ($Tier) {
    $selected = @($catalog | Where-Object { $_.tier -ieq $Tier })
} elseif ($Censored -or $Uncensored) {
    if ($Censored)   { $selected += ($catalog | Where-Object { $_.censorship -eq "censored" }) }
    if ($Uncensored) { $selected += ($catalog | Where-Object { $_.censorship -eq "uncensored" }) }
} elseif (-not [string]::IsNullOrWhiteSpace($Model)) {
    $match = @($catalog | Where-Object { $_.file -ieq $Model -or $_.file -ilike "*$Model*" })
    if ($match.Count -eq 0) {
        Write-Host "No catalog model matched: $Model" -ForegroundColor Red
        exit 1
    }
    $selected = $match
} else {
    Write-Host "===========================================================================================" -ForegroundColor Cyan
    Write-Host "                    LOCAL-LLM  |  TIERED HUGGING FACE MODEL DOWNLOADER" -ForegroundColor Cyan
    Write-Host ("             Host RAM: {0} GB  |  GPU: {1} ({2} GB)  |  Quant: Q4_K_M" -f $totalRamGB, $gpuType, $gpuVramGB) -ForegroundColor DarkCyan
    Write-Host "===========================================================================================" -ForegroundColor Cyan

    Show-TierGroup -TierName "4GB" -Color "Green"
    Show-TierGroup -TierName "8GB" -Color "Yellow"
    Show-TierGroup -TierName "16GB" -Color "Magenta"

    Write-Host ""
    Write-Host "  [C] Download all compatible censored models" -ForegroundColor Green
    Write-Host "  [U] Download all compatible uncensored models" -ForegroundColor Magenta
    Write-Host "  [A] Download all compatible models" -ForegroundColor Cyan
    Write-Host "  [0] Exit" -ForegroundColor DarkGray
    Write-Host "===========================================================================================" -ForegroundColor Cyan
    Write-Host ""

    $choice = Read-Host "Select model (1-$($catalog.Count), C, U, A, or 0 to exit)"
    if ($null -eq $choice) { exit 0 }
    $c = $choice.Trim().ToUpperInvariant()

    if ($c -eq "0") { exit 0 }
    elseif ($c -eq "A") { $selected = @($catalog | Where-Object { Test-ModelCompatible -Entry $_ }) }
    elseif ($c -eq "C") { $selected = @($catalog | Where-Object { $_.censorship -eq "censored" -and (Test-ModelCompatible -Entry $_) }) }
    elseif ($c -eq "U") { $selected = @($catalog | Where-Object { $_.censorship -eq "uncensored" -and (Test-ModelCompatible -Entry $_) }) }
    else {
        $idx = 0
        if ([int]::TryParse($c, [ref]$idx) -and $idx -ge 1 -and $idx -le $catalog.Count) {
            $selected = @($catalog[$idx - 1])
        } else {
            Write-Host "Invalid selection: $choice" -ForegroundColor Red
            exit 1
        }
    }
}

$okCount = 0
foreach ($entry in $selected) {
    if (Download-Entry -Entry $entry) { $okCount++ }
}

Write-Host ""
Write-Host ("Done: {0}/{1} model(s) ready in {2}" -f $okCount, $selected.Count, $baseDir) -ForegroundColor Cyan
if ($okCount -lt $selected.Count) { exit 1 }
