<#
.SYNOPSIS
    Diagnoses, and where possible repairs, a %APPDATA%\Claude junction that
    stops Claude from saving Claude Code sessions.

.DESCRIPTION
    Symptom
      Everything in Claude works, but every Claude Code session is gone the
      next time you open the app, and main.log is full of:

        [error] Failed to save session local_...: EEXIST: file already exists,
                open '...\claude-code-sessions\<account>\<org>\local_....json.tmp'
        [error] Error writing config file: EEXIST ... claude_desktop_config.json.tmp
        [warn]  [device-registry] row-PK cache write failed EEXIST ...

    Mechanism
      Claude saves every durable record atomically: create "<name>.tmp" with
      an exclusive create (CREATE_NEW / O_EXCL), write it, then rename it over
      the real file. Through the broken path an exclusive create of a name
      that is NOT on disk returns ERROR_FILE_EXISTS, and directory creates are
      silently dropped, while plain overwrites still succeed. So the app looks
      healthy but the session index is never written.

    Cause - and why this script usually cannot fix it
      An earlier version of this script claimed the reparse point itself goes
      bad and that recreating it to the same target fixes things. That is
      wrong. Measurements on an affected machine show:

        direct path to the target                      exclusive create OK
        a NEW junction to the SAME target, other name  exclusive create OK
        a NEW junction named Claude2 under Roaming     exclusive create OK
        the live %APPDATA%\Claude junction             ERROR_FILE_EXISTS (80)

      and the live junction's reparse buffer is byte-identical to a working
      one. The target is fine and junctions are fine - the PATH is the
      problem. Claude is an MSIX package whose manifest enables
      FileSystemWriteVirtualization, so %APPDATA%\Claude is a copy-on-write
      virtualized location, and the redirection layer cannot handle a reparse
      point at the root of one.

      Recreating the junction at that same path therefore reproduces the same
      failure. By default this script says so and stops rather than wasting
      your time. Pass -Force to attempt the recreate anyway.

    Real fixes
        .\Set-ClaudeDataDir.ps1     use the app's own CLAUDE_USER_DATA_DIR
                                    override - no junction at all (recommended)
        .\Split-ClaudeData.ps1      keep a junction layout, but only on the
                                    bulk subfolders, with %APPDATA%\Claude
                                    itself a real folder

    Your conversation transcripts live in %USERPROFILE%\.claude\projects and
    are never affected by any of this; only the app-side session index is.

.PARAMETER Destination
    Optional. The junction target to use, e.g. D:\Claude\AppData-Claude.
    By default the current junction's own target is reused.

.PARAMETER Force
    Recreate the junction even when the path is a virtualized location and
    the repair is expected to fail.

.PARAMETER AllowSelfTerminate
    Permit running from inside Claude, which will kill this script when
    Claude closes. Not recommended.

.PARAMETER Help
    Show this help. Also works as -h, --help or /?.

.EXAMPLE
    .\Repair-ClaudeJunction.ps1
    .\Repair-ClaudeJunction.ps1 -Destination "D:\Claude\AppData-Claude" -Force

.NOTES
    Run it from a PowerShell window of your own, NOT from a terminal inside
    Claude:
      powershell -ExecutionPolicy Bypass -File .\Repair-ClaudeJunction.ps1
#>

[CmdletBinding()]
param(
    [string]$Destination,
    [switch]$Force,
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

$Source = Get-ClaudeAppDataPath

Write-Step "Checking $Source"

if (-not (Test-Path -LiteralPath $Source)) {
    Fail "$Source not found. Is the Claude desktop app installed?"
}
if (-not (Test-IsJunction $Source)) {
    Write-Ok "$Source is a normal folder, not a junction."
    $probe = Test-WriteDispositions -Dir $Source
    if ($probe.Reason) {
        Write-Bad $probe.Reason
        Fail "There is nothing to repair here, and the session loss has another cause. Run .\Test-ClaudePaths.ps1 for a full picture."
    }
    Write-Ok "Atomic writes work. Nothing to repair."
    Write-Info "If sessions still disappear, it is most likely the account/org"
    Write-Info "mismatch that .\Test-ClaudePaths.ps1 reports, not the filesystem."
    exit 0
}

$currentTarget = Get-JunctionTarget $Source
Write-Ok "Junction -> $currentTarget"

if (-not $Destination) { $Destination = $currentTarget }
$Destination = $Destination.Trim().Trim('"').TrimEnd('\')
if (-not $Destination) { Fail "Could not determine the junction target. Pass -Destination." }
if ($Destination -notmatch '^[A-Za-z]:\\') {
    Fail "The target must be a full local path with a drive letter, e.g. D:\Claude\AppData-Claude."
}
$Destination = [IO.Path]::GetFullPath($Destination)
if (-not (Test-Path -LiteralPath $Destination)) { Fail "Target folder $Destination does not exist." }

# -------------------------------------------------------------- diagnose ----

Write-Step "Testing the current junction"
$before = Test-WriteDispositions -Dir $Source
if (-not $before.Reason) {
    Write-Ok "This junction already handles atomic writes correctly."
    Write-Info "Nothing to repair. If sessions still disappear, run:"
    Write-Info "  .\Test-ClaudePaths.ps1"
    exit 0
}
Write-Bad $before.Reason
Write-Info ("CREATE_NEW    : " + (Get-Win32ErrorText $before.CreateNew))
Write-Info ("CREATE_ALWAYS : " + (Get-Win32ErrorText $before.CreateAlways))
if ($before.Mkdir) { Write-Info ("mkdir         : " + $before.Mkdir) }
Write-Warn "That is why Claude cannot save its session index."

# Is the target itself healthy? If the target is broken too, relinking is
# certainly pointless.
Write-Step "Testing the target directly"
$targetProbe = Test-WriteDispositions -Dir $Destination
if ($targetProbe.Reason) {
    Write-Bad $targetProbe.Reason
    Fail "The target folder itself cannot do an exclusive create, so no junction to it will work. Pick a different drive or folder."
}
Write-Ok "$Destination handles atomic writes correctly on its own."

# ------------------------------------------------- is the path the problem? --

$pkg  = Get-ClaudeInstall
$virt = $false
if ($pkg) { $virt = Test-PathVirtualized -Path $Source -Package $pkg }

if ($virt) {
    Write-Step "Why recreating the junction will not help"
    Write-Warn "$Source is inside a location this Claude package virtualizes."
    Write-Info ""
    Write-Info "The target is healthy and the reparse point is well formed, so the"
    Write-Info "fault is the path, not the link. A junction at the root of a"
    Write-Info "virtualized path breaks the exclusive-create disposition, and"
    Write-Info "recreating it at the same path reproduces the same failure."
    Write-Info ""
    Write-Info "Use one of these instead:"
    Write-Info "  .\Set-ClaudeDataDir.ps1 -DataDir `"$Destination`"   (recommended)"
    Write-Info "      sets the app's own CLAUDE_USER_DATA_DIR override; no junction"
    Write-Info "  .\Split-ClaudeData.ps1 -Destination `"$Destination`""
    Write-Info "      makes $Source a real folder and links only the bulk subfolders"

    if (-not $Force) {
        Write-Host ""
        Write-Host "Stopping here. Pass -Force to recreate the junction anyway." -ForegroundColor Yellow
        exit 2
    }
    Write-Host ""
    Write-Warn "-Force given: recreating the junction even though it is expected to fail."
}

# ---------------------------------------------------------------- repair ----

Assert-NotInsideClaude -AllowSelfTerminate:$AllowSelfTerminate -ScriptPath $PSCommandPath

Write-Step "Closing Claude"
Stop-Claude

Write-Step "Clearing stale *.json.tmp leftovers in $Destination"
Remove-StaleTempFiles $Destination

Write-Step "Recreating the junction"
Remove-Junction $Source
Write-Ok "Old reparse point removed (data left in place at $Destination)."

if (-not (New-ClaudeJunction $Source $Destination)) {
    Fail "mklink did not create the junction. Create it by hand:  mklink /J `"$Source`" `"$Destination`""
}
Write-Ok "Junction: $Source -> $Destination"

Write-Step "Verifying"
$after = Test-WriteDispositions -Dir $Source
if ($after.Reason) {
    Write-Bad $after.Reason
    Write-Host ""
    Write-Host "As expected, the new junction behaves the same way: the path is the" -ForegroundColor Yellow
    Write-Host "problem, not the reparse point. Your data is intact at $Destination." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "Fix it properly with either:" -ForegroundColor White
    Write-Host "  .\Set-ClaudeDataDir.ps1 -DataDir `"$Destination`"" -ForegroundColor Cyan
    Write-Host "  .\Split-ClaudeData.ps1 -Destination `"$Destination`"" -ForegroundColor Cyan
    exit 1
}
Write-Ok "Exclusive create, rename and directory create all work."

Write-Host "`nDone. Start Claude, open a Claude Code session, send one message," -ForegroundColor Green
Write-Host "then fully quit and reopen Claude - the session should still be listed." -ForegroundColor Green
