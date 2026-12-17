<#
.SYNOPSIS
    Fixes "Claude Code sessions disappear after reopening Claude" on a machine
    where %APPDATA%\Claude was turned into a junction, by making that path a
    real folder again and linking only the bulk subfolders.

.DESCRIPTION
    Why the junction breaks sessions
      The Claude desktop app is an MSIX package whose manifest enables
      FileSystemWriteVirtualization, so %APPDATA%\Claude is a copy-on-write
      virtualized path. A reparse point at the root of one breaks the
      FILE_CREATE disposition: an exclusive create of a brand-new name returns
      ERROR_FILE_EXISTS and directory creates are silently dropped, while
      plain overwrites keep working.

      Claude saves every durable record atomically - create "<name>.tmp" with
      an exclusive create, write it, rename it over the real file - so the app
      runs normally but never saves a Claude Code session,
      claude_desktop_config.json, a plugin manifest or the device registry:

        [error] Failed to save session local_...: EEXIST ... local_....json.tmp
        [error] Error writing config file: EEXIST ... claude_desktop_config.json.tmp
        [warn]  [device-registry] row-PK cache write failed EEXIST ...

    What this script does
      Most of the data is a handful of big binary folders - the VM image in
      vm_bundles is normally over 95% of it - so:

        %APPDATA%\Claude                 becomes a real folder on C: again
        %APPDATA%\Claude\vm_bundles      junction -> <Destination>\vm_bundles
        %APPDATA%\Claude\claude-code     junction -> <Destination>\claude-code
        %APPDATA%\Claude\claude-code-vm  junction -> <Destination>\claude-code-vm

      The bulk folders are never copied - they stay on the other drive - so
      you keep essentially all of the space saving, while session records,
      claude_desktop_config.json and the plugin manifests live on a plain C:
      folder that handles atomic writes correctly.

    A caveat worth knowing
      The linked bulk folders are themselves reparse points inside the same
      virtualized location, and the app does create directories inside them
      (claude-code\<version>, for example, when Claude Code updates). This
      script now probes inside every link it creates and tells you if they
      stayed broken, instead of assuming they are fine.

      If they are, prefer .\Set-ClaudeDataDir.ps1, which uses the app's own
      CLAUDE_USER_DATA_DIR override and needs no junction anywhere.

.PARAMETER Destination
    The folder the data was moved to, e.g. D:\Claude\AppData-Claude.
    By default the current junction's own target is used.

.PARAMETER BulkFolders
    Folders to leave on the other drive and link back. Default:
    vm_bundles, claude-code, claude-code-vm.

.PARAMETER CleanTarget
    After the copy, delete the small leftovers at the destination so it holds
    only the linked bulk folders. Off by default; the leftovers are harmless.

.PARAMETER StrictVerify
    Roll the whole change back if ANY probed directory fails, including the
    linked bulk folders. By default a bulk-folder failure is reported loudly
    but the change is kept, because sessions and config are already fixed.

.PARAMETER AllowSelfTerminate
    Permit running from inside Claude, which will kill this script when
    Claude closes. Not recommended.

.PARAMETER Help
    Show this help. Also works as -h, --help or /?.

.EXAMPLE
    .\Split-ClaudeData.ps1
    .\Split-ClaudeData.ps1 -Destination "D:\Claude\AppData-Claude" -CleanTarget

.NOTES
    Closes Claude while it runs, so start it from a PowerShell window of your
    own rather than from a terminal inside Claude:
      powershell -ExecutionPolicy Bypass -File .\Split-ClaudeData.ps1
#>

[CmdletBinding()]
param(
    [string]$Destination,
    [string[]]$BulkFolders = @('vm_bundles', 'claude-code', 'claude-code-vm'),
    [switch]$CleanTarget,
    [switch]$StrictVerify,
    [switch]$AllowSelfTerminate,
    [Alias('h')]
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\ClaudeRelocate.Common.ps1"

if ($Help -or $Destination -in @('--help', '-help', '/?', '/h', 'help', '-?')) {
    Get-Help $PSCommandPath -Detailed
    exit 0
}

# Stop on an unsupported host before anything is inspected or changed.
Assert-SupportedHost

function Restore-OriginalJunction($source, $target) {
    # Never Remove-Item -Recurse here: on PowerShell 5.1 that deletes through
    # a junction into the real data.
    Remove-DirectorySafely $source
    if (-not (New-ClaudeJunction $source $target)) {
        Write-Bad "Could not put the original junction back. Recreate it by hand:"
        Write-Host "    mklink /J `"$source`" `"$target`"" -ForegroundColor Cyan
    }
}

# Directories the app must be able to write atomically for sessions, config
# and plugins to work at all.
function Get-CriticalDirs($dataPath) {
    $dirs = @($dataPath)
    foreach ($store in @('claude-code-sessions', 'local-agent-mode-sessions')) {
        $root = Join-Path $dataPath $store
        foreach ($a in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            foreach ($o in (Get-ChildItem -LiteralPath $a.FullName -Directory -ErrorAction SilentlyContinue)) {
                $dirs += $o.FullName
            }
        }
    }
    foreach ($n in @('rpm', 'plugin-list')) {
        $p = Join-Path $dataPath $n
        if (Test-Path -LiteralPath $p) { $dirs += $p }
    }
    return @($dirs | Select-Object -Unique)
}

$Source = Get-ClaudeAppDataPath

# ---------------------------------------------------------------- checks ----

Write-Step "Checking $Source"

if (-not (Test-Path -LiteralPath $Source)) { Fail "$Source not found. Is the Claude desktop app installed?" }

if (-not (Test-IsJunction $Source)) {
    Write-Ok "$Source is already a real folder, not a junction."
    $probe = Test-WriteDispositions -Dir $Source
    if ($probe.Reason) { Fail ("It still does not handle atomic writes: " + $probe.Reason) }
    Write-Ok "Atomic writes work."

    if ($CleanTarget) {
        if (-not $Destination) {
            Fail "Pass -Destination to say which folder to clean, e.g. -Destination `"D:\Claude\AppData-Claude`" -CleanTarget"
        }
        $Destination = [IO.Path]::GetFullPath($Destination.Trim().Trim('"').TrimEnd('\'))
        if (-not (Test-Path -LiteralPath $Destination)) { Fail "$Destination does not exist." }
        $keep = @()
        foreach ($b in $BulkFolders) {
            if (Test-IsJunction (Join-Path $Source $b)) { $keep += $b }
        }
        Write-Step "Cleaning stale leftovers at $Destination"
        Write-Info "Keeping (still linked from $Source): $($keep -join ', ')"
        $ans = Read-Host "    Delete everything else there? (y/N)"
        if ($ans -notmatch '^[Yy]') { Write-Host "Cancelled."; exit 0 }
        Get-ChildItem -LiteralPath $Destination -Force -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.PSIsContainer -and ($keep -contains $_.Name)) { return }
            if ($_.PSIsContainer) { Remove-DirectorySafely $_.FullName }
            else { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
        }
        Write-Ok "Destination now holds only: $($keep -join ', ')"
        exit 0
    }

    Write-Ok "Nothing to do here."
    exit 0
}

$currentTarget = Get-JunctionTarget $Source
Write-Ok "Junction -> $currentTarget"

if (-not $Destination) { $Destination = $currentTarget }
$Destination = $Destination.Trim().Trim('"').TrimEnd('\')
if ($Destination -notmatch '^[A-Za-z]:\\') {
    Fail "The destination must be a full local path with a drive letter, e.g. D:\Claude\AppData-Claude."
}
$Destination = [IO.Path]::GetFullPath($Destination)
if (-not (Test-Path -LiteralPath $Destination)) { Fail "Destination folder $Destination does not exist." }

$pkg = Get-ClaudeInstall
if ($pkg -and $pkg.Kind -eq 'Msix' -and $pkg.FileSystemWriteVirtualization -ne $false) {
    Write-Info "This Claude package virtualizes AppData writes, which is why the"
    Write-Info "junction at $Source breaks atomic writes."
}
if ($pkg -and $pkg.Kind -eq 'Classic') {
    Write-Info "This is an unpackaged install, so nothing is virtualized and a plain"
    Write-Info "junction works. Move-ClaudeData.ps1 is simpler on this machine."
}

# This layout leaves junctions pointing into $Destination, so it must be NTFS
# and it must still be there every time Claude starts.
Write-Step "Checking the destination"
$check = Test-DestinationSuitable -Path $Destination -NeedsJunctionSupport -ExpectExisting -Package $pkg
Assert-DestinationSuitable -Result $check -WarningsAreFatal:$StrictVerify

$sysRoot = [IO.Path]::GetPathRoot($env:APPDATA)
$present = @($BulkFolders | Where-Object { Test-Path -LiteralPath (Join-Path $Destination $_) })
if ($present.Count -eq 0) {
    Fail ("None of the bulk folders ({0}) exist at $Destination. Pass -BulkFolders with the names you want to keep off C:." -f ($BulkFolders -join ', '))
}

$smallSize = 0
Get-ChildItem -LiteralPath $Destination -Force -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.PSIsContainer -and ($present -contains $_.Name)) { return }
    if ($_.PSIsContainer) { $smallSize += Get-FolderSize $_.FullName }
    elseif ($null -ne $_.Length) { $smallSize += [int64]$_.Length }
}
$free = (New-Object IO.DriveInfo $sysRoot).AvailableFreeSpace

Write-Host ""
Write-Info "Staying at $Destination (linked back, never copied):"
foreach ($b in $present) {
    $s = Get-FolderSize (Join-Path $Destination $b)
    Write-Info ("  {0,-24} {1,8:N2} GB" -f $b, ($s / 1GB))
}
Write-Info ("Copying back to {0}: {1:N2} GB" -f $Source, ($smallSize / 1GB))
Write-Info ("Free on {0}        : {1:N2} GB" -f $sysRoot.TrimEnd('\'), ($free / 1GB))

if ($free -lt ($smallSize * 1.2)) { Fail "Not enough free space on $sysRoot." }

$ans = Read-Host "`nProceed? (y/N)"
if ($ans -notmatch '^[Yy]') { Write-Host "Cancelled."; exit 0 }

Assert-NotInsideClaude -AllowSelfTerminate:$AllowSelfTerminate -ScriptPath $PSCommandPath

# ---------------------------------------------------------------- do it -----

Write-Step "Closing Claude"
Stop-Claude

Write-Step "Replacing the junction with a real folder"
Remove-Junction $Source
Write-Ok "Junction removed (all data still at $Destination)."

try {
    New-Item -ItemType Directory -Path $Source -Force | Out-Null

    Write-Step "Copying the small state back to $Source"
    $xd = @()
    foreach ($b in $present) { $xd += (Join-Path $Destination $b) }
    Invoke-Robocopy -From $Destination -To $Source -ExcludeDirs $xd

    Write-Step "Clearing stale *.json.tmp leftovers"
    Remove-StaleTempFiles $Source

    Write-Step "Linking the bulk folders back"
    foreach ($b in $present) {
        $linkPath = Join-Path $Source $b
        $linkTo   = Join-Path $Destination $b
        # Remove-DirectorySafely, not Remove-Item -Recurse: if $linkPath were
        # already a junction, -Recurse would delete the real data behind it.
        Remove-DirectorySafely $linkPath
        if (-not (New-ClaudeJunction $linkPath $linkTo)) {
            throw "Could not link $linkPath -> $linkTo"
        }
        Write-Ok "$b -> $linkTo"
    }
} catch {
    Write-Warn "Failed: $($_.Exception.Message)"
    Write-Warn "Putting the original junction back..."
    Restore-OriginalJunction $Source $Destination
    Fail "Nothing was lost - your data is still at $Destination and $Source points at it again."
}

# --------------------------------------------------------------- verify -----

Write-Step "Verifying atomic writes where the app saves its state"

$criticalBad = @()
foreach ($d in (Get-CriticalDirs $Source)) {
    $r = Test-WriteDispositions -Dir $d
    if ($r.Reason) {
        $criticalBad += ("{0} : {1}" -f $d, $r.Reason)
        Write-Bad $d
    } else {
        Write-Ok $d
    }
}

if ($criticalBad.Count -gt 0) {
    foreach ($b in $criticalBad) { Write-Warn $b }
    Write-Warn "Putting the original junction back..."
    Restore-OriginalJunction $Source $Destination
    Fail @"
Sessions and config still could not be saved, so this layout does not help on
this machine. Your data is intact at $Destination and $Source points at it
again.

Use the app's own override instead, which needs no junction:
    .\Set-ClaudeDataDir.ps1 -DataDir "$Destination"
"@
}
Write-Ok "Sessions, config and plugin state can all be saved."

# The linked bulk folders are reparse points inside the same virtualized
# location, so they have to be probed too rather than assumed healthy.
Write-Step "Verifying inside the linked bulk folders"
$bulkBad = @()
foreach ($b in $present) {
    $linkPath = Join-Path $Source $b
    $r = Test-WriteDispositions -Dir $linkPath
    if ($r.Reason) {
        $bulkBad += $b
        Write-Bad ("{0} : {1}" -f $linkPath, $r.Reason)
    } else {
        Write-Ok $linkPath
    }
}

if ($bulkBad.Count -gt 0) {
    Write-Host ""
    Write-Warn "These linked folders still cannot do an exclusive create or mkdir:"
    foreach ($b in $bulkBad) { Write-Info ("  " + $b) }
    Write-Info ""
    Write-Info "Sessions, config and plugins are fixed, but the app also creates"
    Write-Info "directories inside those folders - claude-code\<version> when Claude"
    Write-Info "Code updates, and skill downloads - so those operations will keep"
    Write-Info "failing. Options:"
    Write-Info "  - .\Set-ClaudeDataDir.ps1 -DataDir `"$Destination`"   (no junctions at all)"
    Write-Info "  - re-run with -BulkFolders listing only the folders that passed,"
    Write-Info "    which copies the failing ones back onto C:"

    if ($StrictVerify) {
        Write-Warn "-StrictVerify given: rolling back."
        Restore-OriginalJunction $Source $Destination
        Fail "Rolled back. Your data is still at $Destination."
    }
} else {
    Write-Ok "All linked bulk folders behave correctly too."
}

# -------------------------------------------------------------- finish ------

if ($CleanTarget) {
    Write-Step "Cleaning the small leftovers at $Destination"
    Get-ChildItem -LiteralPath $Destination -Force -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.PSIsContainer -and ($present -contains $_.Name)) { return }
        if ($_.PSIsContainer) { Remove-DirectorySafely $_.FullName }
        else { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
    }
    Write-Ok "Destination now holds only: $($present -join ', ')"
} else {
    Write-Warn "The small leftovers at $Destination are now stale copies. Delete them when you are happy:"
    Write-Info "  .\Split-ClaudeData.ps1 -Destination `"$Destination`" -CleanTarget"
}

Write-Host "`nDone." -ForegroundColor Green
Write-Host "Start Claude, open a Claude Code session, send one message, then fully" -ForegroundColor Green
Write-Host "quit from the system tray and reopen - the session should still be listed." -ForegroundColor Green
Write-Host "Check with:" -ForegroundColor Green
Write-Host "  .\Test-ClaudePaths.ps1" -ForegroundColor Cyan
