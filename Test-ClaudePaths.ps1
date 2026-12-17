<#
.SYNOPSIS
    Diagnoses "Claude Code sessions disappear" and "Claude keeps signing me
    out" on a machine where Claude's data folder has been relocated.

.DESCRIPTION
    Read-only apart from its own probe files. It reports:

      1. Whether Claude is an MSIX (packaged) install, and whether the data
         path is a location that the package virtualizes.
      2. The write-disposition matrix for every directory the app saves into.
         The signature of the bug is CREATE_NEW failing while CREATE_ALWAYS
         succeeds: the app can overwrite files but can never create a new
         temp file, so every atomic save fails while the app looks healthy.
      3. Which account/org session folders hold sessions, against the account
         and org the app is actually signed in as. These can disagree, which
         makes existing sessions invisible for a reason that has nothing to do
         with the write failure.
      4. Stale *.json.tmp leftovers and the recent failures in the app log.

.PARAMETER DataPath
    The data folder to inspect. Defaults to %APPDATA%\Claude, or to
    $env:CLAUDE_USER_DATA_DIR when that is set.

.PARAMETER Help
    Show this help. Also works as -h, --help or /?.

.EXAMPLE
    .\Test-ClaudePaths.ps1
    .\Test-ClaudePaths.ps1 -DataPath "D:\Claude\AppData-Claude"

.NOTES
    Safe to run while Claude is open. Read-only apart from the probe files it
    writes and removes again.

    Exit codes, so this can gate another script:
        0   no problems found
        1   atomic writes are failing somewhere under the data folder
        2   writes are fine, but the sessions on disk belong to another
            account or organization than the one signed in
        3   no data folder to inspect
#>

[CmdletBinding()]
param(
    [string]$DataPath,
    [Alias('h')]
    [switch]$Help
)

$ErrorActionPreference = 'Continue'

. "$PSScriptRoot\ClaudeRelocate.Common.ps1"

if ($Help -or $DataPath -in @('--help', '-help', '/?', '/h', 'help', '-?')) {
    Get-Help $PSCommandPath -Detailed
    exit 0
}

# ---------------------------------------------------------------- context ----

Assert-SupportedHost

Write-Step "Environment"
Write-Info ("User            : $env:USERNAME   PID $PID")
Write-Info ("Windows         : " + [Environment]::OSVersion.Version + "  PowerShell " + $PSVersionTable.PSVersion)
Write-Info ("Elevated        : " + (Test-IsElevated))
Write-Info ("Inside Claude   : " + (Test-RunningInsideClaude))
$udd = Get-ClaudeUserDataDirSetting
if (-not $udd.Effective) {
    Write-Info "CLAUDE_USER_DATA_DIR : not set (app uses its default location)"
} else {
    Write-Ok "CLAUDE_USER_DATA_DIR = $($udd.Effective)"
    if ($udd.Machine -and -not $udd.User) { Write-Info "  (set system-wide, not per-user)" }
    if ($udd.Pending) {
        Write-Warn "This shell has a STALE environment, so the setting is not in effect yet."
        if ($udd.Process) { Write-Info ("  this process still has: " + $udd.Process) }
        else             { Write-Info  "  this process has no value at all" }
        Write-Info "  Anything started before the variable was set -- including Claude"
        Write-Info "  itself, and this shell -- is still using the old location. Close"
        Write-Info "  Claude and start it again from the Start menu, then re-run this."
    }
}

if (-not $DataPath) { $DataPath = Get-ClaudeEffectiveDataPath }

# ---------------------------------------------------------------- install ----

Write-Step "Claude install"
$pkg = Get-ClaudeInstall
if (-not $pkg) {
    Write-Warn "No Claude desktop install found."
    Write-Info "  Checked the running processes, the Appx registry, WindowsApps and the"
    Write-Info "  usual unpackaged install folders. If Claude is installed for a"
    Write-Info "  different Windows user, run this as that user."
} else {
    Write-Info ("Install kind    : " + $pkg.Kind + "  (detected via " + $pkg.DetectedBy + ")")
    Write-Info ("Location        : " + $pkg.InstallLocation)
    if ($pkg.Version)         { Write-Info ("Version         : " + $pkg.Version) }
    if ($pkg.PackageFullName) { Write-Info ("Package         : " + $pkg.PackageFullName) }

    if ($pkg.Kind -eq 'Classic') {
        Write-Ok "Unpackaged install: nothing is virtualized."
        Write-Info "  A junction at %APPDATA%\Claude is fine here, so Move-ClaudeData.ps1"
        Write-Info "  is the simpler option on this machine."
    } elseif ($pkg.FileSystemWriteVirtualization -eq $true) {
        Write-Warn "FileSystemWriteVirtualization is ENABLED for this package."
        Write-Info "  Writes to AppData are redirected copy-on-write. A reparse point"
        Write-Info "  (junction) at the root of a virtualized path breaks CREATE_NEW."
    } elseif ($null -eq $pkg.FileSystemWriteVirtualization) {
        Write-Warn "Packaged install, but the manifest could not be read."
        Write-Info ("  " + $pkg.ManifestPath)
        Write-Info "  Assuming virtualization is ON, which is the case for every published"
        Write-Info "  build. The write probe below is the authority either way."
    } else {
        Write-Ok "FileSystemWriteVirtualization is disabled for this package."
    }

    if ($pkg.ExcludedDirectories.Count -gt 0) {
        Write-Info "Not virtualized (safe to relocate into):"
        foreach ($e in $pkg.ExcludedDirectories) { Write-Info ("  " + $e) }
    }
}

# ----------------------------------------------------------------- layout ----

Write-Step "Data folder"
$roam = Get-ClaudeAppDataPath
Write-Info ("Inspecting      : $DataPath")
if (-not (Test-Path -LiteralPath $roam)) {
    Write-Bad "$roam does not exist."
} elseif (Test-IsJunction $roam) {
    Write-Warn ("$roam is a JUNCTION -> " + (Get-JunctionTarget $roam))
} else {
    Write-Ok "$roam is a real folder (not a link)."
}

if ($pkg) {
    $virt = Test-PathVirtualized -Path $DataPath -Package $pkg
    if ($virt) { Write-Warn "$DataPath is inside a virtualized location." }
    else { Write-Ok "$DataPath is NOT virtualized." }
}

# linked subfolders
$links = @()
if (Test-Path -LiteralPath $roam) {
    foreach ($d in (Get-ChildItem -LiteralPath $roam -Directory -Force -ErrorAction SilentlyContinue)) {
        if (Test-IsJunction $d.FullName) {
            $links += [pscustomobject]@{ Name = $d.Name; Target = (Get-JunctionTarget $d.FullName) }
        }
    }
}
if ($links.Count -gt 0) {
    Write-Info "Linked subfolders:"
    foreach ($l in $links) { Write-Info ("  {0,-24} -> {1}" -f $l.Name, $l.Target) }
}

# ------------------------------------------------------------- the probe ----

Write-Step "Write-disposition probe"
Write-Info "CREATE_NEW is the one the app depends on for every atomic save."
Write-Host ""

$dirs = New-Object System.Collections.ArrayList
[void]$dirs.Add($DataPath)
if ($DataPath -ne $roam) { [void]$dirs.Add($roam) }

# the per-identity session stores
foreach ($store in @('claude-code-sessions', 'local-agent-mode-sessions')) {
    $root = Join-Path $DataPath $store
    foreach ($a in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
        foreach ($o in (Get-ChildItem -LiteralPath $a.FullName -Directory -ErrorAction SilentlyContinue)) {
            [void]$dirs.Add($o.FullName)
        }
    }
}

# the bulk folders a split layout links away -- the app does mkdir inside
# these too (for example claude-code\<version>), so they must be probed, not
# assumed healthy.
foreach ($b in @('claude-code', 'claude-code-vm', 'vm_bundles', 'rpm', 'plugin-list')) {
    $p = Join-Path $DataPath $b
    if (Test-Path -LiteralPath $p) { [void]$dirs.Add($p) }
}

# and the junction target itself, for comparison
$target = Get-JunctionTarget $roam
if ($target) { [void]$dirs.Add($target) }

$broken = @()
foreach ($d in ($dirs | Select-Object -Unique)) {
    $r = Test-WriteDispositions -Dir $d
    if (-not $r.Exists) {
        Write-Host ("  {0}" -f $d) -ForegroundColor White
        Write-Warn "missing"
        continue
    }
    $label = $d
    if ($null -eq $r.Reason) {
        Write-Host ("  [OK]  {0}" -f $label) -ForegroundColor Green
    } else {
        Write-Host ("  [X]   {0}" -f $label) -ForegroundColor Red
        Write-Host ("          CREATE_NEW    : " + (Get-Win32ErrorText $r.CreateNew)) -ForegroundColor Red
        Write-Host ("          CREATE_ALWAYS : " + (Get-Win32ErrorText $r.CreateAlways)) -ForegroundColor Yellow
        if ($r.Rename) { Write-Host ("          rename        : " + $r.Rename) -ForegroundColor Red }
        if ($r.Mkdir)  { Write-Host ("          mkdir         : " + $r.Mkdir) -ForegroundColor Red }
        $broken += $label
    }
}

# ----------------------------------------------------------- the verdict ----

# Set further down, where the session folders are compared with the signed-in
# identity. Declared here so the exit code at the bottom can read it either way.
if (-not (Test-Path variable:script:SessionsOrphaned)) { $script:SessionsOrphaned = $false }


Write-Step "Verdict"
if ($broken.Count -eq 0) {
    Write-Ok "Every directory handles the app's atomic-write pattern."
    Write-Info "If sessions still go missing, it is the account/org mismatch below,"
    Write-Info "not a filesystem problem."
} else {
    Write-Bad "$($broken.Count) director(ies) cannot do an exclusive create."
    Write-Info ""
    Write-Info "Claude saves every durable record by creating '<name>.tmp' with an"
    Write-Info "exclusive create, writing it, then renaming it over the real file."
    Write-Info "Where that create fails, the app silently never saves: Claude Code"
    Write-Info "sessions, claude_desktop_config.json, plugin manifests and the"
    Write-Info "device registry all go nowhere, while overwrites keep working so"
    Write-Info "the app looks fine."
    # Test-PathVirtualized rather than the raw field: it treats an unreadable
    # manifest as virtualized, which is the case this advice is for.
    if ($pkg -and (Test-IsJunction $roam) -and (Test-PathVirtualized -Path $roam -Package $pkg)) {
        Write-Info ""
        Write-Warn "Cause: $roam is a junction inside a virtualized location."
        Write-Info "Recreating the junction does NOT help -- the path is the problem,"
        Write-Info "not the reparse point. Fix it with either:"
        Write-Info "  .\Set-ClaudeDataDir.ps1 -DataDir `"<drive>:\...`"   (recommended)"
        Write-Info "  .\Split-ClaudeData.ps1                            (keep a junction layout)"
    } elseif (Test-IsJunction $roam) {
        Write-Info ""
        Write-Warn "Cause: $roam is a junction, and writes through it are failing."
        Write-Info "Fix it with:  .\Set-ClaudeDataDir.ps1 -DataDir `"<drive>:\...`""
    } else {
        Write-Info ""
        Write-Info "$roam is not a junction, so this is not the relocation problem these"
        Write-Info "scripts were written for. Check the folder's permissions, your"
        Write-Info "antivirus, and whether the drive is full or failing."
    }
}

# ------------------------------------------------------ session inventory ----

Write-Step "Claude Code session folders"
Write-Info "The app loads ONLY the folder for the account and org signed in now."
Write-Host ""

$inv    = @(Get-ClaudeSessionInventory -DataPath $DataPath)
$active = Get-ClaudeActiveIdentity

if ($active) {
    Write-Info ("Signed in as : account $($active.AccountId)")
    Write-Info ("               org     $($active.OrgId)")
} else {
    Write-Info "Signed-in account/org could not be read from the app log."
}
Write-Host ""

if ($inv.Count -eq 0) {
    Write-Warn "No session folders found under $DataPath."
} else {
    $sorted = $inv | Sort-Object -Property Store, @{ Expression = 'SessionCount'; Descending = $true }
    foreach ($row in $sorted) {
        $isActive = $false
        if ($active -and $row.AccountId -eq $active.AccountId -and $row.OrgId -eq $active.OrgId) {
            $isActive = $true
        }
        $mark = '     '
        if ($isActive) { $mark = ' <-- ' }
        $acctShort = $row.AccountId
        if ($acctShort.Length -gt 8) { $acctShort = $acctShort.Substring(0, 8) }
        $orgShort = $row.OrgId
        if ($orgShort.Length -gt 8) { $orgShort = $orgShort.Substring(0, 8) }
        $line = ("  {0,-26} {1} / {2}  {3,4} session(s)  {4}" -f `
                 $row.Store, $acctShort, $orgShort, $row.SessionCount, $row.Newest)
        if ($isActive) { Write-Host ($line + $mark + "signed in now") -ForegroundColor Cyan }
        elseif ($row.SessionCount -gt 0) { Write-Host $line -ForegroundColor Yellow }
        else { Write-Host $line -ForegroundColor DarkGray }
    }

    if ($active) {
        $activeRows = @($inv | Where-Object {
            $_.Store -eq 'claude-code-sessions' -and
            $_.AccountId -eq $active.AccountId -and $_.OrgId -eq $active.OrgId
        })
        $activeCount = 0
        foreach ($r in $activeRows) { $activeCount += $r.SessionCount }
        $elsewhere = @($inv | Where-Object {
            $_.Store -eq 'claude-code-sessions' -and $_.SessionCount -gt 0 -and
            -not ($_.AccountId -eq $active.AccountId -and $_.OrgId -eq $active.OrgId)
        })
        if ($activeCount -eq 0 -and $elsewhere.Count -gt 0) {
            $script:SessionsOrphaned = $true
            Write-Host ""
            Write-Bad "The signed-in account/org has no sessions, but other folders do."
            Write-Info "Those sessions were written by a different account or organization,"
            Write-Info "which is why the Code tab lists none of them."
            Write-Info ""
            Write-Info "Bring them into the current account:"
            Write-Info "    .\Merge-ClaudeSessions.ps1            (dry run, changes nothing)"
            Write-Info "    .\Merge-ClaudeSessions.ps1 -Apply     (close Claude first)"
            Write-Info ""
            Write-Info "A session record holds no accountId or orgId -- identity is only the"
            Write-Info "folder it sits in -- and the transcript it points at is not scoped to"
            Write-Info "an account either, so copying the record across is all it takes."
            Write-Info "The originals stay where they are."
            Write-Info ""
            Write-Info "The app also has an importer that rebuilds records from transcripts:"
            Write-Info "    Help > Troubleshooting > Import Claude Code CLI Sessions..."
            Write-Info "Use that one if the records themselves are gone."
            Write-Info ""
            Write-Info "Either way, session records have to be writable, so fix any failure"
            Write-Info "above first. Run .\Show-ClaudeSessions.ps1 to see or export them."
        }
    }
}

# ------------------------------------------------------------- leftovers ----

Write-Step "Stale *.json.tmp leftovers"
$stale = @(Get-ChildItem -LiteralPath $DataPath -Recurse -Force -Filter '*.json.tmp' -ErrorAction SilentlyContinue)
if ($stale.Count -eq 0) {
    Write-Ok "none"
} else {
    foreach ($f in $stale) { Write-Warn $f.FullName }
}

# ------------------------------------------------------------------- log ----

Write-Step "Recent failures in the app log"
$log = Get-ClaudeLogPath
if (-not $log) {
    Write-Warn "main.log not found in either %LOCALAPPDATA%\Claude\logs or <DataDir>\Logs"
} else {
    Write-Info ("Reading $log")
    $patterns = @(
        @{ Label = 'Failed to save session'; Pattern = 'Failed to save session' },
        @{ Label = 'config write failed';    Pattern = 'Error writing config file' },
        @{ Label = 'device registry write';  Pattern = 'row-PK cache write failed' },
        @{ Label = 'plugin list write';      Pattern = 'could not write the plugin list file' },
        @{ Label = 'involuntary sign-out';   Pattern = 'involuntary=1: yes' },
        @{ Label = 'sign-in too old';        Pattern = 'session_stale_relogin' }
    )
    foreach ($p in $patterns) {
        $hits = @(Select-String -LiteralPath $log -Pattern $p.Pattern -SimpleMatch -ErrorAction SilentlyContinue)
        if ($hits.Count -eq 0) {
            Write-Host ("  {0,-24} none" -f $p.Label) -ForegroundColor Green
        } else {
            $last = $hits[-1].Line
            if ($last.Length -gt 110) { $last = $last.Substring(0, 110) }
            Write-Host ("  {0,-24} {1,5}  last: {2}" -f $p.Label, $hits.Count, $last) -ForegroundColor Yellow
        }
    }
}

Write-Host ""
Write-Host "Now: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Cyan

# ------------------------------------------------------------- exit code ----
# So this can gate a script or a CI step instead of being read by eye:
#   0  healthy
#   1  atomic writes are failing somewhere under the data folder
#   2  writes are fine, but the sessions on disk belong to another identity
#   3  no data folder to inspect
if (-not (Test-Path -LiteralPath $DataPath)) {
    Write-Host "Exit 3: no data folder to inspect." -ForegroundColor Yellow
    exit 3
}
if ($broken.Count -gt 0) {
    Write-Host "Exit 1: $($broken.Count) director(ies) cannot do an exclusive create." -ForegroundColor Red
    exit 1
}
if ($script:SessionsOrphaned) {
    Write-Host "Exit 2: sessions on disk belong to a different account or org." -ForegroundColor Yellow
    exit 2
}
Write-Host "Exit 0: no problems found." -ForegroundColor Green
exit 0
