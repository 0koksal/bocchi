# Bocchi Uninstaller Script
# Usage: irm https://raw.githubusercontent.com/0koksal/bocchi/main/uninstall.ps1 | iex
#
# Removes Bocchi and its data. WadAlign, Bocchi's injection backend, ships
# inside Bocchi itself, so uninstalling Bocchi also removes it.

param()

try {
    Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process -Force -ErrorAction SilentlyContinue
} catch {}

Write-Host "Bocchi Uninstaller" -ForegroundColor Cyan
Write-Host ""

# Step 1: Kill Bocchi if running
$bocchiProcess = Get-Process -Name "Bocchi" -ErrorAction SilentlyContinue
if ($bocchiProcess) {
    Write-Host "Stopping Bocchi..." -ForegroundColor Yellow
    $bocchiProcess | Stop-Process -Force
    Start-Sleep -Seconds 2
    Write-Host "  Bocchi stopped." -ForegroundColor Green
}

# Step 2: Run the NSIS uninstaller if found
Write-Host "Searching for Bocchi installation..." -ForegroundColor Yellow

# Default install folders. Program Files (x86) only exists on 64-bit Windows,
# so an empty variable must not turn into a path at the root of the drive.
$defaultInstallDirs = @()
if ($env:LOCALAPPDATA) { $defaultInstallDirs += (Join-Path $env:LOCALAPPDATA 'Programs\Bocchi') }
if ($env:ProgramFiles) { $defaultInstallDirs += (Join-Path $env:ProgramFiles 'Bocchi') }
if (${env:ProgramFiles(x86)}) { $defaultInstallDirs += (Join-Path ${env:ProgramFiles(x86)} 'Bocchi') }

function Get-BocchiUninstaller {
    # Add/Remove Programs knows the real folder, including one chosen during
    # setup (the installer lets users change it).
    $uninstallRoots = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $uninstallRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($entry in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) {
            $props = Get-ItemProperty -LiteralPath $entry.PSPath -ErrorAction SilentlyContinue
            if (-not $props -or $props.DisplayName -notmatch '^Bocchi\b' -or -not $props.UninstallString) { continue }

            $exe = $props.UninstallString.Trim()
            if ($exe -match '^"([^"]+)"') { $exe = $Matches[1] }
            if ((Split-Path -Leaf $exe) -eq 'Uninstall Bocchi.exe' -and (Test-Path -LiteralPath $exe)) {
                return $exe
            }
        }
    }

    foreach ($dir in $defaultInstallDirs) {
        $exe = Join-Path $dir 'Uninstall Bocchi.exe'
        if (Test-Path -LiteralPath $exe) { return $exe }
    }
    return $null
}

$uninstallerPath = Get-BocchiUninstaller

if ($uninstallerPath) {
    $installDir = Split-Path -Parent $uninstallerPath
    Write-Host "  Found uninstaller at: $uninstallerPath" -ForegroundColor Green
    Write-Host "  Running uninstaller..." -ForegroundColor Cyan
    try {
        Start-Process -FilePath $uninstallerPath -ArgumentList "/S" -Wait -ErrorAction Stop

        # An NSIS uninstaller relaunches itself from %TEMP%, so -Wait returns
        # before the real work is done. Wait for Bocchi.exe to go before the
        # cleanup below deletes folders the uninstaller is still working in.
        $deadline = (Get-Date).AddSeconds(90)
        while ((Test-Path -LiteralPath (Join-Path $installDir 'Bocchi.exe')) -and
               (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 500
        }

        if (Test-Path -LiteralPath (Join-Path $installDir 'Bocchi.exe')) {
            Write-Host "  Bocchi is still installed at $installDir." -ForegroundColor Red
        } else {
            Write-Host "  Uninstaller completed." -ForegroundColor Green
        }
    } catch {
        Write-Host "  Uninstaller error: $_" -ForegroundColor Red
    }
} else {
    Write-Host "  No NSIS uninstaller found, skipping." -ForegroundColor Yellow
}

# Step 3: Remove all Bocchi data and leftover folders
Write-Host ""
Write-Host "Cleaning up all Bocchi files..." -ForegroundColor Yellow

$allPaths = @(
    "$env:APPDATA\bocchi",
    "$env:LOCALAPPDATA\bocchi",
    "$env:LOCALAPPDATA\bocchi-updater",
    "$env:TEMP\bocchi"
) + $defaultInstallDirs

# -LiteralPath so a [ or ] in the Windows user name is not read as a wildcard.
foreach ($path in $allPaths) {
    if (Test-Path -LiteralPath $path) {
        try {
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
            Write-Host "  Removed: $path" -ForegroundColor Green
        } catch {
            Write-Host "  Failed to remove: $path - $_" -ForegroundColor Red
        }
    }
}

# Step 5: Remove registry entries
Write-Host ""
Write-Host "Cleaning up registry entries..." -ForegroundColor Yellow

$registryPaths = @(
    "HKCU:\Software\bocchi",
    "HKCU:\Software\Bocchi",
    "HKLM:\Software\bocchi",
    "HKLM:\Software\Bocchi",
    "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\bocchi",
    "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\bocchi",
    "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\bocchi"
)

foreach ($regPath in $registryPaths) {
    if (Test-Path -LiteralPath $regPath) {
        try {
            Remove-Item -LiteralPath $regPath -Recurse -Force -ErrorAction Stop
            Write-Host "  Removed: $regPath" -ForegroundColor Green
        } catch {
            Write-Host "  Failed to remove: $regPath - $_" -ForegroundColor Red
        }
    }
}

# Remove startup registry entry if present
$startupKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
$startupValue = Get-ItemProperty -Path $startupKey -Name "Bocchi" -ErrorAction SilentlyContinue
if ($startupValue) {
    try {
        Remove-ItemProperty -Path $startupKey -Name "Bocchi" -Force
        Write-Host "  Removed startup entry." -ForegroundColor Green
    } catch {
        Write-Host "  Failed to remove startup entry: $_" -ForegroundColor Red
    }
}

Write-Host ""
Write-Host "Bocchi has been completely removed from your PC." -ForegroundColor Cyan
Write-Host ""
Write-Host "Press any key to exit..." -ForegroundColor Gray
$null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
