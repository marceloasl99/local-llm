param(
    [switch]$All,
    [switch]$Censored,
    [switch]$Uncensored,
    [string]$Model,
    [switch]$Force
)

$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$inv     = [Globalization.CultureInfo]::InvariantCulture

$catalog = @(
    # Standard (censored / aligned)
    @{
        File       = "Llama-3.2-1B-Instruct-Q4_K_M.gguf"
        Censorship = "censored"
        ApproxMB   = 770
        Source     = "bartowski/Llama-3.2-1B-Instruct-GGUF"
        Url        = "https://huggingface.co/bartowski/Llama-3.2-1B-Instruct-GGUF/resolve/main/Llama-3.2-1B-Instruct-Q4_K_M.gguf"
    },
    @{
        File       = "Qwen2.5-1.5B-Instruct-Q4_K_M.gguf"
        Censorship = "censored"
        ApproxMB   = 940
        Source     = "bartowski/Qwen2.5-1.5B-Instruct-GGUF"
        Url        = "https://huggingface.co/bartowski/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/Qwen2.5-1.5B-Instruct-Q4_K_M.gguf"
    },
    @{
        File       = "SmolLM2-1.7B-Instruct-Q4_K_M.gguf"
        Censorship = "censored"
        ApproxMB   = 1007
        Source     = "bartowski/SmolLM2-1.7B-Instruct-GGUF"
        Url        = "https://huggingface.co/bartowski/SmolLM2-1.7B-Instruct-GGUF/resolve/main/SmolLM2-1.7B-Instruct-Q4_K_M.gguf"
    },
    @{
        File       = "gemma-3-1b-it-Q4_K_M.gguf"
        Censorship = "censored"
        ApproxMB   = 769
        Source     = "unsloth/gemma-3-1b-it-GGUF"
        Url        = "https://huggingface.co/unsloth/gemma-3-1b-it-GGUF/resolve/main/gemma-3-1b-it-Q4_K_M.gguf"
    },

    # Uncensored (abliterated / Dolphin)
    @{
        File       = "Dolphin3.0-Llama3.2-1B-Q4_K_M.gguf"
        Censorship = "uncensored"
        ApproxMB   = 770
        Source     = "bartowski/Dolphin3.0-Llama3.2-1B-GGUF"
        Url        = "https://huggingface.co/bartowski/Dolphin3.0-Llama3.2-1B-GGUF/resolve/main/Dolphin3.0-Llama3.2-1B-Q4_K_M.gguf"
    },
    @{
        File       = "Llama-3.2-1B-Instruct-abliterated.Q4_K_M.gguf"
        Censorship = "uncensored"
        ApproxMB   = 911
        Source     = "mradermacher/Llama-3.2-1B-Instruct-abliterated-GGUF"
        Url        = "https://huggingface.co/mradermacher/Llama-3.2-1B-Instruct-abliterated-GGUF/resolve/main/Llama-3.2-1B-Instruct-abliterated.Q4_K_M.gguf"
    },
    @{
        File       = "Qwen2.5-1.5B-Instruct-abliterated.Q4_K_M.gguf"
        Censorship = "uncensored"
        ApproxMB   = 940
        Source     = "mradermacher/Qwen2.5-1.5B-Instruct-abliterated-GGUF"
        Url        = "https://huggingface.co/mradermacher/Qwen2.5-1.5B-Instruct-abliterated-GGUF/resolve/main/Qwen2.5-1.5B-Instruct-abliterated.Q4_K_M.gguf"
    },
    @{
        File       = "SmolLM2-1.7B-Instruct-abliterated.Q4_K_M.gguf"
        Censorship = "uncensored"
        ApproxMB   = 1007
        Source     = "mradermacher/SmolLM2-1.7B-Instruct-abliterated-GGUF"
        Url        = "https://huggingface.co/mradermacher/SmolLM2-1.7B-Instruct-abliterated-GGUF/resolve/main/SmolLM2-1.7B-Instruct-abliterated.Q4_K_M.gguf"
    }
)

if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
    Write-Host "Error: curl.exe is required (included with Windows 10/11)." -ForegroundColor Red
    exit 1
}

function Format-MB {
    param([long]$Bytes)
    return (([double]$Bytes / 1MB).ToString("0.0", $inv) + " MB")
}

function Download-Entry {
    param([hashtable]$Entry)
    $dest = Join-Path $baseDir $Entry.File
    if (-not $Force -and (Test-Path -LiteralPath $dest)) {
        $existingLen = (Get-Item -LiteralPath $dest).Length
        if ($existingLen -gt 10MB) {
            Write-Host ("[SKIP] {0} already installed ({1}). Use -Force to re-download." -f $Entry.File, (Format-MB -Bytes $existingLen)) -ForegroundColor DarkGray
            return $true
        }
    }

    Write-Host ""
    Write-Host ("[DOWN] {0} [{1}] (~{2} MB)" -f $Entry.File, $Entry.Censorship, $Entry.ApproxMB) -ForegroundColor Cyan
    Write-Host ("       Source: {0}" -f $Entry.Source) -ForegroundColor DarkGray

    & curl.exe -L --fail --retry 3 -C - --progress-bar -o $dest $Entry.Url
    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $dest)) {
        $len = (Get-Item -LiteralPath $dest).Length
        if ($len -gt 10MB) {
            Write-Host ("[ OK ] {0} ({1})" -f $Entry.File, (Format-MB -Bytes $len)) -ForegroundColor Green
            return $true
        }
    }

    Write-Host ("[FAIL] Could not download {0} (exit code {1})." -f $Entry.File, $LASTEXITCODE) -ForegroundColor Red
    return $false
}

function Show-CatalogGroup {
    param([string]$Title, [string]$Color, [string]$Filter)
    Write-Host ""
    Write-Host ("  -- {0} --" -f $Title) -ForegroundColor $Color
    for ($i = 0; $i -lt $catalog.Count; $i++) {
        $e = $catalog[$i]
        if ($e.Censorship -ne $Filter) { continue }
        $dest = Join-Path $baseDir $e.File
        $numTxt = ("[{0}]" -f ($i + 1))
        $nameCol = $e.File.PadRight(48)
        if ((Test-Path -LiteralPath $dest) -and (Get-Item -LiteralPath $dest).Length -gt 10MB) {
            $sizeTxt = (Format-MB -Bytes (Get-Item -LiteralPath $dest).Length).PadLeft(10)
            Write-Host ("  {0} " -f $numTxt) -NoNewline -ForegroundColor Cyan
            Write-Host $nameCol -NoNewline -ForegroundColor White
            Write-Host (" {0}  " -f $sizeTxt) -NoNewline -ForegroundColor Gray
            Write-Host "[installed]" -ForegroundColor Green
        } else {
            $sizeTxt = ("~" + $e.ApproxMB + " MB").PadLeft(10)
            Write-Host ("  {0} " -f $numTxt) -NoNewline -ForegroundColor Cyan
            Write-Host $nameCol -NoNewline -ForegroundColor Gray
            Write-Host (" {0}  " -f $sizeTxt) -NoNewline -ForegroundColor DarkGray
            Write-Host "[not installed]" -ForegroundColor Yellow
        }
    }
}

# Non-interactive CLI flags
$selected = @()
if ($All) {
    $selected = $catalog
} elseif ($Censored -or $Uncensored) {
    if ($Censored)   { $selected += ($catalog | Where-Object { $_.Censorship -eq "censored" }) }
    if ($Uncensored) { $selected += ($catalog | Where-Object { $_.Censorship -eq "uncensored" }) }
} elseif (-not [string]::IsNullOrWhiteSpace($Model)) {
    $match = $catalog | Where-Object { $_.File -ieq $Model -or $_.File -ilike "*$Model*" }
    if (-not $match) {
        Write-Host "No catalog model matched: $Model" -ForegroundColor Red
        exit 1
    }
    $selected = @($match)
} else {
    Write-Host "==================================================================================" -ForegroundColor Cyan
    Write-Host "                       LOCAL-LLM  |  GGUF MODEL DOWNLOADER" -ForegroundColor Cyan
    Write-Host ("             Quantization: Q4_K_M  |  Destination: {0}" -f $baseDir) -ForegroundColor DarkCyan
    Write-Host "==================================================================================" -ForegroundColor Cyan

    Show-CatalogGroup -Title "Standard Models (censored)" -Color "Green" -Filter "censored"
    Show-CatalogGroup -Title "Uncensored Models (abliterated / Dolphin)" -Color "Magenta" -Filter "uncensored"

    Write-Host ""
    Write-Host "  [C] Download all standard (censored) models" -ForegroundColor Green
    Write-Host "  [U] Download all uncensored models" -ForegroundColor Magenta
    Write-Host "  [A] Download all 8 models" -ForegroundColor Cyan
    Write-Host "  [0] Exit" -ForegroundColor DarkGray
    Write-Host "==================================================================================" -ForegroundColor Cyan
    Write-Host ""

    $choice = Read-Host "Select model (1-$($catalog.Count), C, U, A, or 0 to exit)"
    if ($null -eq $choice) { exit 0 }
    $c = $choice.Trim().ToUpperInvariant()

    if ($c -eq "0") { exit 0 }
    elseif ($c -eq "A") { $selected = $catalog }
    elseif ($c -eq "C") { $selected = @($catalog | Where-Object { $_.Censorship -eq "censored" }) }
    elseif ($c -eq "U") { $selected = @($catalog | Where-Object { $_.Censorship -eq "uncensored" }) }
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
