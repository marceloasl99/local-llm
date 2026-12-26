param(
    [switch]$Vulkan,
    [switch]$Cpu,
    [switch]$Both,
    [switch]$Auto,
    [switch]$Force
)

$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
    Write-Host "Error: curl.exe is required (included with Windows 10/11)." -ForegroundColor Red
    exit 1
}

$arch = if ($env:PROCESSOR_ARCHITECTURE -match 'ARM64') { "arm64" } else { "x64" }
$hasVulkanDll = Test-Path -LiteralPath (Join-Path $env:SystemRoot "System32\vulkan-1.dll")
$gpuNames = @()
try {
    $gpuNames = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.Name } | ForEach-Object { $_.Name.Trim() })
} catch {}

Write-Host "==================================================================================" -ForegroundColor Cyan
Write-Host "                  LOCAL-LLM  |  LLAMA.CPP RUNTIME INSTALLER" -ForegroundColor Cyan
Write-Host ("        Architecture: {0}  |  Vulkan DLL: {1}" -f $arch, $(if ($hasVulkanDll) { "present" } else { "missing" })) -ForegroundColor DarkCyan
if ($gpuNames.Count -gt 0) {
    Write-Host ("        GPU(s): {0}" -f ($gpuNames -join " | ")) -ForegroundColor DarkCyan
}
Write-Host "==================================================================================" -ForegroundColor Cyan

function Get-LatestBuildAssets {
    param([string]$Arch)
    Write-Host "Checking latest ggml-org/llama.cpp build releases..." -ForegroundColor Yellow
    $rels = Invoke-RestMethod -Uri "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10" -Headers @{ "User-Agent" = "local-llm" } -TimeoutSec 20
    foreach ($rel in $rels) {
        if (-not $rel.assets -or $rel.assets.Count -eq 0) { continue }
        $vkAsset  = $rel.assets | Where-Object { $_.name -match "^llama-b\d+-bin-win-vulkan-$Arch\.zip$" } | Select-Object -First 1
        $cpuAsset = $rel.assets | Where-Object { $_.name -match "^llama-b\d+-bin-win-cpu-$Arch\.zip$" } | Select-Object -First 1
        if ($vkAsset -or $cpuAsset) {
            return [PSCustomObject]@{
                Tag      = $rel.tag_name
                Vulkan   = $vkAsset
                Cpu      = $cpuAsset
            }
        }
    }
    throw "Could not find Windows ($Arch) build archives in recent llama.cpp releases."
}

function Install-RuntimeArchive {
    param(
        [string]$Label,
        $Asset,
        [string]$DestDir
    )
    if ($null -eq $Asset) {
        Write-Host ("[SKIP] No {0} archive found for {1}." -f $Label, $arch) -ForegroundColor Yellow
        return $false
    }
    $exePath = Join-Path $DestDir "llama-server.exe"
    if (-not $Force -and (Test-Path -LiteralPath $exePath)) {
        Write-Host ("[SKIP] {0} already installed at {1}. Use -Force to reinstall." -f $Label, $DestDir) -ForegroundColor DarkGray
        return $true
    }

    $mb = [Math]::Round($Asset.size / 1MB, 1)
    $tempZip = Join-Path $env:TEMP ("llama-" + $Label.ToLowerInvariant() + "-" + $arch + ".zip")

    Write-Host ""
    Write-Host ("[DOWN] {0} ({1}, {2} MB)" -f $Label, $Asset.name, $mb) -ForegroundColor Cyan
    & curl.exe -L --fail --retry 3 --progress-bar -o $tempZip $Asset.browser_download_url
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tempZip)) {
        Write-Host ("[FAIL] Failed to download {0} (exit code {1})." -f $Asset.name, $LASTEXITCODE) -ForegroundColor Red
        return $false
    }

    Write-Host ("[EXT ] Extracting to {0}..." -f $DestDir) -ForegroundColor Yellow
    if (Test-Path -LiteralPath $DestDir) {
        Remove-Item -LiteralPath $DestDir -Recurse -Force -ErrorAction Stop
    }
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    Expand-Archive -LiteralPath $tempZip -DestinationPath $DestDir -Force
    Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue

    # Flatten nested folder if needed
    if (-not (Test-Path -LiteralPath $exePath)) {
        $nested = Get-ChildItem -LiteralPath $DestDir -Filter "llama-server.exe" -Recurse | Select-Object -First 1
        if ($nested) {
            $srcDir = $nested.DirectoryName
            Get-ChildItem -LiteralPath $srcDir -Force | Move-Item -Destination $DestDir -Force
            Remove-Item -LiteralPath $srcDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    if (-not (Test-Path -LiteralPath $exePath)) {
        Write-Host ("[FAIL] llama-server.exe missing after extraction in {0}." -f $DestDir) -ForegroundColor Red
        return $false
    }

    Write-Host ("[ OK ] {0} installed at {1}" -f $Label, $DestDir) -ForegroundColor Green
    Write-Host ("       Devices reported by --list-devices:") -ForegroundColor DarkGray
    try {
        $devLines = & $exePath --list-devices 2>&1
        foreach ($dl in $devLines) {
            Write-Host ("         {0}" -f $dl) -ForegroundColor DarkGray
        }
    } catch {}
    return $true
}

$doVulkan = $false
$doCpu    = $false

if ($Both) {
    $doVulkan = $true
    $doCpu    = $true
} elseif ($Vulkan -or $Cpu) {
    $doVulkan = [bool]$Vulkan
    $doCpu    = [bool]$Cpu
} elseif ($Auto) {
    $doCpu    = $true
    $doVulkan = $hasVulkanDll
} else {
    $cpuInstalled = Test-Path -LiteralPath (Join-Path $baseDir "runtime-cpu\llama-server.exe")
    $vkInstalled  = Test-Path -LiteralPath (Join-Path $baseDir "runtime-vulkan\llama-server.exe")
    $cpuStatus = if ($cpuInstalled) { "[installed]" } else { "[not installed]" }
    $vkStatus  = if ($vkInstalled) { "[installed]" } else { "[not installed]" }

    Write-Host ""
    Write-Host ("  [1] Vulkan GPU Runtime   -> runtime-vulkan\  {0}" -f $vkStatus) -ForegroundColor Green
    Write-Host "      Recommended for Intel / AMD / NVIDIA & integrated GPUs" -ForegroundColor DarkGray
    Write-Host ("  [2] CPU-Only Runtime     -> runtime-cpu\     {0}" -f $cpuStatus) -ForegroundColor White
    Write-Host "      Lightweight fallback without GPU drivers" -ForegroundColor DarkGray
    Write-Host "  [3] Both CPU + Vulkan    -> Recommended for benchmark-hardware.ps1" -ForegroundColor Cyan
    Write-Host "  [0] Exit" -ForegroundColor DarkGray
    Write-Host "==================================================================================" -ForegroundColor Cyan
    Write-Host ""

    $choice = Read-Host "Select runtime (1-3, or 0 to exit)"
    if ($null -eq $choice) { exit 0 }
    switch ($choice.Trim()) {
        "0" { exit 0 }
        "1" { $doVulkan = $true }
        "2" { $doCpu = $true }
        "3" { $doVulkan = $true; $doCpu = $true }
        default {
            Write-Host "Invalid selection: $choice" -ForegroundColor Red
            exit 1
        }
    }
}

$assets = Get-LatestBuildAssets -Arch $arch
Write-Host ("Selected llama.cpp release: {0}" -f $assets.Tag) -ForegroundColor Cyan

$ok = $true
if ($doCpu) {
    if (-not (Install-RuntimeArchive -Label "CPU" -Asset $assets.Cpu -DestDir (Join-Path $baseDir "runtime-cpu"))) {
        $ok = $false
    }
}
if ($doVulkan) {
    if (-not (Install-RuntimeArchive -Label "Vulkan" -Asset $assets.Vulkan -DestDir (Join-Path $baseDir "runtime-vulkan"))) {
        $ok = $false
    }
}

Write-Host ""
if ($ok) {
    Write-Host "Runtime setup complete. Tip: run .\benchmark-hardware.ps1 to test CPU vs Hybrid vs GPU." -ForegroundColor Cyan
    exit 0
}
exit 1
