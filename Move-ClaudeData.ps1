<#
.SYNOPSIS
    Moves the Claude desktop app data (%APPDATA%\Claude) to another drive and
    leaves a junction in its place.

.DESCRIPTION
    IMPORTANT - read this before using it
      This junction-at-the-root approach does NOT work with the current Claude
      desktop app on Windows. Claude ships as an MSIX package whose manifest
      enables FileSystemWriteVirtualization, which makes %APPDATA%\Claude a
      copy-on-write virtualized path. A reparse point at the root of one
      breaks the FILE_CREATE disposition: an exclusive create of a brand-new
      name returns ERROR_FILE_EXISTS and directory creates are silently
      dropped, while plain overwrites keep working.

      Claude saves every durable record atomically - create "<name>.tmp" with
      an exclusive create, write it, rename it over the real file - so with
      the junction in place the app starts and runs normally but never saves
      a Claude Code session, claude_desktop_config.json, a plugin manifest or
      the device registry again. Sessions then vanish on the next launch, and
      because the device credential can never be written the sign-in
      eventually goes stale and the app signs you out.

      So this script now detects that situation and refuses up front, rather
      than copying gigabytes and rolling back at the last step. Use instead:

        .\Set-ClaudeDataDir.ps1   the app's own CLAUDE_USER_DATA_DIR override,
                                  no junction anywhere (recommended)
        .\Split-ClaudeData.ps1    keep %APPDATA%\Claude a real folder and link
                                  only the bulk subfolders

      Pass -Force to move anyway. The verification step will still roll the
      move back if atomic writes fail, so -Force mostly just wastes a copy.

    Steps performed
      1. Validates the source, the destination and free space, and checks
         whether the destination path would be virtualized.
      2. Closes Claude (asking it to quit before forcing).
      3. Copies the data with robocopy and verifies the copy.
      4. Renames the original folder to Claude.bak (backup).
      5. Creates a junction %APPDATA%\Claude -> <Destination>\AppData-Claude.
      6. Verifies that atomic writes work through the junction, and rolls the
         move back if they do not.
      7. Clears Chromium/Electron caches (prevents the blank-screen issue).
      8. Lets you test Claude, then optionally deletes the backup.

    Use -Rollback to undo the move and put the data back on C:.

.PARAMETER Destination
    Base folder to move the data into, e.g. D:\Apps\Claude or D:\ClaudeData.
    Data is placed in <Destination>\AppData-Claude.
    If omitted, you will be prompted for it.

.PARAMETER KeepBackup
    Do not offer to delete the Claude.bak backup at the end.

.PARAMETER Rollback
    Undo a previous move: removes the junction and restores the data to
    %APPDATA%\Claude (from Claude.bak if present, otherwise copied back
    from the destination).

.PARAMETER Force
    Proceed even though the junction layout is known not to work with a
    virtualized AppData path.

.PARAMETER AllowSelfTerminate
    Permit running from inside Claude, which will kill this script when
    Claude closes. Not recommended.

.PARAMETER Help
    Show this help. Also works as -h, --help or /?.

.EXAMPLE
    .\Move-ClaudeData.ps1 --help
    .\Move-ClaudeData.ps1 -Destination "D:\Claude"
    .\Move-ClaudeData.ps1 -Rollback -Destination "D:\Claude"

.NOTES
    Run it from a PowerShell window of your own, NOT from a terminal inside
    Claude:
      powershell -ExecutionPolicy Bypass -File .\Move-ClaudeData.ps1
#>

[CmdletBinding()]
param(
    [string]$Destination,
    [switch]$KeepBackup,
    [switch]$Rollback,
    [switch]$Force,
    [switch]$AllowSelfTerminate,
    [Alias('h')]
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\ClaudeRelocate.Common.ps1"

# Support -Help, -h, --help, /?, help (PowerShell passes "--help" as a plain string)
if ($Help -or $Destination -in @('--help', '-help', '/?', '/h', 'help', '-?')) {
    Get-Help $PSCommandPath -Detailed
    exit 0
}

# Stop on an unsupported host before anything is inspected or changed.
Assert-SupportedHost

# ---------- paths ----------
$Source = Get-ClaudeAppDataPath
$Backup = Join-Path $env:APPDATA 'Claude.bak'

# A rollback does not need -Destination: the junction already records where
# the data went, and that target is what the rollback trusts anyway.
if (-not $Destination -and $Rollback -and (Test-IsJunction $Source)) {
    $Destination = Split-Path -Parent (Get-JunctionTarget $Source)
    Write-Info "Taking the destination from the junction: $Destination"
}

if (-not $Destination) {
    $Destination = Read-Host "Enter the destination folder for Claude data (e.g. D:\Claude)"
}
$Destination = $Destination.Trim().Trim('"').TrimEnd('\')
if (-not $Destination) { Fail "No destination given." }

# Junctions only work with local drives, so require a drive-letter path
if ($Destination -notmatch '^[A-Za-z]:\\') {
    Fail "Destination must be a full local path with a drive letter, e.g. D:\Claude (network paths are not supported)."
}
$Destination = [IO.Path]::GetFullPath($Destination)
$Target      = Join-Path $Destination 'AppData-Claude'

$driveRoot = [IO.Path]::GetPathRoot($Destination)
if (-not (Test-Path -LiteralPath $driveRoot)) { Fail "Drive $driveRoot does not exist." }

# ======================================================================
# ROLLBACK
# ======================================================================
if ($Rollback) {
    Write-Step "Rolling back: restoring Claude data to $Source"

    # Establish where the data is BEFORE removing the junction, and prefer the
    # junction's own target over the -Destination that was passed: otherwise a
    # wrong -Destination removes the link and then fails with nothing to
    # restore from, leaving no %APPDATA%\Claude at all.
    $junctionTarget = Get-JunctionTarget $Source
    if ($junctionTarget) { Write-Info "$Source is a junction -> $junctionTarget" }
    elseif (Test-Path -LiteralPath $Source) {
        Fail "$Source is a normal folder, not a junction. Nothing to roll back."
    }

    $restoreFrom = $junctionTarget
    if (-not $restoreFrom) { $restoreFrom = $Target }

    $haveBackup = Test-Path -LiteralPath $Backup
    if (-not $haveBackup -and -not ($restoreFrom -and (Test-Path -LiteralPath $restoreFrom))) {
        Fail "No backup at $Backup and no data at $restoreFrom. Nothing has been changed."
    }

    Assert-NotInsideClaude -AllowSelfTerminate:$AllowSelfTerminate -ScriptPath $PSCommandPath
    Stop-Claude

    if ($junctionTarget) {
        Remove-Junction $Source
        Write-Ok "Junction removed (the data is still at $junctionTarget)."
    }

    if ($haveBackup) {
        Rename-Item -LiteralPath $Backup -NewName 'Claude'
        Write-Ok "Restored from backup (Claude.bak)."
    } else {
        Write-Step "No backup found, copying data back from $restoreFrom"
        New-Item -ItemType Directory -Path $Source -Force | Out-Null
        Invoke-Robocopy -From $restoreFrom -To $Source
    }

    Write-Host "`nRollback complete. Data is back in $Source." -ForegroundColor Green
    if ($restoreFrom) {
        Write-Host "Data at $restoreFrom was left untouched; delete it manually once Claude works." -ForegroundColor Green
    }
    exit 0
}

# ======================================================================
# MOVE
# ======================================================================
Write-Step "Checking current state"

if (Test-IsJunction $Source) {
    $current = Get-JunctionTarget $Source
    Write-Ok "Already moved: $Source is a junction -> $current"
    $probe = Test-WriteDispositions -Dir $Source
    if ($probe.Reason) {
        Write-Bad $probe.Reason
        Write-Warn "That is why Claude Code sessions disappear and the sign-in goes stale."
        Write-Info "Fix it with either:"
        Write-Info "  .\Set-ClaudeDataDir.ps1 -DataDir `"$current`"   (recommended)"
        Write-Info "  .\Split-ClaudeData.ps1 -Destination `"$current`""
        exit 1
    }
    exit 0
}
if (-not (Test-Path -LiteralPath $Source)) {
    Fail "$Source not found. Is the Claude desktop app installed and opened at least once?"
}
if ($Target.StartsWith($Source, [StringComparison]::OrdinalIgnoreCase)) {
    Fail "Destination cannot be inside $Source."
}
if (Test-Path -LiteralPath $Backup) {
    Fail "A previous backup exists at $Backup. Delete or rename it first, or run with -Rollback."
}
if ((Test-Path -LiteralPath $Target) -and (Get-ChildItem -LiteralPath $Target -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
    Fail "$Target already contains files. Choose another destination or empty that folder."
}

# The copy runs with /XJ, so junctions inside the source are skipped rather
# than followed (following them risks duplicating many GB, or recursing if one
# ever points at an ancestor). That means a source left behind by
# Split-ClaudeData.ps1 would be copied without its bulk folders, so refuse
# instead of quietly leaving them out.
$linkedSubfolders = @()
foreach ($d in (Get-ChildItem -LiteralPath $Source -Directory -Force -ErrorAction SilentlyContinue)) {
    if (Test-IsJunction $d.FullName) {
        $linkedSubfolders += ("  {0,-24} -> {1}" -f $d.Name, (Get-JunctionTarget $d.FullName))
    }
}
if ($linkedSubfolders.Count -gt 0) {
    Write-Warn "$Source contains linked subfolders:"
    foreach ($l in $linkedSubfolders) { Write-Info $l }
    Fail @"
These are junctions, so their contents would NOT be copied and Claude would
come up missing them.

This looks like a layout created by Split-ClaudeData.ps1. Either keep that
layout, or use the app's own override, which replaces it cleanly:
    .\Set-ClaudeDataDir.ps1 -DataDir "$Target"
"@
}

# ---------- the destination has to be able to hold the data at all ----------
$pkg = Get-ClaudeInstall

Write-Step "Checking the destination"
# -NeedsJunctionSupport: this layout puts a junction at %APPDATA%\Claude
# pointing here, and only NTFS can hold one.
$check = Test-DestinationSuitable -Path $Target -SourcePath $Source `
                                  -RequiredBytes (Get-FolderSize $Source) `
                                  -NeedsJunctionSupport -Package $pkg
Assert-DestinationSuitable -Result $check
Write-Ok "$Target can be used."

# ---------- refuse the known-broken layout before copying anything ----------
if ($pkg -and (Test-PathVirtualized -Path $Source -Package $pkg)) {
    Write-Step "This layout will not work on this machine"
    Write-Warn "$Source is inside a location this Claude package virtualizes."
    Write-Info ""
    Write-Info "A junction at the root of a virtualized path breaks the exclusive"
    Write-Info "create that every atomic save depends on, so Claude would start"
    Write-Info "normally but never save a Claude Code session, its config, its"
    Write-Info "plugin manifests or its device registry - and the sign-in would"
    Write-Info "eventually go stale and sign you out."
    Write-Info ""
    Write-Info "Use one of these instead:"
    Write-Info "  .\Set-ClaudeDataDir.ps1 -DataDir `"$Target`"   (recommended)"
    Write-Info "      sets the app's own CLAUDE_USER_DATA_DIR override; no junction"
    Write-Info "  .\Split-ClaudeData.ps1"
    Write-Info "      keeps $Source a real folder and links only the bulk subfolders"

    if (-not $Force) {
        Write-Host ""
        Write-Host "Stopping here, before copying anything. Pass -Force to move anyway." -ForegroundColor Yellow
        exit 2
    }
    Write-Host ""
    Write-Warn "-Force given: moving anyway. The verification step will roll it back if it fails."
}

$size = Get-FolderSize $Source
$free = (New-Object IO.DriveInfo $driveRoot).AvailableFreeSpace
Write-Ok ("Claude data size : {0:N2} GB" -f ($size / 1GB))
Write-Ok ("Free on {0}     : {1:N2} GB" -f $driveRoot.TrimEnd('\'), ($free / 1GB))
if ($free -lt ($size * 1.1)) { Fail "Not enough free space on $driveRoot." }

Write-Host "`n    From: $Source"
Write-Host "    To  : $Target"
$ans = Read-Host "`nProceed? (y/N)"
if ($ans -notmatch '^[Yy]') { Write-Host "Cancelled."; exit 0 }

Assert-NotInsideClaude -AllowSelfTerminate:$AllowSelfTerminate -ScriptPath $PSCommandPath

Write-Step "Closing Claude"
Stop-Claude

Write-Step "Copying data (this can take a few minutes)"
New-Item -ItemType Directory -Path $Target -Force | Out-Null
try {
    Invoke-Robocopy -From $Source -To $Target
} catch {
    Fail ("$($_.Exception.Message) Nothing was renamed or linked; $Source is untouched.")
}

$copied = Get-FolderSize $Target
if ($copied -lt ($size * 0.98)) {
    Fail ("Copied size ({0:N2} GB) is smaller than source ({1:N2} GB). Original left untouched." -f ($copied / 1GB), ($size / 1GB))
}
Write-Ok "Copy verified."
Remove-StaleTempFiles $Target

Write-Step "Backing up original and creating junction"
Rename-Item -LiteralPath $Source -NewName 'Claude.bak'
Write-Ok "Original renamed to Claude.bak"

# Everything from here on can leave the machine in a half-moved state, so it
# is all inside one try/catch that restores the original on ANY error. The
# previous version called the write probe outside a try block, and because
# the probe could throw (its mkdir check was unguarded) the script could die
# here with the backup renamed and a broken junction left in place.
try {
    if (-not (New-ClaudeJunction $Source $Target)) {
        throw "Could not create the junction at $Source."
    }
    Write-Ok "Junction: $Source -> $Target"

    Write-Step "Verifying atomic writes through the junction"
    $probe = Test-WriteDispositions -Dir $Source
    if ($probe.Reason) {
        Write-Bad $probe.Reason
        Write-Info ("CREATE_NEW    : " + (Get-Win32ErrorText $probe.CreateNew))
        Write-Info ("CREATE_ALWAYS : " + (Get-Win32ErrorText $probe.CreateAlways))
        if ($probe.Mkdir) { Write-Info ("mkdir         : " + $probe.Mkdir) }
        throw "The junction does not handle atomic writes."
    }
    Write-Ok "Exclusive create, rename and directory create all work."
} catch {
    Write-Warn "Rolling the move back: $($_.Exception.Message)"
    if (Test-Path -LiteralPath $Source) {
        if (Test-IsJunction $Source) { Remove-Junction $Source }
        else { Remove-DirectorySafely $Source }
    }
    if (Test-Path -LiteralPath $Backup) {
        Rename-Item -LiteralPath $Backup -NewName 'Claude'
        Write-Ok "Original restored to $Source."
    }
    Fail @"
Claude would start but could never save a Claude Code session, so sessions
would disappear on restart and the sign-in would go stale.

Original restored; the copy at $Target was left in place for you to delete.

Use the app's own override instead, which needs no junction:
    .\Set-ClaudeDataDir.ps1 -DataDir "$Target"
"@
}

Write-Step "Clearing caches"
Clear-ClaudeCaches $Target

Write-Step "Testing"
Start-Claude
Write-Info "Check that Claude opens normally and your chats/sign-in are there."

if ($KeepBackup) {
    Write-Warn "Backup kept at $Backup. Delete it later to free the space:"
    Write-Host "      Remove-Item `"$Backup`" -Recurse -Force"
} else {
    $ok = Read-Host "`nIs Claude working correctly? Delete the backup to free space on C:? (y/N)"
    if ($ok -match '^[Yy]') {
        Remove-DirectorySafely $Backup
        Write-Ok ("Backup deleted. Freed about {0:N2} GB on {1}" -f ($size / 1GB), ([IO.Path]::GetPathRoot($env:APPDATA)))
    } else {
        Write-Warn "Backup kept at $Backup."
        Write-Info "If Claude is broken, undo with:  .\Move-ClaudeData.ps1 -Rollback -Destination `"$Destination`""
    }
}

Write-Host "`nDone. Claude data now lives in $Target" -ForegroundColor Green
