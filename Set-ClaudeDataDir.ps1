<#
.SYNOPSIS
    Moves Claude's data folder to another drive the way the app itself
    supports: the CLAUDE_USER_DATA_DIR environment variable. No junction, so
    none of the MSIX virtualization problems apply.

.DESCRIPTION
    Why not a junction
      The Claude desktop app is an MSIX package whose manifest enables
      FileSystemWriteVirtualization. %APPDATA%\Claude is therefore a
      copy-on-write virtualized path, and a reparse point at the root of one
      breaks the FILE_CREATE disposition: an exclusive create of a brand-new
      name returns ERROR_FILE_EXISTS, while plain overwrites keep working.

      Claude saves every durable record atomically - create "<name>.tmp" with
      an exclusive create, write it, rename it over the real file - so with a
      junction in place the app runs normally but never saves a Claude Code
      session, claude_desktop_config.json, a plugin manifest or the device
      registry again.

    What the app supports instead
      Claude's main process reads CLAUDE_USER_DATA_DIR on startup and calls
      app.setPath("userData", ...) with it, plus app.setPath("logs", ...) to
      "<DataDir>\Logs". Three other code paths branch on the same variable, so
      it is a first-class override rather than a debug hook. Because the
      target is an ordinary folder on another drive, nothing is virtualized
      and atomic writes behave normally.

    What this script does
      1. Checks that the target is a plain local folder outside any
         virtualized location.
      2. Closes Claude.
      3. Gets the data to the target: if %APPDATA%\Claude is already a
          junction pointing there, the data is in place and only the link is
          removed. Otherwise the folder is copied and the original kept as
          Claude.bak.
      4. Sets CLAUDE_USER_DATA_DIR for your user account.
      5. Verifies that atomic writes work at the target.

    Use -Revert to undo: the variable is cleared and the data put back under
    %APPDATA%\Claude.

.PARAMETER DataDir
    Where Claude's data should live, e.g. D:\Claude\AppData-Claude.
    If omitted you are prompted, defaulting to the current junction's target.
    With -Revert, this instead says which folder to restore the data FROM,
    for the case where neither a junction nor the variable can point at it.

.PARAMETER Revert
    Undo: restore %APPDATA%\Claude and clear CLAUDE_USER_DATA_DIR. This also
    undoes a plain junction layout - the junction is removed and the data
    copied back - so it is the way to get everything back onto C:.

.PARAMETER AllowSelfTerminate
    Permit running from inside Claude, which will kill this script when
    Claude closes. Not recommended.

.PARAMETER Help
    Show this help. Also works as -h, --help or /?.

.EXAMPLE
    .\Set-ClaudeDataDir.ps1
    .\Set-ClaudeDataDir.ps1 -DataDir "D:\Claude\AppData-Claude"
    .\Set-ClaudeDataDir.ps1 -Revert

.NOTES
    Run it from a PowerShell window of your own, NOT from a terminal inside
    Claude - it has to close Claude:
      powershell -ExecutionPolicy Bypass -File .\Set-ClaudeDataDir.ps1
#>

[CmdletBinding()]
param(
    [string]$DataDir,
    [switch]$Revert,
    [switch]$AllowSelfTerminate,
    [Alias('h')]
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\ClaudeRelocate.Common.ps1"

if ($Help -or $DataDir -in @('--help', '-help', '/?', '/h', 'help', '-?')) {
    Get-Help $PSCommandPath -Detailed
    exit 0
}

# Stop on an unsupported host before anything is inspected or changed.
Assert-SupportedHost

$Source  = Get-ClaudeAppDataPath
$Backup  = Join-Path $env:APPDATA 'Claude.bak'
$VarName = 'CLAUDE_USER_DATA_DIR'

function Set-UserEnvVar($name, $value) {
    # 'User' scope also broadcasts WM_SETTINGCHANGE, which is what lets newly
    # launched apps pick the value up without a sign-out.
    [Environment]::SetEnvironmentVariable($name, $value, 'User')
    if ($value) { Set-Item -Path "env:$name" -Value $value }
    elseif (Test-Path "env:$name") { Remove-Item -Path "env:$name" }
}

# ======================================================================
# REVERT
# ======================================================================
if ($Revert) {
    Write-Step "Reverting: Claude data back to $Source"
    $current = [Environment]::GetEnvironmentVariable($VarName, 'User')
    if ($current) { Write-Info "$VarName is currently $current" }
    else { Write-Warn "$VarName is not set for your user account." }

    # Where the data actually lives has to be established BEFORE the junction
    # is removed, or the only pointer to it is gone. The env var is not always
    # the answer: this also reverts a plain junction layout, where no variable
    # was ever set and the junction target is the only clue.
    $dataSource = $null
    $junctionTarget = Get-JunctionTarget $Source
    if ($junctionTarget) { Write-Info "$Source is a junction -> $junctionTarget" }

    if ($DataDir) {
        $dataSource = [IO.Path]::GetFullPath($DataDir.Trim().Trim('"').TrimEnd('\'))
        if (-not (Test-Path -LiteralPath $dataSource)) { Fail "$dataSource does not exist." }
        Write-Info "Restoring from the folder you passed: $dataSource"
    } elseif ($junctionTarget) {
        $dataSource = $junctionTarget
    } elseif ($current) {
        $dataSource = $current
    }

    $haveBackup = Test-Path -LiteralPath $Backup
    if (-not $haveBackup -and -not ($dataSource -and (Test-Path -LiteralPath $dataSource))) {
        Fail @"
Nothing to restore from: there is no $Backup, and no data folder could be
located ($VarName is not set and $Source is not a junction).

Nothing has been changed. If your data is elsewhere, pass its folder:
    .\Set-ClaudeDataDir.ps1 -Revert -DataDir "<drive>:\path\to\data"
"@
    }

    Assert-NotInsideClaude -AllowSelfTerminate:$AllowSelfTerminate -ScriptPath $PSCommandPath
    Stop-Claude

    if ($junctionTarget) {
        Remove-Junction $Source
        Write-Ok "Junction removed (the data is still at $junctionTarget)."
    }

    # Restore the data BEFORE clearing the variable. If a copy fails, the
    # variable still points at the real data, so Claude keeps working.
    if (Test-Path -LiteralPath $Source) {
        Write-Info "$Source already exists; left as it is."
    } elseif ($haveBackup) {
        Rename-Item -LiteralPath $Backup -NewName 'Claude'
        Write-Ok "Restored $Source from Claude.bak."
    } else {
        Write-Step "Copying the data back to $Source"
        New-Item -ItemType Directory -Path $Source -Force | Out-Null
        Invoke-Robocopy -From $dataSource -To $Source
    }

    $restored = Test-WriteDispositions -Dir $Source
    if ($restored.Reason) {
        Write-Bad $restored.Reason
        Write-Warn "$VarName was left in place, so Claude still uses $dataSource."
        Fail "The restored folder cannot do an exclusive create, so the variable was not cleared."
    }
    Write-Ok "$Source handles atomic writes correctly."

    Set-UserEnvVar $VarName $null
    Write-Ok "$VarName cleared."

    Write-Host "`nReverted. Claude's data is back at $Source." -ForegroundColor Green
    if ($dataSource) {
        Write-Host "The data at $dataSource was left untouched; delete it once you are happy." -ForegroundColor Green
    }
    Write-Host "Sign out of Windows and back in (or restart Explorer) so the cleared" -ForegroundColor White
    Write-Host "variable reaches Claude, then start it." -ForegroundColor White
    exit 0
}

# ======================================================================
# SET
# ======================================================================
Write-Step "Checking the current state"

$pkg = Get-ClaudeInstall
if ($pkg) {
    Write-Info ("Claude install : " + $pkg.Kind + " at " + $pkg.InstallLocation)
    if ($pkg.Kind -eq 'Msix' -and $pkg.FileSystemWriteVirtualization -ne $false) {
        Write-Info "This is a packaged install, so a junction at %APPDATA%\Claude cannot"
        Write-Info "work. CLAUDE_USER_DATA_DIR avoids junctions entirely."
    }
} else {
    Write-Warn "No Claude install found. Setting $VarName anyway; it takes effect"
    Write-Info "whenever Claude is next installed and started."
}

# A user environment variable belongs to whoever is running the script. Run
# elevated as a different account and it lands in that account's profile, where
# the signed-in user's Claude will never see it.
if (Test-IsElevated) {
    Write-Warn "Running elevated. $VarName will be set for '$env:USERNAME'."
    Write-Info "If that is not the account you use Claude with, run this without"
    Write-Info "elevation from that account instead -- no admin rights are needed."
}

$existingVar = [Environment]::GetEnvironmentVariable($VarName, 'User')
if ($existingVar) { Write-Warn "$VarName is already set to $existingVar" }

$junctionTarget = Get-JunctionTarget $Source
if ($junctionTarget) {
    Write-Warn "$Source is currently a junction -> $junctionTarget"
}

if (-not $DataDir) {
    $suggest = $junctionTarget
    if (-not $suggest) { $suggest = $existingVar }
    if ($suggest) {
        $answer = Read-Host "Data folder to use [$suggest]"
        if (-not $answer) { $DataDir = $suggest } else { $DataDir = $answer }
    } else {
        $DataDir = Read-Host "Enter the folder Claude's data should live in (e.g. D:\Claude\AppData-Claude)"
    }
}
$DataDir = $DataDir.Trim().Trim('"').TrimEnd('\')
if (-not $DataDir) { Fail "No data folder given." }
if ($DataDir -notmatch '^[A-Za-z]:\\') {
    Fail "The data folder must be a full local path with a drive letter, e.g. D:\Claude\AppData-Claude (network paths are not supported)."
}
$DataDir = [IO.Path]::GetFullPath($DataDir)

if ($DataDir.TrimEnd('\') -eq $Source.TrimEnd('\')) {
    Fail "That is Claude's default location. Pick a folder on another drive, or use -Revert."
}

# How much has to be copied, if anything. When the junction already points at
# the chosen folder the data is in place and nothing moves.
$needBytes = [int64]0
if ((Test-Path -LiteralPath $Source) -and -not ($junctionTarget -and ($junctionTarget.TrimEnd('\') -eq $DataDir.TrimEnd('\')))) {
    $needBytes = Get-FolderSize $Source
}

Write-Step "Checking the destination"
$check = Test-DestinationSuitable -Path $DataDir -SourcePath $Source -RequiredBytes $needBytes -Package $pkg
# A virtualized destination would reintroduce the exact bug being fixed, so
# add the way out before the check stops the script.
if (-not $check.Ok -and ($check.Errors -join ' ') -match 'virtualize') {
    Write-Info ""
    Write-Info "Pick a plain folder on another drive, or one of the paths this package"
    Write-Info "explicitly excludes from virtualization:"
    foreach ($e in $pkg.ExcludedDirectories) { Write-Info ("    " + (Expand-KnownFolderToken $e)) }
    Write-Info ""
}
Assert-DestinationSuitable -Result $check
Write-Ok "$DataDir can be used."

# --------------------------------------------------------- plan the move ----

$dataAlreadyThere = $false
if ($junctionTarget -and ($junctionTarget.TrimEnd('\') -eq $DataDir.TrimEnd('\'))) {
    $dataAlreadyThere = $true
}

Write-Host ""
if ($dataAlreadyThere) {
    Write-Info "Your data is already at $DataDir (the junction points there)."
    Write-Info "Nothing will be copied; the junction is removed and $VarName is set."
} elseif (Test-IsJunction $Source) {
    Write-Info "From: $junctionTarget  (current junction target)"
    Write-Info "To  : $DataDir"
} elseif (Test-Path -LiteralPath $Source) {
    $size = Get-FolderSize $Source
    $free = (New-Object IO.DriveInfo $driveRoot).AvailableFreeSpace
    Write-Info ("From: $Source  ({0:N2} GB)" -f ($size / 1GB))
    Write-Info ("To  : $DataDir")
    Write-Info ("Free on {0}: {1:N2} GB" -f $driveRoot.TrimEnd('\'), ($free / 1GB))
    if ($free -lt ($size * 1.1)) { Fail "Not enough free space on $driveRoot." }
} else {
    Write-Info "No existing data at $Source; Claude will start fresh in $DataDir."
}

$ans = Read-Host "`nProceed? (y/N)"
if ($ans -notmatch '^[Yy]') { Write-Host "Cancelled."; exit 0 }

Assert-NotInsideClaude -AllowSelfTerminate:$AllowSelfTerminate -ScriptPath $PSCommandPath

Write-Step "Closing Claude"
Stop-Claude

# ------------------------------------------------------------ do the move ----

if ($dataAlreadyThere) {
    Write-Step "Removing the junction (the data stays where it is)"
    Remove-Junction $Source
    Write-Ok "$Source removed; all data still at $DataDir."
} elseif (Test-IsJunction $Source) {
    if ((Test-Path -LiteralPath $DataDir) -and (Get-ChildItem -LiteralPath $DataDir -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
        Fail "$DataDir already contains files. Choose another folder or empty it."
    }
    Write-Step "Copying the data from $junctionTarget to $DataDir"
    New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
    Invoke-Robocopy -From $junctionTarget -To $DataDir
    Remove-Junction $Source
    Write-Ok "Junction removed. The old data at $junctionTarget was left in place."
} elseif (Test-Path -LiteralPath $Source) {
    if (Test-Path -LiteralPath $Backup) {
        Fail "A previous backup exists at $Backup. Delete or rename it first."
    }
    if ((Test-Path -LiteralPath $DataDir) -and (Get-ChildItem -LiteralPath $DataDir -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
        Fail "$DataDir already contains files. Choose another folder or empty it."
    }
    Write-Step "Copying the data to $DataDir"
    New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
    Invoke-Robocopy -From $Source -To $DataDir

    $srcSize = Get-FolderSize $Source
    $dstSize = Get-FolderSize $DataDir
    if ($srcSize -gt 0 -and $dstSize -lt ($srcSize * 0.98)) {
        Fail ("Copied size ({0:N2} GB) is smaller than the source ({1:N2} GB). Original left untouched at $Source." -f ($dstSize / 1GB), ($srcSize / 1GB))
    }
    Write-Ok "Copy verified."

    Rename-Item -LiteralPath $Source -NewName 'Claude.bak'
    Write-Ok "Original kept as $Backup"
} else {
    New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
}

Remove-StaleTempFiles $DataDir

# ----------------------------------------------------------- set the var ----

Write-Step "Setting $VarName"
Set-UserEnvVar $VarName $DataDir
$check = [Environment]::GetEnvironmentVariable($VarName, 'User')
if ($check -ne $DataDir) {
    Fail "Could not set $VarName for your user account (read back: '$check')."
}
Write-Ok "$VarName = $DataDir"
Write-Info "Claude will also write its logs to $DataDir\Logs from now on."

# -------------------------------------------------------------- verify -----

Write-Step "Verifying atomic writes at $DataDir"
$probe = Test-WriteDispositions -Dir $DataDir
if ($probe.Reason) {
    Write-Bad $probe.Reason
    Write-Info ("CREATE_NEW    : " + (Get-Win32ErrorText $probe.CreateNew))
    Write-Info ("CREATE_ALWAYS : " + (Get-Win32ErrorText $probe.CreateAlways))
    Write-Warn "Claude would start but could not save sessions there."
    Write-Warn "Undo with:  .\Set-ClaudeDataDir.ps1 -Revert"
    Fail "The chosen folder does not handle the app's atomic-write pattern."
}
Write-Ok "Exclusive create, rename and directory create all work."

Write-Step "Clearing caches"
Clear-ClaudeCaches $DataDir

# --------------------------------------------------------------- finish ----

Write-Host ""
Write-Host "Done. Claude's data folder is now $DataDir" -ForegroundColor Green
Write-Host ""

# Claude is deliberately NOT launched here. A user environment variable only
# reaches processes started after it was set, and the Start menu launches
# Claude through Explorer, which caches its environment. Starting Claude too
# early makes it use its DEFAULT location and create a fresh, signed-out data
# folder - the exact symptom this script exists to fix. So refresh the
# environment first, then start Claude by hand.
Write-Host "One more step: Explorer has to pick the variable up before Claude" -ForegroundColor Yellow
Write-Host "is started, or Claude will use its old location and come up looking" -ForegroundColor Yellow
Write-Host "empty and signed out." -ForegroundColor Yellow
Write-Host ""

$restart = Read-Host "Restart Explorer now so the variable takes effect? (y/N)"
if ($restart -match '^[Yy]') {
    Write-Warn "Restarting Explorer - open File Explorer windows will close."
    Stop-Process -Name 'explorer' -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    if (-not (Get-Process -Name 'explorer' -ErrorAction SilentlyContinue)) {
        Start-Process 'explorer.exe'
        Start-Sleep -Seconds 2
    }
    Write-Ok "Explorer restarted. You can start Claude now."
} else {
    Write-Info "Sign out of Windows and back in (or restart Explorer) before starting Claude."
}

Write-Host ""
Write-Host "Then start Claude, and confirm it took effect with:" -ForegroundColor White
Write-Host "  .\Test-ClaudePaths.ps1" -ForegroundColor Cyan
Write-Host "It should report CLAUDE_USER_DATA_DIR = $DataDir and no broken paths." -ForegroundColor White

if (Test-Path -LiteralPath $Backup) {
    Write-Host ""
    Write-Warn "Your previous data is still backed up at $Backup"
    Write-Info "Once Claude starts with your chats and sign-in intact, free the space with:"
    Write-Host "      Remove-Item `"$Backup`" -Recurse -Force" -ForegroundColor Cyan
    Write-Info "If anything is wrong instead, undo everything with:"
    Write-Host "      .\Set-ClaudeDataDir.ps1 -Revert" -ForegroundColor Cyan
}
