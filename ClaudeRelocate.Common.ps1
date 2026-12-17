<#
.SYNOPSIS
    Shared helpers for the Claude-Relocate scripts.

.DESCRIPTION
    Dot-source this from any script in this folder:

        . "$PSScriptRoot\ClaudeRelocate.Common.ps1"

    It exists so the write-probe, the shutdown logic and the MSIX detection
    live in ONE place. Earlier versions of these scripts carried three separate
    copies of the probe, all with the same bug (see Test-WriteDispositions).

.NOTES
    Windows PowerShell 5.1 compatible: no ternary, no ??, no && / ||.
#>

# ---------------------------------------------------------------- output ----

function Write-Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "    [OK] $msg" -ForegroundColor Green }
function Write-Warn($msg) { Write-Host "    [!]  $msg" -ForegroundColor Yellow }
function Write-Bad($msg)  { Write-Host "    [X]  $msg" -ForegroundColor Red }
function Write-Info($msg) { Write-Host "    $msg" -ForegroundColor White }
function Fail($msg)       { Write-Host "`n[ERROR] $msg" -ForegroundColor Red; exit 1 }

# ------------------------------------------------------------------ host ----

<#
Refuses to run anywhere these scripts cannot work, before anything is touched.

Everything here is Windows-only by nature: NTFS junctions, MSIX virtualization,
Win32 CreateFileW dispositions. Under PowerShell on Linux or macOS the scripts
would fail deep inside a path operation with a confusing error, so stop early.

PowerShell 7 is supported but noted: the Appx cmdlets are unavailable there, so
install detection falls back to the registry (see Get-ClaudeInstall).
#>
function Assert-SupportedHost {
    param([switch]$Quiet)

    $onWindows = $true
    if (Test-Path variable:global:IsWindows) { $onWindows = $IsWindows }
    elseif ($env:OS -ne 'Windows_NT') { $onWindows = $false }
    if (-not $onWindows) {
        Fail "These scripts are Windows-only: they rely on NTFS junctions, MSIX virtualization and Win32 file dispositions."
    }

    if ($PSVersionTable.PSVersion.Major -lt 5) {
        Fail "PowerShell 5.1 or later is required (found $($PSVersionTable.PSVersion)). Run the script with powershell.exe."
    }

    if (-not $Quiet -and $PSVersionTable.PSVersion.Major -ge 6) {
        Write-Warn "Running under PowerShell $($PSVersionTable.PSVersion). Supported, but the Appx cmdlets are missing here,"
        Write-Info "so install details come from the registry instead. Use powershell.exe if anything looks wrong."
    }
}

# True when the current process is elevated. Only worth reporting: setting a
# user environment variable while elevated as a DIFFERENT account would write
# it to that account's profile instead of the signed-in user's.
function Test-IsElevated {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

# ------------------------------------------------------------ native probe ----

# A thin CreateFileW wrapper. The exact Win32 error matters: the failure mode
# that breaks Claude is ERROR_FILE_EXISTS (80) returned for a name that is NOT
# on disk, and only for the FILE_CREATE disposition. .NET collapses several
# distinct errors into one IOException, so ask Win32 directly.
if (-not ('ClaudeRelocateNative' -as [type])) {
    $script:nativeSrc = @'
using System;
using System.Runtime.InteropServices;
public class ClaudeRelocateNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(string path, uint access, uint share,
        IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr h);

    // disposition: 1 = CREATE_NEW, 2 = CREATE_ALWAYS, 3 = OPEN_EXISTING, 4 = OPEN_ALWAYS
    // returns 0 on success, otherwise the Win32 error code.
    public static int TryCreate(string path, uint disposition) {
        IntPtr h = CreateFileW(path, 0x40000000u, 0u, IntPtr.Zero, disposition, 0x80u, IntPtr.Zero);
        if (h.ToInt64() == -1) { return Marshal.GetLastWin32Error(); }
        CloseHandle(h);
        return 0;
    }
}
'@
    Add-Type -Language CSharp -TypeDefinition $script:nativeSrc
}

function Get-Win32ErrorText([int]$code) {
    if ($code -eq 0)   { return 'success' }
    if ($code -eq 80)  { return 'ERROR_FILE_EXISTS (80)' }
    if ($code -eq 183) { return 'ERROR_ALREADY_EXISTS (183)' }
    if ($code -eq 5)   { return 'ERROR_ACCESS_DENIED (5)' }
    if ($code -eq 2)   { return 'ERROR_FILE_NOT_FOUND (2)' }
    if ($code -eq 3)   { return 'ERROR_PATH_NOT_FOUND (3)' }
    if ($code -eq 32)  { return 'ERROR_SHARING_VIOLATION (32)' }
    return "Win32 error $code"
}

<#
Probes the file-create dispositions plus rename and mkdir in $Dir, using names
that are guaranteed not to exist. Returns a PSCustomObject; never throws.

This is the measurement that tells the two failure modes apart:

  CreateNew fails while CreateAlways succeeds
      -> the app can overwrite but can never make a new temp file, so every
         atomic save (write "<name>.tmp", then rename it over the real file)
         fails while the app otherwise looks completely healthy.

  everything fails
      -> ordinary permissions or a missing path, not this bug.
#>
function Test-WriteDispositions {
    param([Parameter(Mandatory = $true)][string]$Dir)

    $result = [pscustomobject]@{
        Dir          = $Dir
        Exists       = $false
        CreateNew    = $null   # Win32 code, 0 = ok
        CreateAlways = $null
        OpenAlways   = $null
        Rename       = $null   # $null = ok, else message
        Mkdir        = $null   # $null = ok, else message
        Reason       = $null   # $null = healthy
    }

    if (-not (Test-Path -LiteralPath $Dir)) {
        $result.Reason = 'the directory does not exist'
        return $result
    }
    $result.Exists = $true

    $stamp = [guid]::NewGuid().ToString('N')
    $tmp   = Join-Path $Dir "claude-relocate-probe-$stamp.tmp"
    $final = Join-Path $Dir "claude-relocate-probe-$stamp.json"
    $alt   = Join-Path $Dir "claude-relocate-probe-$stamp.alt"
    $sub   = Join-Path $Dir "claude-relocate-probe-$stamp.dir"

    try {
        # 1. exclusive create -- the one the app depends on
        $result.CreateNew = [ClaudeRelocateNative]::TryCreate($tmp, 1)

        # 2. plain overwrite, for contrast
        $result.CreateAlways = [ClaudeRelocateNative]::TryCreate($alt, 2)

        # 3. open-or-create, for contrast
        $result.OpenAlways = [ClaudeRelocateNative]::TryCreate($alt, 4)

        # 4. rename, the second half of the atomic pattern
        if ($result.CreateNew -eq 0) {
            try {
                [IO.File]::Move($tmp, $final)
                if (-not (Test-Path -LiteralPath $final)) {
                    $result.Rename = 'the renamed file did not appear on disk'
                }
            } catch {
                $result.Rename = "rename of the temp file failed: $($_.Exception.Message)"
            }
        }

        # 5. mkdir. CreateDirectory THROWS on failure rather than returning
        #    false, so it must sit inside a try/catch. The previous copies of
        #    this probe called it bare, which let the error escape the probe
        #    entirely under $ErrorActionPreference = 'Stop' -- in
        #    Move-ClaudeData that happened after the original folder had
        #    already been renamed and the junction created, so the script died
        #    without rolling back.
        try {
            [IO.Directory]::CreateDirectory($sub) | Out-Null
            if (-not (Test-Path -LiteralPath $sub)) {
                $result.Mkdir = 'directory create reported success but the directory does not exist'
            }
        } catch {
            $result.Mkdir = "directory create failed: $($_.Exception.Message)"
        }
    } catch {
        # Belt and braces: this function must never throw into its caller.
        $result.Reason = "the probe itself failed: $($_.Exception.Message)"
        return $result
    } finally {
        foreach ($p in @($tmp, $final, $alt)) {
            if (Test-Path -LiteralPath $p) {
                Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path -LiteralPath $sub) {
            Remove-Item -LiteralPath $sub -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # Summarise
    if ($result.CreateNew -ne 0) {
        $txt = Get-Win32ErrorText $result.CreateNew
        if (($result.CreateNew -eq 80 -or $result.CreateNew -eq 183) -and $result.CreateAlways -eq 0) {
            $result.Reason = "exclusive create (CREATE_NEW) returns $txt for a brand-new name, while plain overwrite succeeds"
        } else {
            $result.Reason = "exclusive create (CREATE_NEW) failed: $txt"
        }
        return $result
    }
    if ($result.Rename) { $result.Reason = $result.Rename; return $result }
    if ($result.Mkdir)  { $result.Reason = $result.Mkdir;  return $result }
    return $result
}

# ------------------------------------------------------------- junctions ----

function Test-IsJunction($path) {
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    try {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    } catch {
        return $false
    }
    return [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Get-JunctionTarget($path) {
    if (-not (Test-IsJunction $path)) { return $null }
    $t = (Get-Item -LiteralPath $path -Force).Target
    if ($t -is [array]) { $t = $t[0] }
    return $t
}

# rmdir on a junction removes only the link, never the target's contents.
function Remove-Junction($path) {
    cmd /c rmdir "`"$path`"" | Out-Null
    if (Test-Path -LiteralPath $path) { Fail "Could not remove the junction at $path" }
}

<#
Removes a directory without ever recursing through a reparse point.

Remove-Item -Recurse -Force on a junction deletes the TARGET's contents on
Windows PowerShell 5.1. Every place these scripts clear a path that might be a
link has to come through here instead.
#>
function Remove-DirectorySafely($path) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    if (Test-IsJunction $path) {
        cmd /c rmdir "`"$path`"" | Out-Null
        if (Test-Path -LiteralPath $path) { Fail "Could not remove the link at $path" }
        return
    }
    Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
}

function New-ClaudeJunction($linkPath, $targetPath) {
    cmd /c mklink /J "`"$linkPath`"" "`"$targetPath`"" | Out-Null
    return (Test-IsJunction $linkPath)
}

# --------------------------------------------------------- installed app ----

<#
What we know about the installed Claude desktop app, or $null if no install was
found.

Claude for Windows ships two ways, and which one you have decides whether a
junction at %APPDATA%\Claude works at all:

  Msix     The Store/MSIX package. Its manifest enables
           FileSystemWriteVirtualization, which makes %APPDATA%\Claude a
           copy-on-write virtualized location. The redirection layer cannot
           handle a reparse point sitting at the root of one: only the
           FILE_CREATE disposition fails, which is why the app starts and runs
           normally but can never complete an atomic save.
  Classic  The plain installer (an unpackaged Electron app, normally under
           %LOCALAPPDATA%). Nothing is virtualized, so a junction is fine and
           Move-ClaudeData.ps1 is the simpler option.

Detection order is deliberate: the running process tells us the truth on any
machine without admin rights or the Appx module, and each later method is a
fallback for a case where the earlier ones are unavailable.

  1. the path of a running Claude process
  2. Get-AppxPackage              (absent under PowerShell 7, needs the Appx module)
  3. the per-user AppModel registry   (no admin, no modules)
  4. a WindowsApps directory scan (usually blocked for non-admins)
  5. known unpackaged install locations

FileSystemWriteVirtualization is deliberately TRI-STATE:

  $true   the manifest says so
  $false  the manifest explicitly disables it, or this is a Classic install
  $null   we know it is an MSIX install but could not read the manifest

$null matters because WindowsApps ACLs can keep the manifest unreadable. Code
that treats "unknown" as "off" would hand out a confident all-clear on exactly
the machines this script exists for, so Test-PathVirtualized treats $null as
virtualized and every script labels the verdict as assumed.
#>
function Get-ClaudeInstall {
    $installDir = $null
    $kind       = $null
    $detectedBy = $null
    $pfn        = $null
    $aumid      = $null
    $version    = $null

    # 1. A running process. Works for either install kind, needs no modules and
    #    no elevation, and cannot be wrong about where the app came from.
    foreach ($p in @(Get-ClaudeProcesses)) {
        $exe = $null
        try { $exe = $p.Path } catch { $exe = $null }
        if (-not $exe) { continue }
        $installDir = Split-Path -Parent $exe
        $detectedBy = 'running process'
        try { $version = $p.MainModule.FileVersionInfo.FileVersion } catch { }
        break
    }

    # 2. The Appx module. Under PowerShell 7 this throws rather than returning
    #    nothing, so it has to be wrapped.
    if (-not $installDir) {
        try {
            $pkg = Get-AppxPackage -Name 'Claude*' -ErrorAction Stop |
                   Where-Object { $_.Name -eq 'Claude' -or $_.Name -like 'Claude*' } |
                   Sort-Object Version -Descending | Select-Object -First 1
            if ($pkg) {
                $installDir = $pkg.InstallLocation
                $pfn        = $pkg.PackageFullName
                $version    = [string]$pkg.Version
                $detectedBy = 'Get-AppxPackage'
            }
        } catch {
            $installDir = $null
        }
    }

    # 3. The per-user AppModel repository. Readable without admin and present
    #    even where the Appx cmdlets are not.
    if (-not $installDir) {
        $repo = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages'
        $key  = Get-ChildItem -LiteralPath $repo -ErrorAction SilentlyContinue |
                Where-Object { $_.PSChildName -like 'Claude_*' } |
                Sort-Object PSChildName -Descending | Select-Object -First 1
        if ($key) {
            $pfn = $key.PSChildName
            $pathValue = $null
            try { $pathValue = (Get-ItemProperty -LiteralPath $key.PSPath -Name 'Path' -ErrorAction Stop).Path } catch { }
            if ($pathValue) { $installDir = $pathValue }
            else { $installDir = Join-Path (Join-Path $env:ProgramFiles 'WindowsApps') $pfn }
            $detectedBy = 'AppModel registry'
        }
    }

    # 4. A WindowsApps scan. Normally denied to non-admins, so it is last among
    #    the packaged checks rather than first.
    if (-not $installDir) {
        $cand = Get-ChildItem -LiteralPath (Join-Path $env:ProgramFiles 'WindowsApps') -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending | Select-Object -First 1
        if ($cand) {
            $installDir = $cand.FullName
            $pfn        = $cand.Name
            $detectedBy = 'WindowsApps scan'
        }
    }

    # 5. Unpackaged installs.
    if (-not $installDir) {
        $classic = @(
            (Join-Path $env:LOCALAPPDATA 'AnthropicClaude'),
            (Join-Path $env:LOCALAPPDATA 'Programs\Claude'),
            (Join-Path $env:LOCALAPPDATA 'Programs\claude-desktop'),
            (Join-Path $env:ProgramFiles 'Claude')
        )
        foreach ($c in $classic) {
            if (Test-Path -LiteralPath $c) {
                $installDir = $c
                $kind       = 'Classic'
                $detectedBy = 'install folder'
                break
            }
        }
    }

    if (-not $installDir) { return $null }

    # Anything served out of WindowsApps is packaged, however we found it.
    if (-not $kind) {
        if ($installDir -like (Join-Path (Join-Path $env:ProgramFiles 'WindowsApps') '*')) { $kind = 'Msix' }
        elseif ($pfn) { $kind = 'Msix' }
        else { $kind = 'Classic' }
    }

    # Detection by process path gives us the executable's folder, which for a
    # packaged app is the package directory or a subfolder of it. The package
    # full name is that directory's name, and it is what builds the AUMID used
    # to launch the app again afterwards.
    if ($kind -eq 'Msix' -and -not $pfn) {
        $m = [regex]::Match($installDir, '(?i)\\WindowsApps\\([^\\]+)')
        if ($m.Success) { $pfn = $m.Groups[1].Value }
    }

    # The install folder of a packaged app is the version directory itself, so
    # a manifest sits beside the executable. Walk up once in case the process
    # path pointed at a subfolder.
    $manifest = $null
    $fsVirt   = $false
    $excluded = @()
    if ($kind -eq 'Msix') {
        $fsVirt = $null   # unknown until the manifest is read
        foreach ($dir in @($installDir, (Split-Path -Parent $installDir))) {
            if (-not $dir) { continue }
            $m = Join-Path $dir 'AppxManifest.xml'
            if (Test-Path -LiteralPath $m) { $manifest = $m; break }
        }
        if ($manifest) {
            $text = $null
            try { $text = Get-Content -LiteralPath $manifest -Raw -ErrorAction Stop } catch { $text = $null }
            if ($text) {
                # An explicit "<...FileSystemWriteVirtualization>disabled<"
                # turns it off. Otherwise the presence of the element (normally
                # carrying an ExcludedDirectories list) means it is ON.
                if ($text -match 'FileSystemWriteVirtualization\s*>\s*disabled') {
                    $fsVirt = $false
                } elseif ($text -match 'FileSystemWriteVirtualization') {
                    $fsVirt = $true
                } else {
                    $fsVirt = $false
                }
                foreach ($mm in [regex]::Matches($text, '<[^>]*ExcludedDirectory[^>]*>([^<]+)<')) {
                    $excluded += $mm.Groups[1].Value.Trim()
                }
                if (-not $aumid) {
                    $idm = [regex]::Match($text, '<Application[^>]*\sId\s*=\s*"([^"]+)"')
                    if ($idm.Success -and $pfn) {
                        $family = ($pfn -split '_')
                        if ($family.Count -ge 5) {
                            $aumid = ($family[0] + '_' + $family[4] + '!' + $idm.Groups[1].Value)
                        }
                    }
                }
            }
        }
    }

    return [pscustomobject]@{
        Kind                          = $kind
        InstallLocation               = $installDir
        ManifestPath                  = $manifest
        PackageFullName               = $pfn
        AppUserModelId                = $aumid
        Version                       = $version
        FileSystemWriteVirtualization = $fsVirt
        VirtualizationCertain         = ($null -ne $fsVirt)
        ExcludedDirectories           = $excluded
        DetectedBy                    = $detectedBy
    }
}

# Expands the $(KnownFolder:...) tokens an AppxManifest uses into real paths.
# Done with a MatchEvaluator rather than -replace: a replacement string treats
# "$" specially, which would corrupt any path containing one.
function Expand-KnownFolderToken($text) {
    $tokens = [ordered]@{
        'LocalAppData'   = $env:LOCALAPPDATA
        'RoamingAppData' = $env:APPDATA
        'AppData'        = $env:APPDATA
    }
    $out = $text
    foreach ($name in @($tokens.Keys)) {
        $value = $tokens[$name]
        if (-not $value) { continue }
        $pattern  = '(?i)\$\(KnownFolder:' + [regex]::Escape($name) + '\)'
        $captured = $value
        $eval     = [System.Text.RegularExpressions.MatchEvaluator] { param($m) return $captured }
        $out      = [regex]::Replace($out, $pattern, $eval)
    }
    return $out
}

<#
Is $Path inside a location that the Claude package virtualizes?

Virtualization applies to the roaming and local AppData known folders. The
manifest's ExcludedDirectory entries are carved back out of it.
#>
function Test-PathVirtualized {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        $Package
    )
    if (-not $Package) { return $false }
    if ($Package.Kind -ne 'Msix') { return $false }
    # $null means "MSIX install, manifest unreadable". Falling through to
    # $false there would clear a machine that is very probably affected, so
    # unknown counts as virtualized and the caller reports it as assumed.
    if ($Package.FileSystemWriteVirtualization -eq $false) { return $false }

    $full = $Path
    try { $full = [IO.Path]::GetFullPath($Path) } catch { }

    $inKnownFolder = $false
    foreach ($root in @($env:APPDATA, $env:LOCALAPPDATA)) {
        if ($root -and $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
            $inKnownFolder = $true
        }
    }
    if (-not $inKnownFolder) { return $false }

    foreach ($ex in $Package.ExcludedDirectories) {
        $resolved = Expand-KnownFolderToken $ex
        if ($resolved -and $full.StartsWith($resolved, [StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
    }
    return $true
}

# ------------------------------------------------------------- processes ----

# Only the executables that ship inside the Claude package. The old
# '*claude*' wildcard also matched unrelated processes with "claude" in the
# name.
$script:ClaudeProcessNames = @(
    'Claude',
    'cowork-svc',
    'claude-ssh-broker', 'claude-ssh-proxy', 'claude-ssh-askpass',
    'chrome-native-host', 'claude-make-data-folder'
)

function Get-ClaudeProcesses {
    $procs = @()
    foreach ($n in ($script:ClaudeProcessNames | Select-Object -Unique)) {
        $found = Get-Process -Name $n -ErrorAction SilentlyContinue
        if ($found) { $procs += $found }
    }
    return @($procs | Sort-Object Id -Unique)
}

<#
Is this script running underneath the Claude app (for example in a terminal
inside Claude Code)? If so, stopping Claude also kills this script partway
through, which is how a half-finished move happens.
#>
function Test-RunningInsideClaude {
    $seen = @{}
    $id   = $PID
    for ($i = 0; $i -lt 12; $i++) {
        if ($seen.ContainsKey($id)) { break }
        $seen[$id] = $true
        $p = Get-CimInstance Win32_Process -Filter "ProcessId = $id" -ErrorAction SilentlyContinue
        if (-not $p) { break }
        if ($i -gt 0 -and $p.Name -match '^[Cc]laude\.exe$') { return $true }
        $id = $p.ParentProcessId
        if (-not $id -or $id -eq 0) { break }
    }
    return $false
}

function Assert-NotInsideClaude {
    param([switch]$AllowSelfTerminate, [string]$ScriptPath)
    if (-not (Test-RunningInsideClaude)) { return }
    if ($AllowSelfTerminate) {
        Write-Warn "Running inside Claude. Closing Claude will kill this script mid-run."
        return
    }
    if (-not $ScriptPath) { $ScriptPath = $PSCommandPath }
    Fail @"
This script is running inside the Claude app, and it has to close Claude.
That would kill this script partway through and can leave the move half done.

Open a PowerShell window of your own (Start menu -> PowerShell) and run it
there instead:

    powershell -ExecutionPolicy Bypass -File "$ScriptPath"

To override anyway, pass -AllowSelfTerminate.
"@
}

<#
Closes Claude. Asks the windows to close first and only force-kills what is
left: a forced kill of Electron skips the clean shutdown, which can lose the
last flush of the cookie store and leave half-written *.tmp files behind.
#>
function Stop-Claude {
    param([int]$GracefulTimeoutSeconds = 20)

    $procs = @(Get-ClaudeProcesses)
    if ($procs.Count -eq 0) {
        Write-Ok "No Claude processes running."
        return
    }

    Write-Warn "Asking $($procs.Count) Claude process(es) to close..."
    foreach ($p in $procs) {
        try { $null = $p.CloseMainWindow() } catch { }
    }

    $deadline = (Get-Date).AddSeconds($GracefulTimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        if (@(Get-ClaudeProcesses).Count -eq 0) {
            Write-Ok "Claude closed cleanly."
            return
        }
    }

    $left = @(Get-ClaudeProcesses)
    if ($left.Count -gt 0) {
        Write-Warn "$($left.Count) process(es) did not close in $GracefulTimeoutSeconds s; forcing."
        $left | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
    }
    if (@(Get-ClaudeProcesses).Count -gt 0) {
        Fail "Claude is still running. Quit it from the system tray and run the script again."
    }
    Write-Ok "Claude closed."
}

<#
Launches Claude, whichever way it is installed.

Get-StartApps is the tidiest route but it lives in the StartLayout module,
which is not present under PowerShell 7 and not guaranteed on Server or
stripped-down images, so there are three fallbacks behind it.
#>
function Start-Claude {
    # 1. Start menu entry (matched loosely: the display name is localizable).
    $app = $null
    try {
        $app = Get-StartApps -ErrorAction Stop |
               Where-Object { $_.AppID -like 'Claude_*' -or $_.Name -eq 'Claude' } |
               Select-Object -First 1
    } catch { $app = $null }
    if ($app) {
        Start-Process "shell:AppsFolder\$($app.AppID)"
        Write-Ok "Claude launched."
        return
    }

    $install = Get-ClaudeInstall

    # 2. The app user model id we derived from the package manifest.
    if ($install -and $install.AppUserModelId) {
        try {
            Start-Process "shell:AppsFolder\$($install.AppUserModelId)" -ErrorAction Stop
            Write-Ok "Claude launched."
            return
        } catch { }
    }

    # 3. An unpackaged install is just an executable.
    if ($install -and $install.Kind -eq 'Classic') {
        $exe = Get-ChildItem -LiteralPath $install.InstallLocation -Filter 'Claude.exe' -File -Recurse -ErrorAction SilentlyContinue |
               Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($exe) {
            try {
                Start-Process -FilePath $exe.FullName -ErrorAction Stop
                Write-Ok "Claude launched."
                return
            } catch { }
        }
    }

    Write-Warn "Couldn't launch Claude automatically. Please open it from the Start menu."
}

# ----------------------------------------------------------------- paths ----

function Get-ClaudeAppDataPath { return (Join-Path $env:APPDATA 'Claude') }

<#
The state of CLAUDE_USER_DATA_DIR, which is not one value but three.

$env:CLAUDE_USER_DATA_DIR is only this process's copy, inherited from whatever
started it. The durable setting lives in the registry, and a process that was
already running when it was set still has the old environment. Reading only
$env: therefore reports "not set" on a machine where it IS set and merely not
picked up yet -- the single most confusing state to be diagnosing, because
Claude is still writing to its old location while the fix looks applied.

Returns:
  Process    this process's value (may be stale)
  User       the persisted per-user value (what actually matters)
  Machine    the persisted system-wide value, if an admin set one
  Effective  what a NEWLY started Claude would use
  Pending    the persisted value differs from this process's, so anything
             started before it was set is still on the old location
#>
function Get-ClaudeUserDataDirSetting {
    $process = $env:CLAUDE_USER_DATA_DIR
    $user    = $null
    $machine = $null
    try { $user    = [Environment]::GetEnvironmentVariable('CLAUDE_USER_DATA_DIR', 'User') } catch { }
    try { $machine = [Environment]::GetEnvironmentVariable('CLAUDE_USER_DATA_DIR', 'Machine') } catch { }

    # A user variable wins over a machine one, which is how Windows composes
    # the environment for a logon session.
    $effective = $user
    if (-not $effective) { $effective = $machine }
    if (-not $effective) { $effective = $process }

    $norm = {
        param($v)
        if (-not $v) { return '' }
        return $v.Trim().TrimEnd('\').ToLowerInvariant()
    }
    $pending = ((& $norm $effective) -ne (& $norm $process))

    return [pscustomobject]@{
        Process   = $process
        User      = $user
        Machine   = $machine
        Effective = $effective
        Pending   = $pending
    }
}

<#
The folder Claude's data is in, as best we can tell, for read-only inspection.

Prefers the persisted CLAUDE_USER_DATA_DIR over this process's copy, so the
session and log readers look in the right place even when run from a shell that
started before the variable was set.
#>
function Get-ClaudeEffectiveDataPath {
    $setting = Get-ClaudeUserDataDirSetting
    if ($setting.Effective -and (Test-Path -LiteralPath $setting.Effective)) {
        return $setting.Effective
    }
    return (Get-ClaudeAppDataPath)
}

<#
Where the app writes main.log.

For the packaged app that is %LOCALAPPDATA%\Claude\logs, which the package
manifest excludes from virtualization, so it stays readable whatever happens to
the data folder. When CLAUDE_USER_DATA_DIR is set the app redirects logs to
"<DataDir>\Logs". An unpackaged install writes inside its own data folder, so
%APPDATA%\Claude\logs is checked too.

Every candidate is tried and the most recently written one wins, so this stays
right across a relocation instead of depending on which layout is in force.
#>
function Get-ClaudeLogPath {
    $candidates = @()
    # Both the persisted setting and this process's copy: during a relocation
    # they differ, and the newest log is the one that tells the truth.
    $setting = Get-ClaudeUserDataDirSetting
    foreach ($d in @($setting.Effective, $setting.Process)) {
        if (-not $d) { continue }
        $candidates += (Join-Path $d 'Logs\main.log')
        $candidates += (Join-Path $d 'logs\main.log')
    }
    $candidates += (Join-Path $env:LOCALAPPDATA 'Claude\logs\main.log')
    $candidates += (Join-Path $env:APPDATA 'Claude\logs\main.log')
    $candidates += (Join-Path $env:APPDATA 'Claude\Logs\main.log')

    $best     = $null
    $bestTime = [datetime]::MinValue
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) {
            $t = (Get-Item -LiteralPath $c -Force).LastWriteTime
            if ($t -gt $bestTime) { $bestTime = $t; $best = $c }
        }
    }
    return $best
}

function Get-FolderSize($path) {
    $sum = (Get-ChildItem -LiteralPath $path -Recurse -Force -File -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum).Sum
    if ($null -eq $sum) { return [int64]0 }
    return [int64]$sum
}

<#
Checks a proposed destination before anything is copied into it.

Every one of these has a failure mode that only shows up on someone else's
machine, and most of them surface as a half-copied data folder rather than a
clean error:

  missing drive      robocopy creates nothing and the junction points nowhere
  non-NTFS           FAT32/exFAT cannot hold a junction at all, and lose the
                     ACLs and case behaviour Chromium's profile relies on
  removable/network  the data folder disappears when the drive is unplugged or
                     the share is unavailable, and Claude starts up empty
  no free space      robocopy fails part-way through the copy
  inside the source  copying a folder into itself recurses
  virtualized        the destination has the very problem we are escaping

Returns an object rather than throwing, so a caller can decide what is fatal
and what is only a warning. $r.Ok is false only for things that cannot work.
#>
function Test-DestinationSuitable {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$SourcePath,
        [int64]$RequiredBytes = 0,
        [switch]$NeedsJunctionSupport,
        # For callers where the data is supposed to be there already (a layout
        # that links into an existing folder rather than copying into a new
        # one), so "exists and is not empty" is the expected state, not a risk.
        [switch]$ExpectExisting,
        $Package
    )

    $errors   = @()
    $warnings = @()
    $info     = @()

    $full = $Path
    try { $full = [IO.Path]::GetFullPath($Path) } catch { }

    if ($full -notmatch '^[A-Za-z]:\\') {
        $errors += "Must be a full local path with a drive letter (got '$Path'). Network and UNC paths are not supported."
        return [pscustomobject]@{ Ok = $false; Errors = $errors; Warnings = $warnings; Info = $info; FullPath = $full }
    }

    $driveLetter = $full.Substring(0, 2)

    # Drive facts. Win32_LogicalDisk DriveType: 2 removable, 3 fixed, 4 network,
    # 5 optical, 6 RAM disk.
    $disk = $null
    try {
        $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$driveLetter'" -ErrorAction Stop
    } catch { $disk = $null }

    if (-not $disk) {
        if (-not (Test-Path -LiteralPath ($driveLetter + '\'))) {
            $errors += "Drive $driveLetter does not exist on this machine."
            return [pscustomobject]@{ Ok = $false; Errors = $errors; Warnings = $warnings; Info = $info; FullPath = $full }
        }
        $warnings += "Could not read the properties of drive $driveLetter; skipping the filesystem and free-space checks."
    } else {
        $fs = $disk.FileSystem
        if ($fs) { $info += "Drive $driveLetter is $fs." }

        if ($fs -and $fs -ne 'NTFS') {
            if ($NeedsJunctionSupport) {
                $errors += "Drive $driveLetter is $fs. A junction needs NTFS, so this layout cannot work here."
            } else {
                $warnings += "Drive $driveLetter is $fs, not NTFS. Chromium's profile relies on NTFS semantics; sign-in and cache corruption are likely."
            }
        }

        switch ([int]$disk.DriveType) {
            2 { $warnings += "Drive $driveLetter is removable. Claude will start up empty and signed out whenever it is not attached." }
            4 { $errors   += "Drive $driveLetter is a network drive. Claude's databases cannot live on one." }
            5 { $errors   += "Drive $driveLetter is optical media and cannot be written to." }
        }

        if ($RequiredBytes -gt 0 -and $null -ne $disk.FreeSpace) {
            # 15% headroom: the copy is not the end of it, the app keeps writing.
            $needed = [int64]($RequiredBytes * 1.15)
            if ([int64]$disk.FreeSpace -lt $needed) {
                $errors += ("Drive {0} has {1:N1} GB free but about {2:N1} GB is needed (data plus headroom)." -f
                            $driveLetter, ([double]$disk.FreeSpace / 1GB), ([double]$needed / 1GB))
            } else {
                $info += ("Free space on {0}: {1:N1} GB (need about {2:N1} GB)." -f
                          $driveLetter, ([double]$disk.FreeSpace / 1GB), ([double]$needed / 1GB))
            }
        }
    }

    # Copying a folder into its own subtree recurses until the disk fills.
    if ($SourcePath) {
        $srcFull = $SourcePath
        try { $srcFull = [IO.Path]::GetFullPath($SourcePath) } catch { }
        $srcPrefix = $srcFull.TrimEnd('\') + '\'
        if ($full.TrimEnd('\') -eq $srcFull.TrimEnd('\')) {
            $errors += "The destination is the source folder."
        } elseif ($full.StartsWith($srcPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            $errors += "The destination is inside the source folder ($srcFull), which would copy it into itself."
        }
    }

    # No point escaping virtualization by landing somewhere virtualized.
    if ($Package -and (Test-PathVirtualized -Path $full -Package $Package)) {
        $errors += "The destination is itself inside a location the Claude package virtualizes, so it has the same problem."
    }

    # A system folder is a bad home for app data even where it is writable.
    foreach ($bad in @($env:SystemRoot, (Join-Path $env:ProgramFiles 'WindowsApps'))) {
        if ($bad -and $full.StartsWith($bad, [StringComparison]::OrdinalIgnoreCase)) {
            $errors += "The destination is inside $bad, which is managed by Windows."
        }
    }

    if ($ExpectExisting) {
        if (-not (Test-Path -LiteralPath $full)) {
            $errors += "$full does not exist. This layout links into a folder the data has already been moved to."
        }
    } elseif (Test-Path -LiteralPath $full) {
        # An existing non-empty folder would be merged into, not replaced.
        $existing = @(Get-ChildItem -LiteralPath $full -Force -ErrorAction SilentlyContinue)
        if ($existing.Count -gt 0) {
            $warnings += "$full already exists and is not empty ($($existing.Count) item(s)); the copy will merge into it."
        }
    }

    return [pscustomobject]@{
        Ok       = ($errors.Count -eq 0)
        Errors   = $errors
        Warnings = $warnings
        Info     = $info
        FullPath = $full
    }
}

<#
Prints a Test-DestinationSuitable result and stops on anything fatal.
#>
function Assert-DestinationSuitable {
    param(
        [Parameter(Mandatory = $true)]$Result,
        [switch]$WarningsAreFatal
    )
    foreach ($i in $Result.Info)     { Write-Info $i }
    foreach ($w in $Result.Warnings) { Write-Warn $w }
    foreach ($e in $Result.Errors)   { Write-Bad  $e }

    if (-not $Result.Ok) {
        Fail "The destination cannot be used. See the [X] lines above."
    }
    if ($WarningsAreFatal -and $Result.Warnings.Count -gt 0) {
        Fail "Stopping because -StrictVerify was given and the destination raised warnings."
    }
}

function Invoke-Robocopy {
    param(
        [Parameter(Mandatory = $true)][string]$From,
        [Parameter(Mandatory = $true)][string]$To,
        [string[]]$ExcludeDirs = @()
    )
    # /XJ: do not follow junctions while copying, so a linked bulk folder is
    # never silently duplicated into the destination.
    $roboArgs = @("$From", "$To", '/E', '/COPY:DAT', '/DCOPY:DAT', '/R:1', '/W:1',
                  '/NFL', '/NDL', '/NP', '/NJH', '/XJ')
    if ($ExcludeDirs.Count -gt 0) {
        $roboArgs += '/XD'
        $roboArgs += $ExcludeDirs
    }
    & robocopy @roboArgs
    $code = $LASTEXITCODE
    # robocopy: 0-7 = success (with various info), 8+ = failure
    if ($code -ge 8) { throw "robocopy reported failures (exit code $code)." }
    Write-Ok "Copy finished (robocopy exit code $code)."
}

function Remove-StaleTempFiles($dataPath) {
    $stale = @(Get-ChildItem -LiteralPath $dataPath -Recurse -Force -Filter '*.json.tmp' -ErrorAction SilentlyContinue)
    foreach ($f in $stale) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
    Write-Ok "Removed $($stale.Count) stale *.json.tmp leftover(s)."
}

function Clear-ClaudeCaches($dataPath) {
    $caches = 'Cache', 'Code Cache', 'GPUCache', 'DawnCache', 'DawnGraphiteCache',
              'DawnWebGPUCache', 'Service Worker\CacheStorage'
    foreach ($c in $caches) {
        $p = Join-Path $dataPath $c
        if (Test-Path -LiteralPath $p) { Remove-DirectorySafely $p }
    }
    Write-Ok "Caches cleared (they rebuild automatically)."
}

# -------------------------------------------------------------- sessions ----

<#
What the Code tab actually reads.

Claude stores Claude Code sessions per signed-in identity, under

    <data>\claude-code-sessions\<accountId>\<orgId>\local_*.json

and loads ONLY the folder for the account and org that is signed in right now
("Loaded 0 persisted sessions from ..." in main.log). So sessions can be
present on disk and still not be listed, when the app is signed in as a
different account or org than the one that wrote them. That is a SEPARATE
problem from the write failure, and relinking anything will not fix it.
#>
function Get-ClaudeSessionInventory {
    param([string]$DataPath)

    if (-not $DataPath) { $DataPath = Get-ClaudeEffectiveDataPath }
    $out = @()
    foreach ($store in @('claude-code-sessions', 'local-agent-mode-sessions')) {
        $root = Join-Path $DataPath $store
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($acct in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            foreach ($org in (Get-ChildItem -LiteralPath $acct.FullName -Directory -ErrorAction SilentlyContinue)) {
                $files = @(Get-ChildItem -LiteralPath $org.FullName -Filter 'local_*.json' -File -ErrorAction SilentlyContinue)
                $newest = $null
                if ($files.Count -gt 0) {
                    $newest = ($files | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
                }
                $out += [pscustomobject]@{
                    Store        = $store
                    AccountId    = $acct.Name
                    OrgId        = $org.Name
                    SessionCount = $files.Count
                    Newest       = $newest
                    Path         = $org.FullName
                }
            }
        }
    }
    return $out
}

<#
Where Claude Code keeps its conversation transcripts.

The app's session record under claude-code-sessions holds only metadata (title,
cwd, model, timestamps) plus a cliSessionId. The conversation itself lives in a
separate .jsonl file named after that cliSessionId, which is why transcripts
survive even when the app will not list the session.
#>
function Get-ClaudeProjectsPath {
    if ($env:CLAUDE_CONFIG_DIR) { return (Join-Path $env:CLAUDE_CONFIG_DIR 'projects') }
    return (Join-Path $env:USERPROFILE '.claude\projects')
}

function Get-ClaudeTranscriptIndex {
    $root  = Get-ClaudeProjectsPath
    $index = @{}
    if (-not (Test-Path -LiteralPath $root)) { return $index }
    foreach ($f in (Get-ChildItem -LiteralPath $root -Recurse -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)) {
        $key = $f.BaseName
        if (-not $index.ContainsKey($key)) { $index[$key] = $f }
    }
    return $index
}

function ConvertFrom-EpochMs($ms) {
    if ($null -eq $ms) { return $null }
    try { return [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$ms).LocalDateTime }
    catch { return $null }
}

<#
One object per Claude Code session record on disk, with its account/org, its
metadata and the transcript it points at.
#>
function Get-ClaudeSessionRecords {
    param(
        [string]$DataPath,
        [string]$Store = 'claude-code-sessions'
    )

    if (-not $DataPath) { $DataPath = Get-ClaudeEffectiveDataPath }
    $root = Join-Path $DataPath $Store
    if (-not (Test-Path -LiteralPath $root)) { return @() }

    $transcripts = Get-ClaudeTranscriptIndex
    $out = @()

    foreach ($acct in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
        foreach ($org in (Get-ChildItem -LiteralPath $acct.FullName -Directory -ErrorAction SilentlyContinue)) {
            foreach ($f in (Get-ChildItem -LiteralPath $org.FullName -Filter 'local_*.json' -File -ErrorAction SilentlyContinue)) {
                $j = $null
                try { $j = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop | ConvertFrom-Json }
                catch { $j = $null }

                $cli = $null
                if ($j) { $cli = $j.cliSessionId }
                $tp   = $null
                $tlen = $null
                if ($cli -and $transcripts.ContainsKey($cli)) {
                    $tp   = $transcripts[$cli].FullName
                    $tlen = $transcripts[$cli].Length
                }

                $title = '(no title)'
                if ($j -and $j.title) { $title = $j.title }

                $out += [pscustomobject]@{
                    SessionId      = $f.BaseName
                    CliSessionId   = $cli
                    Title          = $title
                    Cwd            = $(if ($j) { $j.cwd } else { $null })
                    Model          = $(if ($j) { $j.model } else { $null })
                    IsArchived     = $(if ($j) { [bool]$j.isArchived } else { $false })
                    CreatedAt      = $(if ($j) { ConvertFrom-EpochMs $j.createdAt } else { $null })
                    LastActivityAt = $(if ($j) { ConvertFrom-EpochMs $j.lastActivityAt } else { $null })
                    AccountId      = $acct.Name
                    OrgId          = $org.Name
                    RecordPath     = $f.FullName
                    RecordSize     = $f.Length
                    TranscriptPath = $tp
                    TranscriptSize = $tlen
                    Readable       = [bool]$j
                }
            }
        }
    }
    return $out
}

# Reads the account and org the app last initialised, from its own log.
function Get-ClaudeActiveIdentity {
    $log = Get-ClaudeLogPath
    if (-not $log) { return $null }
    $hits = @(Select-String -LiteralPath $log -Pattern 'accountId=([0-9a-f]{8}-[0-9a-f-]+), orgId=([0-9a-f]{8}-[0-9a-f-]+)' -ErrorAction SilentlyContinue |
              Select-Object -Last 1)
    if ($hits.Count -eq 0) { return $null }
    $m = $hits[0].Matches[0]
    return [pscustomobject]@{
        AccountId = $m.Groups[1].Value
        OrgId     = $m.Groups[2].Value
    }
}
