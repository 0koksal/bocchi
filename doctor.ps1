# Bocchi Doctor - PC diagnostics for Bocchi
#
# Read-only by default. Pass -Fix to remove the RUNASADMIN compatibility flags
# that cause LEAGUE_ELEVATED / WINDOWS_ADMIN_SHELL errors.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\doctor.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\doctor.ps1 -Fix
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\doctor.ps1 -Fix -Yes
#
# From the internet (read-only):
#   irm https://raw.githubusercontent.com/0koksal/bocchi/main/doctor.ps1 | iex
#
# From the internet with -Fix:
#   & ([scriptblock]::Create((irm https://raw.githubusercontent.com/0koksal/bocchi/main/doctor.ps1))) -Fix

[CmdletBinding()]
param(
    [switch]$Fix,
    [switch]$Yes
)

$ErrorActionPreference = 'SilentlyContinue'

# Use TLS 1.2 for the connectivity checks. Windows PowerShell 5.1 otherwise
# still offers TLS 1.0 to GitHub on some machines.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$script:DoctorVersion = '1.3'
$script:Results = New-Object System.Collections.ArrayList
$script:SeenFixes = New-Object System.Collections.ArrayList
$script:NativeAvailable = $false
$script:League = $null
$script:LeagueElevationFixed = $false
$script:InjectionMethod = 'wadalign'
$script:UacDisabled = $false
$script:BuiltinAdmin = $false
$script:AppVcRedistMissing = $false
$script:BocchiData = Join-Path $env:APPDATA 'bocchi'

function Add-Section {
    param([string]$Name)
    Write-Host ''
    Write-Host ("--- $Name " + ('-' * [Math]::Max(0, 55 - $Name.Length))) -ForegroundColor DarkCyan
}

function Add-Result {
    param(
        [ValidateSet('OK', 'INFO', 'WARN', 'FAIL')][string]$Status,
        [string]$Area,
        [string]$Title,
        [string[]]$Detail = @(),
        [string]$FixText = '',
        [string]$Tag = ''
    )

    $null = $script:Results.Add([pscustomobject]@{
        Status = $Status
        Area   = $Area
        Title  = $Title
        Detail = $Detail
        Fix    = $FixText
        Tag    = $Tag
    })

    $tag = @{ OK = ' OK '; INFO = 'INFO'; WARN = 'WARN'; FAIL = 'FAIL' }[$Status]
    $color = @{ OK = 'Green'; INFO = 'Gray'; WARN = 'Yellow'; FAIL = 'Red' }[$Status]

    Write-Host ('[{0}] {1,-19} {2}' -f $tag, $Area, $Title) -ForegroundColor $color
    foreach ($line in $Detail) {
        if ($line) { Write-Host ('        ' + $line) -ForegroundColor DarkGray }
    }
    if ($FixText -and ($Status -eq 'WARN' -or $Status -eq 'FAIL')) {
        Write-Host ('        Fix: ' + $FixText) -ForegroundColor Cyan
        if ($script:SeenFixes -notcontains $FixText) {
            $null = $script:SeenFixes.Add($FixText)
        }
    }
}

function Test-IsAdmin {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Get-RegValue {
    param([string]$Path, [string]$Name)
    try {
        $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
        return $item.$Name
    } catch {
        return $null
    }
}

function Read-JsonFile {
    param([string]$Path)
    try {
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
            if ($raw) { return ($raw | ConvertFrom-Json) }
        }
    } catch {}
    return $null
}

function Get-FileVersion {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        return (Get-Item -LiteralPath $Path).VersionInfo.FileVersion
    } catch {
        return $null
    }
}

function Get-BaseName {
    param([string]$Path)
    if (-not $Path) { return '' }
    $parts = $Path -split '[\\/]'
    return $parts[$parts.Length - 1]
}

function Get-Sha256 {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    } catch {
        return $null
    }
}

function Get-NormalizedPath {
    param([string]$Path)
    if (-not $Path) { return '' }
    $p = $Path.Trim().Trim('"')
    try { $p = [IO.Path]::GetFullPath($p) } catch {}
    $p = $p -replace '/', '\'
    return $p.TrimEnd('\').ToLowerInvariant()
}

function Test-IsWritable {
    param([string]$Path)
    if (-not $Path) { return $null }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $null }
    $probe = Join-Path $Path ('.bocchi-doctor-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($probe, 'bocchi')
        return $true
    } catch {
        return $false
    } finally {
        if (Test-Path -LiteralPath $probe) {
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-FreeGB {
    param([string]$Path)
    try {
        $qualifier = Split-Path -Qualifier $Path -ErrorAction Stop
        $name = $qualifier.TrimEnd(':')
        $drive = Get-PSDrive -Name $name -ErrorAction Stop
        if ($null -eq $drive.Free) { return $null }
        return [Math]::Round(($drive.Free / 1GB), 1)
    } catch {
        return $null
    }
}

function Test-CloudPath {
    param([string]$Path)
    if (-not $Path) { return $null }
    foreach ($token in @('OneDrive', 'Dropbox', 'iCloudDrive', 'iCloud Drive', 'Google Drive', 'GoogleDrive', 'Box', 'pCloud')) {
        if ($Path -like "*$token*") { return $token }
    }
    return $null
}

function Test-OfflineAttribute {
    param([string]$Path)
    try {
        $attrs = [IO.File]::GetAttributes($Path)
        if (($attrs -band [IO.FileAttributes]::Offline) -ne 0) { return 'Offline' }
        if (([int]$attrs -band 0x400000) -ne 0) { return 'RecallOnDataAccess' }
    } catch {}
    return $null
}

function Test-HttpEndpoint {
    param([string]$Url)
    try {
        $null = Invoke-WebRequest -Uri $Url -UseBasicParsing -Method Head -TimeoutSec 8 -ErrorAction Stop
        return $true
    } catch {
        # Any HTTP response means the endpoint is reachable; only DNS/TLS/timeout
        # failures leave no response object.
        if ($_.Exception.Response) { return $true }
        return $false
    }
}

function Get-CompatLayers {
    $roots = @(
        [pscustomobject]@{ Key = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'; Label = 'HKCU' },
        [pscustomobject]@{ Key = 'HKCU:\Software\WOW6432Node\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'; Label = 'HKCU (32-bit view)' },
        [pscustomobject]@{ Key = 'HKLM:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'; Label = 'HKLM' },
        [pscustomobject]@{ Key = 'HKLM:\Software\WOW6432Node\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'; Label = 'HKLM (32-bit view)' }
    )

    $entries = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root.Key)) { continue }
        $props = $null
        try { $props = Get-ItemProperty -LiteralPath $root.Key -ErrorAction Stop } catch { continue }
        if (-not $props) { continue }
        foreach ($prop in $props.PSObject.Properties) {
            if ($prop.Name -in @('PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider')) { continue }
            $entries += [pscustomobject]@{
                Root   = $root.Label
                Key    = $root.Key
                Exe    = $prop.Name
                Layers = [string]$prop.Value
                Base   = Get-BaseName $prop.Name
            }
        }
    }
    return @($entries)
}

# Returns a compatibility layers value without RUNASADMIN, or '' when only the
# "~" / "$" markers would be left (the value can then be deleted).
function Get-LayersWithoutRunAs {
    param([string]$Layers)
    $tokens = @(([string]$Layers).Trim() -split '\s+' | Where-Object { $_ -and $_ -notmatch '^(?i)RUNASADMIN$' })
    if (-not ($tokens | Where-Object { $_ -notin @('~', '$') })) { return '' }
    return ($tokens -join ' ')
}

function Get-IfeoDebuggers {
    $targets = @(
        'League of Legends.exe',
        'LeagueClient.exe',
        'LeagueClientUx.exe',
        'LeagueClientUxRender.exe',
        'RiotClientServices.exe',
        'RiotClientUx.exe',
        'RiotClientUxRender.exe',
        'Bocchi.exe',
        'mod-tools.exe'
    )

    $roots = @(
        [pscustomobject]@{ Key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'; Label = 'HKLM' },
        [pscustomobject]@{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'; Label = 'HKLM (32-bit view)' }
    )

    $entries = @()
    $seen = @{}
    foreach ($root in $roots) {
        foreach ($target in $targets) {
            $debugger = Get-RegValue (Join-Path $root.Key $target) 'Debugger'
            if (-not $debugger) { continue }
            $key = ($target + '|' + [string]$debugger).ToLowerInvariant()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $entries += [pscustomobject]@{
                Root     = $root.Label
                Exe      = $target
                Debugger = [string]$debugger
            }
        }
    }
    return @($entries)
}

function Get-AuthenticodeStatus {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
        if (-not $signature) { return $null }
        return [pscustomobject]@{
            Status = [string]$signature.Status
            Signer = if ($signature.SignerCertificate) { [string]$signature.SignerCertificate.Subject } else { '' }
        }
    } catch {
        return $null
    }
}

function Get-RunningProcesses {
    param([string[]]$Names)
    $list = @()
    foreach ($name in $Names) {
        $list += @(Get-Process -Name $name -ErrorAction SilentlyContinue)
    }
    return @($list | Sort-Object Id -Unique)
}

function Get-ElevationOfProcess {
    param([int]$Id)
    if (-not $script:NativeAvailable) { return $null }
    try {
        $result = [BocchiDoctorNative]::IsElevated($Id)
    } catch {
        return $null
    }
    if ($result -eq 1) { return $true }
    if ($result -eq 0) { return $false }
    return $null
}

function Add-ProcessCheck {
    param(
        [string]$Area,
        [string]$Label,
        [string[]]$Names,
        [string]$ElevatedStatus = 'FAIL',
        [string]$ElevatedFix = ''
    )

    $procs = @(Get-RunningProcesses $Names)
    if ($procs.Count -eq 0) {
        Add-Result 'INFO' $Area "$Label is not running" @()
        return
    }

    $elevated = @()
    $normal = @()
    $unknown = @()

    foreach ($proc in $procs) {
        $level = Get-ElevationOfProcess -Id $proc.Id
        $text = "$($proc.ProcessName) (PID $($proc.Id))"
        if ($level -eq $true) {
            $elevated += $text
        } elseif ($level -eq $false) {
            $normal += $text
        } else {
            $unknown += $text
        }
    }

    if ($elevated.Count -gt 0) {
        Add-Result $ElevatedStatus $Area "$Label is running as administrator" $elevated $ElevatedFix
    } elseif ($normal.Count -eq 0 -and $unknown.Count -gt 0) {
        Add-Result 'WARN' $Area "Could not read the elevation level of $Label" $unknown 'Run this script as administrator to read other processes, or check Task Manager > Details and add the "Elevated" column.'
    } else {
        Add-Result 'OK' $Area "$Label is running normally" @("$($normal.Count) process(es) checked; none elevated")
    }
}

# Process elevation probe. OpenProcessToken + TokenElevation works without a
# manifest and without loading any extra module.
if (-not ('BocchiDoctorNative' -as [type])) {
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class BocchiDoctorNative
{
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inherit, int pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(IntPtr token, int infoClass, out int info, int len, out int retLen);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);

    public static int IsElevated(int pid)
    {
        IntPtr process = OpenProcess(0x1000, false, pid);
        if (process == IntPtr.Zero) return -1;

        IntPtr token = IntPtr.Zero;
        try
        {
            if (!OpenProcessToken(process, 0x0008, out token)) return -1;

            int info;
            int ret;
            if (!GetTokenInformation(token, 20, out info, 4, out ret)) return -1;
            return info != 0 ? 1 : 0;
        }
        finally
        {
            if (token != IntPtr.Zero) CloseHandle(token);
            CloseHandle(process);
        }
    }
}
'@
        $script:NativeAvailable = $true
    } catch {
        $script:NativeAvailable = $false
    }
}

# Reads the integrity level and user RID of the Windows shell (explorer.exe).
# Rose uses the same check because an elevated shell makes every program it
# starts run as administrator, even when Bocchi itself is not elevated.
if (-not ('BocchiDoctorShell' -as [type])) {
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class BocchiDoctorShell
{
    [DllImport("user32.dll")]
    private static extern IntPtr GetShellWindow();

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inherit, int pid);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(IntPtr token, int infoClass, IntPtr info, int len, out int retLen);

    [DllImport("advapi32.dll")]
    private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

    [DllImport("advapi32.dll")]
    private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint index);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);

    public static string GetShellAccount()
    {
        IntPtr hwnd = GetShellWindow();
        if (hwnd == IntPtr.Zero) return null;

        uint pid;
        GetWindowThreadProcessId(hwnd, out pid);
        if (pid == 0) return null;

        IntPtr process = OpenProcess(0x1000, false, (int)pid);
        if (process == IntPtr.Zero) return null;

        IntPtr token = IntPtr.Zero;
        try
        {
            if (!OpenProcessToken(process, 0x0008, out token)) return null;

            int integrity = GetSidLastRid(token, 25);
            int user = GetSidLastRid(token, 1);
            if (integrity < 0 || user < 0) return null;

            return pid.ToString() + ";" + integrity.ToString() + ";" + user.ToString();
        }
        finally
        {
            if (token != IntPtr.Zero) CloseHandle(token);
            CloseHandle(process);
        }
    }

    private static int GetSidLastRid(IntPtr token, int infoClass)
    {
        int size;
        GetTokenInformation(token, infoClass, IntPtr.Zero, 0, out size);
        if (size <= 0) return -1;

        IntPtr buffer = Marshal.AllocHGlobal(size);
        try
        {
            int returned;
            if (!GetTokenInformation(token, infoClass, buffer, size, out returned)) return -1;

            IntPtr sid = Marshal.ReadIntPtr(buffer);
            if (sid == IntPtr.Zero) return -1;

            byte count = Marshal.ReadByte(GetSidSubAuthorityCount(sid));
            if (count == 0) return -1;

            IntPtr sub = GetSidSubAuthority(sid, (uint)(count - 1));
            if (sub == IntPtr.Zero) return -1;

            return Marshal.ReadInt32(sub);
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }
}
'@
    } catch {}
}

function Get-ShellAccount {
    try {
        $raw = [BocchiDoctorShell]::GetShellAccount()
        if (-not $raw) { return $null }
        $parts = $raw -split ';'
        if ($parts.Count -ne 3) { return $null }
        $integrity = [int]$parts[1]
        $userRid = [int]$parts[2]
        return [pscustomobject]@{
            Pid                  = [int]$parts[0]
            Integrity            = $integrity
            UserRid              = $userRid
            Elevated             = ($integrity -ge 0x3000)
            BuiltinAdministrator = ($userRid -eq 500)
        }
    } catch {
        return $null
    }
}

function Find-LeagueGamePath {
    param([string]$SettingsGamePath)

    $candidates = New-Object System.Collections.ArrayList

    if ($SettingsGamePath) {
        [void]$candidates.Add([pscustomobject]@{ Path = $SettingsGamePath; Source = 'Bocchi settings' })
    }

    $registryCandidates = @(
        [pscustomobject]@{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Riot Games\League of Legends'; Source = 'Riot Games registry' },
        [pscustomobject]@{ Key = 'HKLM:\SOFTWARE\Riot Games\League of Legends'; Source = 'Riot Games registry' },
        [pscustomobject]@{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Riot Games, Inc.\League of Legends'; Source = 'Riot Games Inc. registry' },
        [pscustomobject]@{ Key = 'HKLM:\SOFTWARE\Riot Games, Inc.\League of Legends'; Source = 'Riot Games Inc. registry' }
    )

    foreach ($reg in $registryCandidates) {
        $location = Get-RegValue $reg.Key 'InstallLocation'
        if ($location) {
            [void]$candidates.Add([pscustomobject]@{ Path = ([string]$location); Source = $reg.Source })
        }
    }

    foreach ($uninstallKey in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\League of Legends',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\League of Legends'
    )) {
        $props = Get-ItemProperty -LiteralPath $uninstallKey -ErrorAction SilentlyContinue
        if (-not $props) { continue }
        if ($props.InstallLocation) {
            [void]$candidates.Add([pscustomobject]@{ Path = ([string]$props.InstallLocation); Source = 'Add/Remove Programs' })
        }
        if ($props.DisplayIcon) {
            $icon = [string]$props.DisplayIcon
            if ($icon -match '^"([^"]+)"') { $icon = $Matches[1] } else { $icon = ($icon -split ',')[0].Trim() }
            $dir = Split-Path -Parent $icon
            if ($dir) {
                [void]$candidates.Add([pscustomobject]@{ Path = $dir; Source = 'Add/Remove Programs icon' })
            }
        }
    }

    foreach ($drive in @('C:', 'D:', 'E:')) {
        [void]$candidates.Add([pscustomobject]@{ Path = "$drive\Riot Games\League of Legends"; Source = 'common install folder' })
        [void]$candidates.Add([pscustomobject]@{ Path = "$drive\Program Files\Riot Games\League of Legends"; Source = 'common install folder' })
    }

    foreach ($candidate in $candidates) {
        $path = ([string]$candidate.Path).Trim().Trim('"').TrimEnd('\')
        if (-not $path) { continue }

        if (Test-Path -LiteralPath (Join-Path $path 'League of Legends.exe')) {
            return [pscustomobject]@{
                GamePath = $path
                Root     = (Split-Path -Parent $path)
                Source   = $candidate.Source
            }
        }

        $game = Join-Path $path 'Game'
        if (Test-Path -LiteralPath (Join-Path $game 'League of Legends.exe')) {
            return [pscustomobject]@{
                GamePath = $game
                Root     = $path
                Source   = $candidate.Source
            }
        }
    }

    return $null
}

# ---------------------------------------------------------------------------
# Header
# ---------------------------------------------------------------------------

Write-Host ''
Write-Host 'Bocchi Doctor' -ForegroundColor Cyan
Write-Host "Diagnostics for Bocchi and WadAlign - version $($script:DoctorVersion)" -ForegroundColor DarkGray
Write-Host 'Read-only by default. Pass -Fix to remove RUNASADMIN compatibility flags.' -ForegroundColor DarkGray

$isAdmin = Test-IsAdmin

# ---------------------------------------------------------------------------
# System
# ---------------------------------------------------------------------------

Add-Section 'System'

$osInfo = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
$build = 0
if ($osInfo -and $osInfo.CurrentBuildNumber) { $build = [int]$osInfo.CurrentBuildNumber }

if ($build -gt 0) {
    $ubr = 0
    if ($osInfo.PSObject.Properties['UBR']) { $ubr = [int]$osInfo.UBR }
    $product = [string]$osInfo.ProductName
    $release = [string]$osInfo.DisplayVersion
    $osText = "$product $release (build $build.$ubr)"

    if ($build -lt 19045 -or $build -eq 22000) {
        Add-Result 'FAIL' 'Windows' $osText @() 'Run Windows Update until you are on Windows 10 22H2 (build 19045) or a current Windows 11 build, then reboot.'
    } else {
        Add-Result 'OK' 'Windows' $osText
    }
} else {
    Add-Result 'INFO' 'Windows' 'Could not read the Windows build number'
}

$architecture = $env:PROCESSOR_ARCHITECTURE
if ($architecture -eq 'AMD64') {
    Add-Result 'OK' 'Architecture' '64-bit Windows (AMD64)'
} elseif ($architecture -eq 'ARM64') {
    Add-Result 'WARN' 'Architecture' 'ARM64 Windows' @() 'Bocchi is a x64 application. It can run under emulation, but injection may fail. Use an x64 PC if possible.'
} else {
    Add-Result 'FAIL' 'Architecture' "Unsupported architecture: $architecture" @() 'Bocchi requires 64-bit Windows.'
}

$enableLua = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'EnableLUA'
if ($null -eq $enableLua -or [int]$enableLua -ne 0) {
    Add-Result 'OK' 'User Account Control' 'Enabled'
} else {
    $script:UacDisabled = $true
    Add-Result 'FAIL' 'User Account Control' 'UAC is disabled, so every process runs elevated' @() 'Turn UAC back on: Start > "Change User Account Control settings" > set it to the default level, then reboot. An elevated League cannot be injected.'
}

try {
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if ($currentSid -match '-500$') {
        $script:BuiltinAdmin = $true
        Add-Result 'WARN' 'Account' 'Built-in Administrator account detected' @() 'UAC does not filter this account, so every process runs elevated. Create a normal administrator account and use it for League and Bocchi.'
    }
} catch {}

# The patcher refuses to work when the process chain is elevated. Checking the
# shell catches "everything runs as administrator" even when this script itself
# is started normally (Rose does the same through explorer.exe's token).
$shellAccount = Get-ShellAccount
if ($shellAccount) {
    if ($shellAccount.Elevated) {
        if ($shellAccount.BuiltinAdministrator) {
            Add-Result 'INFO' 'Windows shell' 'explorer.exe runs elevated, as expected on the built-in Administrator account'
        } elseif ($script:UacDisabled) {
            Add-Result 'INFO' 'Windows shell' 'explorer.exe runs elevated, as expected with UAC disabled'
        } else {
            Add-Result 'WARN' 'Windows shell' 'explorer.exe runs as administrator' @('Programs started from the desktop, including League and Bocchi, inherit that elevation.') 'Sign out and sign in normally. If explorer.exe still runs elevated, check the shell replacement and Task Scheduler startup entries, or use a regular administrator account.'
        }
    } else {
        Add-Result 'OK' 'Windows shell' 'explorer.exe runs normally (not elevated)'
    }
} else {
    Add-Result 'INFO' 'Windows shell' 'Could not read the integrity level of explorer.exe'
}

$longPaths = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' 'LongPathsEnabled'
if ($null -ne $longPaths -and [int]$longPaths -eq 1) {
    Add-Result 'OK' 'Long paths' 'Enabled'
} else {
    Add-Result 'WARN' 'Long paths' 'Disabled (260-character path limit)' @() 'Mods in deeply nested folders can fail to extract. Run this in an elevated Command Prompt, then reboot: reg add "HKLM\SYSTEM\CurrentControlSet\Control\FileSystem" /v LongPathsEnabled /t REG_DWORD /d 1 /f'
}

$systemFreeGB = Get-FreeGB $env:SystemDrive
if ($null -ne $systemFreeGB) {
    if ($systemFreeGB -lt 2) {
        Add-Result 'WARN' 'Disk space' "$env:SystemDrive has only $systemFreeGB GB free" @() 'Free up space on the Windows drive. Overlay building needs temporary disk space.'
    } else {
        Add-Result 'OK' 'Disk space' "$env:SystemDrive has $systemFreeGB GB free"
    }
}

$tempWritable = Test-IsWritable $env:TEMP
if ($tempWritable -eq $true) {
    Add-Result 'OK' 'Temp folder' "$env:TEMP is writable"
} elseif ($tempWritable -eq $false) {
    Add-Result 'FAIL' 'Temp folder' "$env:TEMP is not writable" @() 'Clear %TEMP% or fix its permissions. Bocchi needs a writable temp folder.'
} else {
    Add-Result 'INFO' 'Temp folder' "$env:TEMP was not found"
}

if ($isAdmin) {
    Add-Result 'INFO' 'Script access' 'Running as administrator' @('Only needed to remove HKLM entries. Bocchi and League should still run normally.')
} else {
    Add-Result 'INFO' 'Script access' 'Running as a normal user' @('HKLM compatibility entries can only be removed from an elevated prompt.')
}

# ---------------------------------------------------------------------------
# Internet
# ---------------------------------------------------------------------------

Add-Section 'Internet'

$proxyEnable = Get-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' 'ProxyEnable'
if ($proxyEnable -eq 1) {
    $proxyServer = Get-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' 'ProxyServer'
    Add-Result 'INFO' 'Proxy' "A system proxy is enabled: $proxyServer"
}

$endpoints = @(
    [pscustomobject]@{ Name = 'GitHub'; Url = 'https://github.com' },
    [pscustomobject]@{ Name = 'GitHub API'; Url = 'https://api.github.com' },
    [pscustomobject]@{ Name = 'GitHub raw content'; Url = 'https://raw.githubusercontent.com' }
)

$reachable = @()
$unreachable = @()
foreach ($endpoint in $endpoints) {
    if (Test-HttpEndpoint $endpoint.Url) {
        $reachable += $endpoint.Name
    } else {
        $unreachable += $endpoint.Name
    }
}

if ($unreachable.Count -eq 0) {
    Add-Result 'OK' 'Internet' ('Reached: ' + ($reachable -join ', '))
} elseif ($reachable.Count -eq 0) {
    Add-Result 'FAIL' 'Internet' 'No connection to GitHub' @() 'Check your internet connection, VPN/proxy, DNS and firewall. If GitHub is blocked in your country, use a VPN.'
} else {
    Add-Result 'WARN' 'Internet' ('Could not reach: ' + ($unreachable -join ', ')) @() 'Skins, updates or downloads may fail. Check VPN/proxy, DNS and firewall rules.'
}

# ---------------------------------------------------------------------------
# League of Legends
# ---------------------------------------------------------------------------

Add-Section 'League of Legends'

$bocchiSettingsFile = Join-Path $script:BocchiData 'settings.json'
$script:BocchiSettings = Read-JsonFile $bocchiSettingsFile
$savedGamePath = $null
if ($script:BocchiSettings -and $script:BocchiSettings.gamePath) {
    $savedGamePath = [string]$script:BocchiSettings.gamePath
}

if ($script:BocchiSettings -and $script:BocchiSettings.injectionMethod) {
    $script:InjectionMethod = [string]$script:BocchiSettings.injectionMethod
}
if ($script:InjectionMethod -ne 'cslol') { $script:InjectionMethod = 'wadalign' }

$script:League = Find-LeagueGamePath -SettingsGamePath $savedGamePath

if ($script:League) {
    $leagueExe = Join-Path $script:League.GamePath 'League of Legends.exe'
    Add-Result 'OK' 'League install' $script:League.GamePath @("Found via: $($script:League.Source)")

    $leagueVersion = Get-FileVersion $leagueExe
    if ($leagueVersion) { Add-Result 'INFO' 'League version' $leagueVersion }

    if ($savedGamePath -and ((Get-NormalizedPath $savedGamePath) -ne (Get-NormalizedPath $script:League.GamePath))) {
        Add-Result 'WARN' 'Bocchi path' "Bocchi is set to: $savedGamePath" @("League is actually at: $($script:League.GamePath)") 'Open Bocchi > Settings and select the correct League "Game" folder.'
    } else {
        Add-Result 'OK' 'Bocchi path' 'Bocchi points at the detected League folder'
    }

    $pathLength = $script:League.GamePath.Length
    if ($pathLength -gt 128) {
        Add-Result 'WARN' 'League path length' "$pathLength characters" @() 'Move League to a shorter path such as C:\Riot Games\League of Legends. Deep paths can hit the 260-character limit.'
    } else {
        Add-Result 'OK' 'League path length' "$pathLength characters"
    }

    $cloudToken = Test-CloudPath $script:League.GamePath
    if ($cloudToken) {
        Add-Result 'FAIL' 'League location' "The League folder is inside a cloud-synced folder ($cloudToken)" @() 'Move League outside OneDrive/Dropbox/Google Drive. Cloud-only files cannot be reliably overlaid.'
    } else {
        Add-Result 'OK' 'League location' 'Not inside a known cloud-sync folder'
    }

    $offline = Test-OfflineAttribute $leagueExe
    if ($offline) {
        Add-Result 'FAIL' 'League files' "League of Legends.exe has the $offline attribute" @() 'Move League out of OneDrive/Dropbox or turn off Files On-Demand for that folder.'
    }

    $leagueWritable = Test-IsWritable $script:League.GamePath
    if ($leagueWritable -eq $true) {
        Add-Result 'OK' 'League permissions' 'The Game folder is writable'
    } elseif ($leagueWritable -eq $false) {
        Add-Result 'FAIL' 'League permissions' 'The Game folder is not writable' @() 'Run this script as administrator once and check NTFS permissions, or reinstall League. The patcher must write an overlay into the Game folder.'
    }

    $leagueFreeGB = Get-FreeGB $script:League.GamePath
    if ($null -ne $leagueFreeGB) {
        if ($leagueFreeGB -lt 1) {
            Add-Result 'FAIL' 'League disk space' "Only $leagueFreeGB GB free where League is installed" @() 'Free up space. Building the overlay needs temporary disk space.'
        } elseif ($leagueFreeGB -lt 5) {
            Add-Result 'WARN' 'League disk space' "$leagueFreeGB GB free where League is installed" @() 'Consider freeing up space before applying a large skin.'
        } else {
            Add-Result 'OK' 'League disk space' "$leagueFreeGB GB free"
        }
    }
} else {
    Add-Result 'FAIL' 'League install' 'League of Legends was not found' @('Checked Bocchi settings, the Riot Games registry keys and the usual folders.') 'Open Bocchi > Settings and select the League "Game" folder (the one that contains League of Legends.exe), or reinstall League.'
}

# ---------------------------------------------------------------------------
# Compatibility flags and process elevation
# ---------------------------------------------------------------------------

Add-Section 'Elevation and compatibility flags'

$layers = @(Get-CompatLayers)
$leagueRiotRunAs = @()
$leagueRiotOther = @()
$toolRunAs = @()
$toolOther = @()

foreach ($entry in $layers) {
    $isLeagueRiot = $entry.Base -match '^(?i)(League|Riot)'
    $isTool = $entry.Base -match '^(?i)(cslol-|Bocchi)'
    if (-not $isLeagueRiot -and -not $isTool) { continue }

    $hasRunAs = $entry.Layers -match '(?i)\bRUNASADMIN\b'

    if ($isLeagueRiot) {
        if ($hasRunAs) { $leagueRiotRunAs += $entry } else { $leagueRiotOther += $entry }
    } else {
        if ($hasRunAs) { $toolRunAs += $entry } else { $toolOther += $entry }
    }
}

if ($leagueRiotRunAs.Count -gt 0) {
    $details = @()
    foreach ($entry in $leagueRiotRunAs) {
        $details += "$($entry.Root): $($entry.Exe)  [$($entry.Layers)]"
    }
    Add-Result 'FAIL' 'League elevation' 'League or Riot is set to "Run as administrator"' $details 'This is what causes LEAGUE_ELEVATED. Untick "Run this program as an administrator" in the Compatibility tab of each listed program (for one marked "all users", use "Change settings for all users" first). Then close League, Riot Client and Bocchi completely and reopen them normally.' -Tag 'RUNASADMIN'
} elseif ($leagueRiotOther.Count -gt 0) {
    $details = @()
    foreach ($entry in $leagueRiotOther) {
        $details += "$($entry.Root): $($entry.Exe)  [$($entry.Layers)]"
    }
    Add-Result 'WARN' 'League elevation' 'Compatibility flags are set on League or Riot' $details 'Right-click the .exe > Properties > Compatibility and uncheck every compatibility option. Any compatibility layer can break injection.'
} else {
    Add-Result 'OK' 'League elevation' 'No "Run as administrator" flag on League or Riot'
}

$cslolRunAs = @($toolRunAs | Where-Object { $_.Base -match '^(?i)cslol-' })
$cslolOther = @($toolOther | Where-Object { $_.Base -match '^(?i)cslol-' })
$bocchiRunAs = @($toolRunAs | Where-Object { $_.Base -match '^(?i)Bocchi' })
$bocchiOther = @($toolOther | Where-Object { $_.Base -match '^(?i)Bocchi' })

if ($cslolRunAs.Count -gt 0) {
    $details = @()
    foreach ($entry in $cslolRunAs) {
        $details += "$($entry.Root): $($entry.Exe)  [$($entry.Layers)]"
    }
    Add-Result 'FAIL' 'cslol elevation' 'A cslol binary is set to "Run as administrator"' $details 'cslol must start normally. Remove the RUNASADMIN flag and reopen Bocchi without "Run as administrator".' -Tag 'RUNASADMIN'
} elseif ($cslolOther.Count -gt 0) {
    $details = @()
    foreach ($entry in $cslolOther) {
        $details += "$($entry.Root): $($entry.Exe)  [$($entry.Layers)]"
    }
    Add-Result 'WARN' 'cslol elevation' 'Compatibility flags are set on a cslol binary' $details 'Uncheck every compatibility option on these executables.'
} else {
    Add-Result 'OK' 'cslol elevation' 'No "Run as administrator" flag on cslol binaries'
}

if ($bocchiRunAs.Count -gt 0) {
    $details = @()
    foreach ($entry in $bocchiRunAs) {
        $details += "$($entry.Root): $($entry.Exe)  [$($entry.Layers)]"
    }
    Add-Result 'WARN' 'Bocchi elevation' 'Bocchi is set to "Run as administrator"' $details 'Bocchi should run normally. Remove the RUNASADMIN flag and start it from the Start Menu without "Run as administrator".' -Tag 'RUNASADMIN'
} elseif ($bocchiOther.Count -gt 0) {
    $details = @()
    foreach ($entry in $bocchiOther) {
        $details += "$($entry.Root): $($entry.Exe)  [$($entry.Layers)]"
    }
    Add-Result 'WARN' 'Bocchi elevation' 'Compatibility flags are set on Bocchi' $details 'Right-click Bocchi.exe > Properties > Compatibility and uncheck every compatibility option.'
}

Add-ProcessCheck -Area 'League process' -Label 'League/Riot' -Names @(
    'League of Legends',
    'LeagueClient',
    'LeagueClientUx',
    'LeagueClientUxRender',
    'RiotClientServices',
    'RiotClientUx',
    'RiotClientUxRender',
    'RiotClientCrashHandler'
) -ElevatedStatus 'FAIL' -ElevatedFix 'Close League and Riot Client completely (tray icon > Exit), then start them normally. If they still elevate, untick "Run this program as an administrator" in the Compatibility tab of RiotClientServices.exe, LeagueClient.exe and League of Legends.exe (also under "Change settings for all users").'

Add-ProcessCheck -Area 'Bocchi process' -Label 'Bocchi' -Names @('Bocchi') -ElevatedStatus 'WARN' -ElevatedFix 'Close Bocchi and start it from the Start Menu without "Run as administrator". An elevated Bocchi cannot work with a normal League.'

Add-ProcessCheck -Area 'cslol process' -Label 'mod-tools' -Names @('mod-tools') -ElevatedStatus 'WARN' -ElevatedFix 'Close Bocchi, end mod-tools.exe in Task Manager, then reopen Bocchi normally.'

$bocchiProcs = @(Get-RunningProcesses @('Bocchi'))
$modToolsProcs = @(Get-RunningProcesses @('mod-tools'))
if ($modToolsProcs.Count -gt 0 -and $bocchiProcs.Count -eq 0) {
    Add-Result 'WARN' 'cslol process' 'mod-tools is running without Bocchi' @() 'End mod-tools.exe in Task Manager, then reopen Bocchi normally.'
}

# ---------------------------------------------------------------------------
# Bocchi
# ---------------------------------------------------------------------------

Add-Section 'Bocchi'

$bocchiExes = @()
foreach ($candidate in @(
    (Join-Path $env:LOCALAPPDATA 'Programs\Bocchi\Bocchi.exe'),
    (Join-Path $env:ProgramFiles 'Bocchi\Bocchi.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'Bocchi\Bocchi.exe')
)) {
    if ($candidate -and (Test-Path -LiteralPath $candidate)) { $bocchiExes += $candidate }
}

if ($bocchiExes.Count -gt 0) {
    foreach ($exe in $bocchiExes) {
        $version = Get-FileVersion $exe
        Add-Result 'OK' 'Bocchi install' $exe @("Version: $version")
    }
} else {
    Add-Result 'WARN' 'Bocchi install' 'Bocchi was not found in the default install folders' @('Portable or development copies are fine; ignore this if Bocchi starts normally.')
}

if (Test-Path -LiteralPath $script:BocchiData) {
    Add-Result 'OK' 'Bocchi data' $script:BocchiData
    $bocchiWritable = Test-IsWritable $script:BocchiData
    if ($bocchiWritable -eq $false) {
        Add-Result 'FAIL' 'Bocchi data' 'Bocchi cannot write to its app data folder' @() 'Fix permissions on %APPDATA%\bocchi or run Bocchi once as the same Windows user who installed it.'
    }
} else {
    Add-Result 'WARN' 'Bocchi data' 'Bocchi has not created its app data folder yet' @('Start Bocchi once, then run this script again.')
}

if ($script:BocchiSettings) {
    Add-Result 'INFO' 'Injection method' $script:InjectionMethod
} else {
    Add-Result 'WARN' 'Bocchi settings' 'settings.json was not found or could not be read' @('Start Bocchi once so it can create its settings, then run this script again.')
}

# Recent errors from Bocchi's in-app Troubleshooting panel. The app mirrors
# them next to settings.json whenever the history changes.
$appErrorsFile = Join-Path $script:BocchiData 'troubleshooting.json'
if (Test-Path -LiteralPath $appErrorsFile) {
    try {
        $appHistory = Get-Content -LiteralPath $appErrorsFile -Raw -ErrorAction Stop | ConvertFrom-Json
        $appErrors = @($appHistory.entries | Where-Object { $_ })
        if ($appErrors.Count -eq 0) {
            Add-Result 'OK' 'App error history' 'Bocchi has no recorded patcher errors'
        } else {
            $appErrors = @($appErrors | Sort-Object { [int64]$_.at } -Descending)
            $latest = $appErrors[0]
            $latestTime = ''
            $ageDays = 999
            try {
                $latestDate = [datetimeoffset]::FromUnixTimeMilliseconds([int64]$latest.at).LocalDateTime
                $latestTime = $latestDate.ToString('yyyy-MM-dd HH:mm')
                $ageDays = ((Get-Date) - $latestDate).TotalDays
            } catch {}

            $appDetails = @("History file: $appErrorsFile")
            foreach ($appError in @($appErrors | Select-Object -First 5)) {
                $when = ''
                try { $when = [datetimeoffset]::FromUnixTimeMilliseconds([int64]$appError.at).LocalDateTime.ToString('yyyy-MM-dd HH:mm') } catch {}
                $message = [string]$appError.message
                if ($message.Length -gt 160) { $message = $message.Substring(0, 157) + '...' }
                $appDetails += ("{0} x{1} {2} - {3}" -f [string]$appError.code, [int]$appError.count, $when, $message)
            }

            $appStatus = if ($ageDays -le 7) { 'WARN' } else { 'INFO' }
            Add-Result $appStatus 'App error history' ("Bocchi recorded $($appErrors.Count) patcher error(s); the latest is $($latest.code) from $latestTime") $appDetails 'Open Bocchi > Settings > Troubleshooting to read what each error means and its fix. Use the matching finding in this report to fix the PC cause.'
            $script:AppVcRedistMissing = @($appErrors | Where-Object { [string]$_.code -eq 'VC_REDIST_MISSING' }).Count -gt 0
        }
    } catch {
        Add-Result 'INFO' 'App error history' 'troubleshooting.json exists but could not be read'
    }
}

if ($script:InjectionMethod -eq 'wadalign') {
    $wadState = Join-Path $script:BocchiData 'wadalign'
    $wadPlans = Join-Path $wadState 'plans'

    if (Test-Path -LiteralPath $wadState) {
        Add-Result 'OK' 'WadAlign state' $wadState
        $wadStateWritable = Test-IsWritable $wadState
        if ($wadStateWritable -eq $false) {
            Add-Result 'FAIL' 'WadAlign state' "$wadState is not writable" @() 'Fix permissions on %APPDATA%occhi, or delete the folder and let Bocchi rebuild it on the next Apply.'
        }
    } else {
        Add-Result 'INFO' 'WadAlign state' 'Bocchi has not built a WadAlign plan yet' @('Open Bocchi, select a skin and click Apply once.')
    }

    if (Test-Path -LiteralPath $wadPlans) {
        $planCount = @(Get-ChildItem -LiteralPath $wadPlans -Filter '*.plan' -File -ErrorAction SilentlyContinue).Count
        if ($planCount -gt 0) {
            Add-Result 'OK' 'WadAlign plans' "$planCount saved plan(s)"
        } else {
            Add-Result 'INFO' 'WadAlign plans' 'No saved plan yet' @('The first Apply builds one.')
        }
    }
} elseif ($script:InjectionMethod -eq 'cslol') {
    $toolsPath = $null
    if ($script:BocchiSettings -and $script:BocchiSettings.modToolsPath) {
        $toolsPath = [string]$script:BocchiSettings.modToolsPath
    } else {
        $toolsPath = Join-Path $script:BocchiData 'cslol-tools'
    }

    $modTools = Join-Path $toolsPath 'mod-tools.exe'
    $cslolDll = Join-Path $toolsPath 'cslol-dll.dll'

    if (Test-Path -LiteralPath $toolsPath) {
        $toolsWritable = Test-IsWritable $toolsPath
        if ($toolsWritable -eq $false) {
            Add-Result 'FAIL' 'cslol tools' "$toolsPath is not writable" @() 'Fix permissions on the cslol-tools folder, or choose a different folder in Bocchi > Settings.'
        }
    }

    if (Test-Path -LiteralPath $modTools) {
        Add-Result 'OK' 'cslol tools' $modTools
    } else {
        Add-Result 'FAIL' 'cslol tools' "mod-tools.exe was not found in $toolsPath" @() 'Open Bocchi > Settings and download cslol-tools, or switch the injection method to WadAlign.'
    }

    if (Test-Path -LiteralPath $cslolDll) {
        Add-Result 'OK' 'cslol DLL' $cslolDll
    } else {
        Add-Result 'FAIL' 'cslol DLL' "cslol-dll.dll was not found in $toolsPath" @() 'Put cslol-dll.dll in the cslol-tools folder, or switch the injection method to WadAlign.'
    }
}

# ---------------------------------------------------------------------------
# Other known blockers
# ---------------------------------------------------------------------------

Add-Section 'Other'

# Bocchi's cslol tools and its on-the-fly helper are MSVC binaries. Without the
# Microsoft Visual C++ 2015-2022 runtime they fail to load with exit code
# 0xC0000135 (3221225781), and Windows shows "MSVCP140.dll was not found".
$runtimeMissing = @()
foreach ($runtimeDll in @('MSVCP140.dll', 'VCRUNTIME140.dll')) {
    $runtimeFound = $false
    foreach ($sysDir in @((Join-Path $env:WINDIR 'System32'), (Join-Path $env:WINDIR 'Sysnative'))) {
        if (Test-Path -LiteralPath (Join-Path $sysDir $runtimeDll)) { $runtimeFound = $true; break }
    }
    if (-not $runtimeFound) { $runtimeMissing += $runtimeDll }
}
if ($runtimeMissing.Count -gt 0) {
    Add-Result 'FAIL' 'Visual C++ runtime' ("Missing: " + ($runtimeMissing -join ', ')) @("Bocchi's cslol tools and helper cannot start without the Microsoft Visual C++ 2015-2022 runtime.") 'Install the Microsoft Visual C++ Redistributable (x64) from https://aka.ms/vs/17/release/vc_redist.x64.exe, then restart the PC and open Bocchi again.'
} else {
    Add-Result 'OK' 'Visual C++ runtime' 'The Microsoft Visual C++ 2015-2022 runtime is installed'
}

$vgk = Get-Service -Name 'vgk' -ErrorAction SilentlyContinue
$vgc = Get-Service -Name 'vgc' -ErrorAction SilentlyContinue

if ($vgk -and $vgk.Status -eq 'Running') {
    $vanguardDetail = 'Vanguard kernel driver (vgk) is running.'
    if ($vgc) { $vanguardDetail += " User-mode service (vgc): $($vgc.Status)." }
    Add-Result 'OK' 'Vanguard' $vanguardDetail
} elseif ($vgc -and $vgc.Status -eq 'Running') {
    Add-Result 'OK' 'Vanguard' 'Vanguard service is running'
} elseif ($vgk -or $vgc) {
    Add-Result 'WARN' 'Vanguard' 'Vanguard is installed but not running' @() 'Start Riot Vanguard and reboot. Do not disable Vanguard to fix injection.'
} else {
    Add-Result 'INFO' 'Vanguard' 'Vanguard service not found'
}

$ifeoEntries = @(Get-IfeoDebuggers)
# Pengu Loader uses an IFEO debugger entry for the League client. That is a
# client-side plugin hook, unrelated to the patcher, so it is not a failure.
$clientHooks = @($ifeoEntries | Where-Object { $_.Exe -match '^(?i)LeagueClient' -and $_.Debugger -match '(?i)Pengu|core\.dll' })
$ifeoEntries = @($ifeoEntries | Where-Object { -not ($_.Exe -match '^(?i)LeagueClient' -and $_.Debugger -match '(?i)Pengu|core\.dll') })

if ($clientHooks.Count -gt 0) {
    Add-Result 'INFO' 'Client hook' 'Pengu Loader is attached to the League client' @('This is a client-side plugin hook and does not affect the game patcher.')
}

if ($ifeoEntries.Count -gt 0) {
    $details = @()
    foreach ($entry in $ifeoEntries) {
        $details += "$($entry.Root): $($entry.Exe) -> $($entry.Debugger)"
    }
    Add-Result 'FAIL' 'Image hijack' 'A debugger is attached to a League or patcher executable' $details 'Remove the Debugger value under HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\<exe>. This is usually left by an antivirus, a debugger or malware; fix or remove the program that created it.'
} else {
    Add-Result 'OK' 'Image hijack' 'No debugger is attached to League of Legends, cslol or Bocchi executables'
}

$cfa = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows Defender\Windows Defender Exploit Guard\Controlled Folder Access' 'EnableControlledFolderAccess'
if ($cfa -eq 1 -or $cfa -eq 2) {
    Add-Result 'WARN' 'Windows Defender' 'Controlled Folder Access is enabled' @() 'It can block Bocchi from writing mods. Add it under Windows Security > Virus & threat protection > Ransomware protection > Allow an app through Controlled folder access.'
} else {
    Add-Result 'OK' 'Windows Defender' 'Controlled Folder Access is not blocking writes'
}

# Smart App Control (Windows 11) allows only binaries Microsoft trusts. Bocchi
# compiles a small helper (privcheck.exe) into %APPDATA%\bocchi and runs it on
# every Apply; Smart App Control treats that fresh, unsigned exe as untrusted,
# blocks it and closes Bocchi itself. It is on by default on many clean Windows
# 11 installs and can only be turned off, never on again.
$sac = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' 'VerifiedAndReputablePolicyState'
if ($sac -eq 1 -or $sac -eq 2) {
    $sacDetail = @('Bocchi runs a small helper that it compiles on the fly. Smart App Control blocks unsigned executables like that one, which closes Bocchi the moment you click Apply.')
    if ($sac -eq 2) { $sacDetail += 'It is in evaluation mode right now and can switch itself on.' }
    Add-Result 'WARN' 'Smart App Control' 'Smart App Control is on and closes Bocchi when you apply skins' $sacDetail 'Turn it off under Windows Security > App & browser control > Smart App Control > Off. This is permanent (it cannot be turned back on without reinstalling Windows), so the choice is yours.'
} else {
    Add-Result 'OK' 'Smart App Control' 'Smart App Control is off'
}

# Rose support has found 360/Qihoo silently blocking patcher files. Listing the
# registered products makes other silent blockers visible without blaming them.
$avProducts = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction SilentlyContinue)
if ($avProducts.Count -gt 0) {
    $avNames = @($avProducts | ForEach-Object { [string]$_.displayName } | Where-Object { $_ })
    if ($avNames.Count -gt 0) {
        Add-Result 'INFO' 'Antivirus' ('Registered: ' + ($avNames -join ', '))
        $knownBlockers = @($avNames | Where-Object { $_ -match '(?i)\b360\b|Qihoo' })
        if ($knownBlockers.Count -gt 0) {
            Add-Result 'WARN' 'Antivirus' '360 Total Security / Qihoo is installed' @() 'It is known to block patcher files silently. Check its quarantine and protection history for Bocchi and mod-tools.exe, then restore them or replace 360 with Windows Defender.'
        }
    }
} else {
    Add-Result 'INFO' 'Antivirus' 'No antivirus product is registered with Windows Security Center'
}

# ---------------------------------------------------------------------------
# Optional fixes
# ---------------------------------------------------------------------------

if ($Fix) {
    Add-Section 'Fixes'

    Write-Host ''
    Write-Host 'Applying the "Run as administrator" fix' -ForegroundColor Cyan
    Write-Host '  Removes the RUNASADMIN compatibility flag from League, Riot, cslol and Bocchi.' -ForegroundColor DarkGray
    Write-Host '  Other compatibility settings on those programs are kept.' -ForegroundColor DarkGray

    $targets = @()
    $targets += $leagueRiotRunAs
    $targets += $cslolRunAs
    $targets += $bocchiRunAs

    if ($targets.Count -eq 0) {
        Write-Host ''
        Write-Host '  Nothing to fix.' -ForegroundColor Green
        Write-Host '  No "Run as administrator" compatibility flags are set on League, Riot, cslol or Bocchi.' -ForegroundColor DarkGray
        Write-Host '  No change was made.' -ForegroundColor DarkGray
        Add-Result 'OK' 'Fix' 'Nothing to fix: no "Run as administrator" compatibility flags are set'
    } else {
        Write-Host ''
        Write-Host ('  Found ' + $targets.Count + ' "Run as administrator" flag(s) to remove:') -ForegroundColor Yellow
        $number = 0
        foreach ($target in $targets) {
            $number++
            Write-Host ("    $number. [$($target.Root)] $($target.Exe)") -ForegroundColor Yellow
            Write-Host ("       current value: $($target.Layers)") -ForegroundColor DarkGray
        }

        $proceed = $true
        if (-not $Yes) {
            Write-Host ''
            $answer = ''
            try { $answer = Read-Host '  Type YES to remove them, or press Enter to cancel' } catch {}
            if ($answer.Trim().ToUpperInvariant() -ne 'YES') {
                $proceed = $false
                Write-Host ''
                Write-Host '  Cancelled. Nothing was changed.' -ForegroundColor Yellow
                Add-Result 'INFO' 'Fix' 'Cancelled; nothing was changed'
            }
        }

        if ($proceed) {
            Write-Host ''
            $removed = 0
            foreach ($target in $targets) {
                Write-Host ("  Removing RUNASADMIN from $($target.Exe) ...") -ForegroundColor DarkGray
                try {
                    # Use the .NET registry API so value names with brackets or
                    # wildcard characters are treated literally.
                    if ($target.Key -like 'HKCU:*') {
                        $hive = [Microsoft.Win32.Registry]::CurrentUser
                        $subKey = $target.Key.Substring(5).TrimStart('\')
                    } else {
                        $hive = [Microsoft.Win32.Registry]::LocalMachine
                        $subKey = $target.Key.Substring(5).TrimStart('\')
                    }
                    $registryKey = $hive.OpenSubKey($subKey, $true)
                    if (-not $registryKey) { throw "Cannot open or write to $($target.Key)" }
                    try {
                        # Drop RUNASADMIN only: the same value can also hold
                        # other settings, such as DPI scaling or disabled
                        # fullscreen optimizations, which stay as they are.
                        $kept = Get-LayersWithoutRunAs ([string]$registryKey.GetValue($target.Exe, ''))
                        if ($kept) {
                            $registryKey.SetValue($target.Exe, $kept, [Microsoft.Win32.RegistryValueKind]::String)
                        } else {
                            $registryKey.DeleteValue($target.Exe, $false)
                        }
                    } finally {
                        $registryKey.Close()
                    }
                    $removed++
                    $detail = @("Registry: $($target.Root)")
                    if ($kept) { $detail += "Other compatibility settings kept: $kept" }
                    Add-Result 'OK' 'Fix' "Removed RUNASADMIN from $($target.Exe)" $detail
                } catch {
                    $registryKeyText = $target.Key -replace '^HKCU:\\', 'HKCU\' -replace '^HKLM:\\', 'HKLM\'
                    $keptText = Get-LayersWithoutRunAs $target.Layers
                    if ($keptText) {
                        $command = 'reg add "' + $registryKeyText + '" /v "' + $target.Exe + '" /t REG_SZ /d "' + $keptText + '" /f'
                    } else {
                        $command = 'reg delete "' + $registryKeyText + '" /v "' + $target.Exe + '" /f'
                    }
                    Add-Result 'FAIL' 'Fix' "Could not remove RUNASADMIN from $($target.Exe)" @([string]$_.Exception.Message) "Open an elevated Command Prompt and run: $command"
                }
            }

            $targetNames = @($targets | ForEach-Object { $_.Exe })
            $remaining = @(Get-CompatLayers | Where-Object { $targetNames -contains $_.Exe -and $_.Layers -match '(?i)\bRUNASADMIN\b' })
            $allGone = $remaining.Count -eq 0

            Write-Host ''
            if ($allGone) {
                Write-Host ('  Fix complete: removed ' + $removed + ' "Run as administrator" flag(s).') -ForegroundColor Green
                Add-Result 'OK' 'Fix' 'All selected RUNASADMIN entries are gone'
            } else {
                Write-Host ('  Fix finished with problems: removed ' + $removed + ', still present ' + $remaining.Count + '.') -ForegroundColor Yellow
                Add-Result 'WARN' 'Fix' "$($remaining.Count) RUNASADMIN entries are still present" @() 'Run this script as administrator, or use the reg delete commands shown above.'
            }

            Write-Host '  Close League, Riot Client and Bocchi completely, then start them normally.' -ForegroundColor Cyan
            Add-Result 'INFO' 'Fix' 'Close League, Riot Client and Bocchi completely, then start them normally'

            if ($allGone) {
                $fixedResults = @($script:Results | Where-Object { $_.Tag -eq 'RUNASADMIN' })
                foreach ($fixed in $fixedResults) {
                    if ($fixed.Fix) { [void]$script:SeenFixes.Remove($fixed.Fix) }
                }
                $script:Results = [System.Collections.ArrayList]@($script:Results | Where-Object { $_.Tag -ne 'RUNASADMIN' })
                if ($leagueRiotRunAs.Count -gt 0) { $script:LeagueElevationFixed = $true }
                Write-Host '        Findings above were recorded before the fix; the summary reflects the current state.' -ForegroundColor DarkGray
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

$failCount = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
$warnCount = @($script:Results | Where-Object { $_.Status -eq 'WARN' }).Count
$okCount = @($script:Results | Where-Object { $_.Status -eq 'OK' }).Count
$infoCount = @($script:Results | Where-Object { $_.Status -eq 'INFO' }).Count

Write-Host ''
Write-Host ('=' * 62) -ForegroundColor DarkGray
Write-Host ("Summary: $failCount failed, $warnCount warnings, $okCount passed, $infoCount info") -ForegroundColor $(if ($failCount -gt 0) { 'Red' } elseif ($warnCount -gt 0) { 'Yellow' } else { 'Green' })
Write-Host ('=' * 62) -ForegroundColor DarkGray

$leagueProcessElevated = @($script:Results | Where-Object { $_.Area -eq 'League process' -and $_.Status -eq 'FAIL' }).Count -gt 0
$windowsAdminShell = @($script:Results | Where-Object { $_.Area -in @('Windows shell', 'Account', 'User Account Control') -and $_.Status -in @('FAIL', 'WARN') }).Count -gt 0

if ($leagueRiotRunAs.Count -gt 0 -or $leagueProcessElevated) {
    Write-Host ''
    if ($script:LeagueElevationFixed) {
        Write-Host 'LEAGUE_ELEVATED fix applied.' -ForegroundColor Green
        Write-Host '  Close League, Riot Client and Bocchi completely, then reopen them normally.' -ForegroundColor Green
    } else {
        Write-Host 'DIAGNOSIS: LEAGUE_ELEVATED' -ForegroundColor Red
        if ($leagueRiotRunAs.Count -gt 0) {
            Write-Host '  League or Riot is set to run as administrator in its Compatibility settings.' -ForegroundColor Red
            Write-Host '  Untick "Run this program as an administrator" for each file listed above.' -ForegroundColor Red
        } else {
            Write-Host '  League or Riot is currently running as administrator.' -ForegroundColor Red
            Write-Host '  Close League and Riot Client completely, then start them normally.' -ForegroundColor Red
        }
        Write-Host '  The patcher refuses to work with an elevated game.' -ForegroundColor Red
        Write-Host '  After fixing it, fully close League, Riot Client and Bocchi before reopening them.' -ForegroundColor Red
    }
}

if ($windowsAdminShell) {
    Write-Host ''
    Write-Host 'DIAGNOSIS: WINDOWS_ADMIN_SHELL' -ForegroundColor Red
    Write-Host '  Windows runs every program as administrator on this account.' -ForegroundColor Red
    if ($script:BuiltinAdmin) {
        Write-Host '  This is the built-in Administrator account. Use a regular Windows account for League and Bocchi.' -ForegroundColor Red
    } elseif ($script:UacDisabled) {
        Write-Host '  User Account Control is off. Turn it back on, then restart the PC.' -ForegroundColor Red
    } else {
        Write-Host '  explorer.exe itself runs elevated. Sign out and sign in normally, or use a regular account.' -ForegroundColor Red
    }
}

$vcRedistMissing = (@($script:Results | Where-Object { $_.Area -eq 'Visual C++ runtime' -and $_.Status -eq 'FAIL' }).Count -gt 0) -or $script:AppVcRedistMissing
if ($vcRedistMissing) {
    Write-Host ''
    Write-Host 'DIAGNOSIS: VC_REDIST_MISSING' -ForegroundColor Red
    Write-Host '  The Microsoft Visual C++ 2015-2022 runtime is missing on this PC.' -ForegroundColor Red
    Write-Host '  Bocchi''s cslol tools and helper cannot start without it, which shows as' -ForegroundColor Red
    Write-Host '  "MSVCP140.dll was not found" or Bocchi error 3221225781 (0xC0000135).' -ForegroundColor Red
    Write-Host '  Install it from https://aka.ms/vs/17/release/vc_redist.x64.exe, then restart the PC.' -ForegroundColor Red
}

if ($script:SeenFixes.Count -gt 0) {
    Write-Host ''
    Write-Host 'What to fix:' -ForegroundColor Yellow
    $number = 1
    foreach ($fixText in $script:SeenFixes) {
        Write-Host ("  $number. $fixText")
        $number++
    }
}

if ($failCount -eq 0 -and $warnCount -eq 0) {
    Write-Host ''
    Write-Host 'No problems found. If the patcher still fails, send this output to the Bocchi Discord.' -ForegroundColor Green
}

Write-Host ''
Write-Host 'Discord: https://discord.com/invite/FVxNNhzNcP' -ForegroundColor DarkGray
if (-not $Fix) {
    Write-Host 'Run again with -Fix to remove RUNASADMIN compatibility flags.' -ForegroundColor DarkGray
}
Write-Host ''
