#Requires -Version 5.1
<#
.SYNOPSIS
    LaLune installer для Windows (CSQTT + CSQTTR + ToTS).
#>

[CmdletBinding()]
param(
    [switch]$ci
)

$ErrorActionPreference = 'Stop'

# ============================================================
#  Константы
# ============================================================

$REPO_LALUNE   = 'Endlad2/LaLune'
$REPO_CSQTT    = 'Endlad2/csqtt-core'
$REPO_CSQTTR = 'Endlad2/csqttr-core'

$CSQTT_RELEASE    = '2026.12.24.14.05'
$CSQTTR_RELEASE   = '2026.12.24.15.07'
$CSQTT219_RELEASE = '2026.09.17.17.36'
$ROVS_RELEASE     = '2026.12.24.13.50.49'
$ROVS_SHA         = '0ee9a3202be0ec33a83aef3bd839d4bae30a5124bf3da309f6d596ab16342a9f'
$TOTS_RELEASE     = '26.24.12.14.37'
$TOTS_COMMIT      = '4a168f938958ff47f33c9eb34b567adc500f64d1'

$URL_LALUNE_ZIP     = "https://github.com/$REPO_LALUNE/releases/latest/download/LaLune-Windows.zip"
$URL_BACKEND_ZIP    = "https://github.com/$REPO_LALUNE/releases/latest/download/Backend-Windows.zip"
$URL_CSQTT_EXE      = "https://github.com/$REPO_CSQTT/releases/download/$CSQTT_RELEASE/client-windows-x86_64.exe"
$URL_CSQTT_219_EXE  = "https://github.com/$REPO_CSQTT/releases/download/$CSQTT219_RELEASE/client-windows-x86_64.exe"
$URL_CSQTTR_EXE     = "https://github.com/$REPO_CSQTTR/releases/download/$CSQTTR_RELEASE/client-windows-x86_64.exe"
$URL_ICON           = "https://raw.githubusercontent.com/$REPO_LALUNE/refs/heads/main/icon.ico"
$URL_WINTUN_ZIP     = "https://endlad2.github.io/wintun.zip"
$URL_TOTS_ZIP       = "https://github.com/Endlad2/ToTS/releases/download/$TOTS_RELEASE/tots-client-x86_64-pc-windows-msvc.zip"

$APPDATA_DIR  = Join-Path $env:APPDATA '.la-lune'
$APP_DIR      = Join-Path $APPDATA_DIR 'app'
$TEMP_DIR     = Join-Path $env:TEMP '.la-lune_downloader'
$LAUNCHER_EXE = Join-Path $APP_DIR 'LaLune.exe'
$ICON_PATH    = Join-Path $APPDATA_DIR 'icon.ico'

function Write-Step  { param($m) Write-Host "[*] $m"  -ForegroundColor Cyan }
function Write-Ok    { param($m) Write-Host "[+] $m"  -ForegroundColor Green }
function Write-Warn  { param($m) Write-Host "[!] $m"  -ForegroundColor Yellow }
function Write-Fail  { param($m) Write-Host "[-] $m"  -ForegroundColor Red }

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Download-File {
    param(
        [Parameter(Mandatory=$true)][string]$Url,
        [Parameter(Mandatory=$true)][string]$Dest
    )
    $dir = Split-Path -Parent $Dest
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    if (Test-Path -LiteralPath $Dest) {
        Write-Host "    already present: $([System.IO.Path]::GetFileName($Dest))" -ForegroundColor DarkGray
        return
    }
    Write-Host "    downloading: $Url" -ForegroundColor DarkGray
    $tmp = "$Dest.part"
    try {
        Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing -TimeoutSec 120
        Move-Item -LiteralPath $tmp -Destination $Dest -Force
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        throw "Не удалось скачать $Url : $($_.Exception.Message)"
    }
}

function Get-Sha256 {
    param([Parameter(Mandatory=$true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Download-Verified {
    param(
        [Parameter(Mandatory=$true)][string]$Url,
        [Parameter(Mandatory=$true)][string]$Dest,
        [Parameter(Mandatory=$true)][string]$Sha
    )
    if (Test-Path -LiteralPath $Dest) {
        if ((Get-Sha256 $Dest) -eq $Sha) {
            Write-Host "    already present: $([System.IO.Path]::GetFileName($Dest))" -ForegroundColor DarkGray
            return
        }
        Remove-Item -LiteralPath $Dest -Force
    }
    Download-File -Url $Url -Dest $Dest
    if ((Get-Sha256 $Dest) -ne $Sha) {
        Remove-Item -LiteralPath $Dest -Force -ErrorAction SilentlyContinue
        throw "SHA-256 mismatch for $Url"
    }
}

function Get-CoreSha {
    param([Parameter(Mandatory=$true)][string]$Name)
    switch ($Name) {
        'csqtt-windows-x86_64.exe'       { return 'aa7668d6702a6c35f8f6cef89e4a95524c636ccd22d03aab9d231edcf4317f88' }
        'csqtt219-windows-x86_64.exe'    { return '8a0edfcb1008ac36241f06ece1fbcb2c1491007c9f75ea470f2e05e85d360f9c' }
        'csqttr-windows-x86_64.exe'      { return '2079a5af7bf51f449856e60e395f5cc47794cbef94bb2062d2a9e69755a9e84a' }
        'tots-client-x86_64-pc-windows-msvc.zip' { return '12fc67b27661a1934e0f9f15bc2a3bc3ac598cb181bc8a91242f8d91dd4a36c7' }
        default { throw "No pinned SHA-256 for $Name" }
    }
}

function Extract-WintunDll {
    param(
        [Parameter(Mandatory=$true)][string]$ZipPath,
        [Parameter(Mandatory=$true)][string]$DestDir
    )
    Write-Step "Извлекаю wintun.dll из $([System.IO.Path]::GetFileName($ZipPath))"
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $entry = $zip.Entries | Where-Object {
            $_.FullName -match '[\\/]amd64[\\/]wintun\.dll$' -and $_.Length -gt 0
        } | Select-Object -First 1
        if (-not $entry) {
            $entry = $zip.Entries | Where-Object {
                $_.FullName -match 'wintun\.dll$' -and $_.FullName -match 'amd64'
            } | Select-Object -First 1
        }
        if (-not $entry) {
            $entry = $zip.Entries | Where-Object { $_.FullName -match 'wintun\.dll$' } | Select-Object -First 1
        }
        if (-not $entry) { throw "wintun.dll не найден внутри $ZipPath" }
        $dest = Join-Path $DestDir 'wintun.dll'
        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $true)
        Write-Ok "wintun.dll → $dest"
    } finally { $zip.Dispose() }
}

function Expand-ZipOverwrite {
    param(
        [Parameter(Mandatory=$true)][string]$ZipPath,
        [Parameter(Mandatory=$true)][string]$DestDir
    )
    if (-not (Test-Path -LiteralPath $DestDir)) {
        New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName -replace '/', '\'
            $name = $name.TrimStart('\')
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            if ($name.EndsWith('\') -or $entry.Length -eq 0 -and $name.EndsWith('/')) {
                $d = Join-Path $DestDir $name.TrimEnd('\')
                if (-not (Test-Path -LiteralPath $d)) {
                    New-Item -ItemType Directory -Force -Path $d | Out-Null
                }
                continue
            }
            $target = Join-Path $DestDir $name
            $parent = Split-Path -Parent $target
            if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                New-Item -ItemType Directory -Force -Path $parent | Out-Null
            }
            if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
        }
    } finally { $zip.Dispose() }
}

function Extract-TotsClient {
    param(
        [Parameter(Mandatory=$true)][string]$ZipPath,
        [Parameter(Mandatory=$true)][string]$DestDir
    )
    Write-Step "Извлекаю tots-client.exe из $([System.IO.Path]::GetFileName($ZipPath))"
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $entry = $zip.Entries | Where-Object { $_.FullName -match '(^|[\\/])tots-client\.exe$' } | Select-Object -First 1
        if (-not $entry) { throw "tots-client.exe не найден внутри $ZipPath" }
        $dest = Join-Path $DestDir 'tots-client.exe'
        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $true)
        $marker = $zip.GetEntry('LATEST.ToTS')
        if ($marker) {
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($marker, (Join-Path $DestDir 'LATEST.ToTS'), $true)
        }
        Write-Ok "ToTS → $dest"
    } finally { $zip.Dispose() }
}

function New-Shortcut {
    param(
        [Parameter(Mandatory=$true)][string]$LinkPath,
        [Parameter(Mandatory=$true)][string]$TargetPath,
        [Parameter(Mandatory=$true)][string]$IconPath,
        [string]$WorkingDir = '',
        [string]$Description = 'LaLune VPN Client'
    )
    $dir = Split-Path -Parent $LinkPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($LinkPath)
    $sc.TargetPath       = $TargetPath
    $sc.IconLocation     = "$IconPath,0"
    $sc.Description      = $Description
    if ($WorkingDir) { $sc.WorkingDirectory = $WorkingDir }
    $sc.Save()
    [System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell) | Out-Null
}

function Create-AllShortcuts {
    param(
        [Parameter(Mandatory=$true)][string]$TargetExe,
        [Parameter(Mandatory=$true)][string]$IconPath
    )
    $working = Split-Path -Parent $TargetExe
    $desktop = [Environment]::GetFolderPath('Desktop')
    $desktopLink = Join-Path $desktop 'LaLune.lnk'
    New-Shortcut -LinkPath $desktopLink -TargetPath $TargetExe -IconPath $IconPath -WorkingDir $working
    Write-Ok "Ярлык на рабочем столе: $desktopLink"

    $startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
    $startLink = Join-Path $startMenu 'LaLune.lnk'
    New-Shortcut -LinkPath $startLink -TargetPath $TargetExe -IconPath $IconPath -WorkingDir $working
    Write-Ok "Ярлык в меню Пуск: $startLink"
}

function Main {
    Write-Host ''
    Write-Host '========================================' -ForegroundColor Green
    Write-Host '     LaLune Installer (Windows)        ' -ForegroundColor Green
    Write-Host '     CSQTT + CSQTTR + ToTS           ' -ForegroundColor Green
    Write-Host '========================================' -ForegroundColor Green
    Write-Host ''

    if (-not (Test-Path -LiteralPath $TEMP_DIR)) {
        New-Item -ItemType Directory -Force -Path $TEMP_DIR | Out-Null
    }

    Write-Step 'Получаю файлы...'

    $laLuneZip       = Join-Path $TEMP_DIR 'LaLune-Windows.zip'
    $backendZip      = Join-Path $TEMP_DIR 'Backend-Windows.zip'
    $csqttExe        = Join-Path $TEMP_DIR 'client-windows-x86_64.exe'
    $csqtt219Exe     = Join-Path $TEMP_DIR 'csqtt-219.exe'
    $csqtt219Latest  = Join-Path $TEMP_DIR 'LATEST.CSQTT-2.1.9'
    $csqttrExe       = Join-Path $TEMP_DIR 'csqttr-windows-x86_64.exe'
    $csqttrLatest    = Join-Path $TEMP_DIR 'LATEST.CSQTTR'
    $csqttLatest     = Join-Path $TEMP_DIR 'LATEST.Csqtt'
    $iconFile        = Join-Path $TEMP_DIR 'icon.ico'
    $wintunZip       = Join-Path $TEMP_DIR 'wintun.zip'
    $totsZip         = Join-Path $TEMP_DIR 'tots-client-x86_64-pc-windows-msvc.zip'

    if ($ci) {
        Set-Content -LiteralPath $csqttLatest -Value $CSQTT_RELEASE -NoNewline -Encoding ascii
        Set-Content -LiteralPath $csqttrLatest -Value $CSQTTR_RELEASE -NoNewline -Encoding ascii
        Set-Content -LiteralPath $csqtt219Latest -Value $CSQTT219_RELEASE -NoNewline -Encoding ascii
        if (-not (Test-Path -LiteralPath $csqttrExe)) {
            Download-Verified -Url $URL_CSQTTR_EXE -Dest $csqttrExe -Sha (Get-CoreSha 'csqttr-windows-x86_64.exe')
        }
        if (-not (Test-Path -LiteralPath $totsZip)) {
            Download-Verified -Url $URL_TOTS_ZIP -Dest $totsZip -Sha (Get-CoreSha 'tots-client-x86_64-pc-windows-msvc.zip')
        }
        $missing = @()
        foreach ($f in @($laLuneZip, $backendZip, $csqttExe, $csqtt219Exe, $csqtt219Latest, $csqttrExe, $csqttrLatest, $csqttLatest, $iconFile, $wintunZip, $totsZip)) {
            if (-not (Test-Path -LiteralPath $f)) { $missing += $f }
        }
        if ($missing.Count -gt 0) {
            throw ("В $TEMP_DIR не хватает файлов:`n  " + ($missing -join "`n  "))
        }
        Write-Ok 'Все файлы найдены в CI-каталоге'
    } else {
        Download-File -Url $URL_LALUNE_ZIP    -Dest $laLuneZip
        Download-File -Url $URL_BACKEND_ZIP   -Dest $backendZip
        Download-Verified -Url $URL_CSQTT_EXE     -Dest $csqttExe -Sha (Get-CoreSha 'csqtt-windows-x86_64.exe')
        Download-Verified -Url $URL_CSQTT_219_EXE -Dest $csqtt219Exe -Sha (Get-CoreSha 'csqtt219-windows-x86_64.exe')
        Set-Content -LiteralPath $csqtt219Latest -Value $CSQTT219_RELEASE -NoNewline -Encoding ascii
        Download-Verified -Url $URL_CSQTTR_EXE -Dest $csqttrExe -Sha (Get-CoreSha 'csqttr-windows-x86_64.exe')
        Set-Content -LiteralPath $csqttLatest -Value $CSQTT_RELEASE -NoNewline -Encoding ascii
        Set-Content -LiteralPath $csqttrLatest -Value $CSQTTR_RELEASE -NoNewline -Encoding ascii
        Download-File -Url $URL_ICON          -Dest $iconFile
        Download-File -Url $URL_WINTUN_ZIP    -Dest $wintunZip
        Download-Verified -Url $URL_TOTS_ZIP -Dest $totsZip -Sha (Get-CoreSha 'tots-client-x86_64-pc-windows-msvc.zip')
        Write-Ok 'Все файлы скачаны'
    }

    Write-Step "Готовлю $APPDATA_DIR"
    if (-not (Test-Path -LiteralPath $APPDATA_DIR)) {
        New-Item -ItemType Directory -Force -Path $APPDATA_DIR | Out-Null
    }
    if (-not (Test-Path -LiteralPath $APP_DIR)) {
        New-Item -ItemType Directory -Force -Path $APP_DIR | Out-Null
    }

    # Иконка
    Write-Step 'Копирую иконку'
    $iconDest = Join-Path $APPDATA_DIR 'icon.ico'
    Copy-Item -LiteralPath $iconFile -Destination $iconDest -Force

    # UI
    Write-Step 'Распаковываю LaLune-Windows.zip'
    Expand-ZipOverwrite -ZipPath $laLuneZip -DestDir $APP_DIR

    # Backend
    Write-Step 'Распаковываю Backend-Windows.zip'
    Expand-ZipOverwrite -ZipPath $backendZip -DestDir $APPDATA_DIR

    # CSQTT core
    Write-Step 'Кладу CSQTT core'
    Copy-Item -LiteralPath $csqttExe -Destination (Join-Path $APPDATA_DIR 'csqtt-core.exe') -Force
    Copy-Item -LiteralPath $csqtt219Exe -Destination (Join-Path $APPDATA_DIR 'csqtt-219.exe') -Force

    # RoVS (pinned, verified)
    $rovsExe = Join-Path $TEMP_DIR "rovs-windows-x86_64-$ROVS_RELEASE.exe"
    Download-Verified -Url "https://github.com/Endlad2/RoVS/releases/download/$ROVS_RELEASE/client-windows-x86_64.exe" -Dest $rovsExe -Sha $ROVS_SHA
    Copy-Item -LiteralPath $rovsExe -Destination (Join-Path $APPDATA_DIR 'rovs-core.exe') -Force
    Set-Content -LiteralPath (Join-Path $APPDATA_DIR 'LATEST.RoVS') -Value $ROVS_RELEASE -NoNewline -Encoding ascii

    # CSQTTR core
    Copy-Item -LiteralPath $csqttrExe -Destination (Join-Path $APPDATA_DIR 'csqttr-core.exe') -Force

    # ToTS client
    Write-Step 'Кладу ToTS client'
    Extract-TotsClient -ZipPath $totsZip -DestDir $APPDATA_DIR
    Set-Content -LiteralPath (Join-Path $APPDATA_DIR 'LATEST.ToTS') -Value $TOTS_COMMIT -NoNewline -Encoding ascii

    # LATEST-версии
    Write-Step 'Кладу LATEST-файлы'
    if (Test-Path -LiteralPath $csqttLatest) {
        Copy-Item -LiteralPath $csqttLatest -Destination (Join-Path $APPDATA_DIR 'LATEST.Csqtt') -Force
    }
    Copy-Item -LiteralPath $csqtt219Latest -Destination (Join-Path $APPDATA_DIR 'LATEST.CSQTT-2.1.9') -Force
    Copy-Item -LiteralPath $csqttrLatest -Destination (Join-Path $APPDATA_DIR 'LATEST.CSQTTR') -Force

    # wintun.dll
    Extract-WintunDll -ZipPath $wintunZip -DestDir $APPDATA_DIR

    Write-Step 'Кладу ядро Jorey'
    $joreyZip = Join-Path $TEMP_DIR 'lalune-jorey-windows-x86_64.zip'
    $joreyMarker = Join-Path $TEMP_DIR 'LATEST.Jorey'
    $releaseUrl = "https://github.com/$REPO_LALUNE/releases/latest/download"
    Download-File -Url "$releaseUrl/lalune-jorey-windows-x86_64.zip" -Dest $joreyZip
    Download-File -Url "$releaseUrl/LATEST.Jorey" -Dest $joreyMarker
    $archive = [System.IO.Compression.ZipFile]::OpenRead($joreyZip)
    try {
        $binary = $archive.GetEntry('lalune-jorey.exe')
        if (-not $binary) { throw 'В архиве отсутствует lalune-jorey.exe' }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile(
            $binary, (Join-Path $APPDATA_DIR 'lalune-jorey.exe'), $true)
    } finally { $archive.Dispose() }
    Copy-Item -LiteralPath $joreyMarker -Destination (Join-Path $APPDATA_DIR 'LATEST.Jorey') -Force

    Write-Step 'Кладу ядро Soar'
    Download-File -Url "$releaseUrl/lalune-soar-windows-x86_64.exe" -Dest (Join-Path $TEMP_DIR 'lalune-soar.exe')
    Download-File -Url "$releaseUrl/LATEST.Soar" -Dest (Join-Path $TEMP_DIR 'LATEST.Soar')
    Copy-Item -LiteralPath (Join-Path $TEMP_DIR 'lalune-soar.exe') -Destination (Join-Path $APPDATA_DIR 'lalune-soar.exe') -Force
    Copy-Item -LiteralPath (Join-Path $TEMP_DIR 'LATEST.Soar') -Destination (Join-Path $APPDATA_DIR 'LATEST.Soar') -Force

    # Ярлыки
    Write-Step 'Создаю ярлыки'
    Create-AllShortcuts -TargetExe $LAUNCHER_EXE -IconPath $iconDest

    Write-Host ''
    Write-Host '========================================' -ForegroundColor Green
    Write-Host '  LaLune установлен!' -ForegroundColor Green
    Write-Host '========================================' -ForegroundColor Green
    Write-Host ''
}

try {
    Main
    exit 0
} catch {
    Write-Fail $_.Exception.Message
    Write-Host ''
    Write-Host 'Установка прервана.' -ForegroundColor Red
    exit 1
}
