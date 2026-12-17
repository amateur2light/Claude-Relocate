<#
.SYNOPSIS
    Brings Claude Code sessions written by your other accounts into the account
    you are signed in as now, so switching accounts stops costing you your
    conversation history.

.DESCRIPTION
    Claude Code stores each session record under the identity that created it:

        <data>\claude-code-sessions\<accountId>\<orgId>\local_*.json

    and the app loads ONLY the folder for the account and org signed in right
    now. Sign out and back in with a different account and every previous
    conversation disappears from the Code tab, even though all of it is still on
    disk. That is what forces people to re-explain a whole project from scratch,
    or to stay on one account purely to keep their history.

    Nothing about that is a real constraint. Two facts make it undoable:

      1. A session record contains NO account or organization field. Identity is
         positional -- it is the folder the record sits in, and nothing else.
         (Verify it yourself: Get-Content on any local_*.json and look.)

      2. The conversation itself is not in the record. The record holds metadata
         plus a cliSessionId, and the transcript lives at

             %USERPROFILE%\.claude\projects\<encoded-cwd>\<cliSessionId>.jsonl

         which has no account scoping of any kind. That is also why
         "claude --resume" in the terminal lists sessions the Code tab will not.

    So a record copied into the signed-in account's folder is indistinguishable
    from one written there, and its transcript resolves unchanged. This script
    copies them, after checking that each one's transcript actually exists.

    It COPIES rather than moves: the originals stay under their old identity, so
    signing back into that account still shows them and nothing is lost if you
    change your mind.

.PARAMETER DataPath
    Claude's data folder. Defaults to the effective one (CLAUDE_USER_DATA_DIR if
    set, otherwise %APPDATA%\Claude).

.PARAMETER AccountId
    Merge into this account id instead of the one signed in now. Accepts a
    prefix. Use with -OrgId.

.PARAMETER OrgId
    Merge into this org id instead of the one signed in now. Accepts a prefix.

.PARAMETER Apply
    Actually copy. Without it the script only reports what it would do, which is
    always safe to run.

.PARAMETER AllStores
    Also merge local-agent-mode-sessions, not just claude-code-sessions.

.PARAMETER IncludeMissingTranscript
    Merge records whose transcript file is gone. Off by default: such a session
    appears in the list and opens empty, which is worse than its absence.

.PARAMETER Overwrite
    Replace a record that already exists in the target folder. Off by default,
    so re-running this is harmless.

.PARAMETER AllowSelfTerminate
    Permit running from a terminal inside Claude. Not recommended for -Apply.

.PARAMETER Help
    Show this help. Also works as -h, --help or /?.

.EXAMPLE
    .\Merge-ClaudeSessions.ps1
    Dry run: what would be merged into the signed-in account, and what is
    skipped and why. Changes nothing.

.EXAMPLE
    .\Merge-ClaudeSessions.ps1 -Apply
    Copy them in. Close Claude first; restart it afterwards.

.EXAMPLE
    .\Merge-ClaudeSessions.ps1 -AllStores -Apply
    Include local agent mode sessions as well.

.NOTES
    Run with -Apply from your own PowerShell window, not a terminal inside
    Claude: the app caches its session list in memory and rewrites records as it
    goes, so it has to be closed or it will overwrite what was just merged.

    Exit codes:
        0   done, or nothing to do
        1   error
        2   refused (no target identity could be determined)
#>

[CmdletBinding()]
param(
    [string]$DataPath,
    [string]$AccountId,
    [string]$OrgId,
    [switch]$Apply,
    [switch]$AllStores,
    [switch]$IncludeMissingTranscript,
    [switch]$Overwrite,
    [switch]$AllowSelfTerminate,
    [Alias('h')]
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\ClaudeRelocate.Common.ps1"

if ($Help -or $DataPath -in @('--help', '-help', '/?', '/h', 'help', '-?')) {
    Get-Help $PSCommandPath -Detailed
    exit 0
}

# Stop on an unsupported host before anything is inspected or changed.
Assert-SupportedHost

if (-not $DataPath) { $DataPath = Get-ClaudeEffectiveDataPath }
if (-not (Test-Path -LiteralPath $DataPath)) {
    Fail "Claude's data folder was not found at $DataPath. Run .\Test-ClaudePaths.ps1 first."
}

Write-Step "Reading session records from $DataPath"

$stores = @('claude-code-sessions')
if ($AllStores) { $stores += 'local-agent-mode-sessions' }

# ------------------------------------------------------ the target identity ----

Write-Step "Choosing the target account"

$targetAccount = $null
$targetOrg     = $null

if ($AccountId -or $OrgId) {
    if (-not ($AccountId -and $OrgId)) {
        Fail "Pass both -AccountId and -OrgId, or neither (to use the signed-in identity)."
    }
    # Resolve a prefix against the folders that actually exist, so a typo fails
    # here rather than silently creating a folder no Claude will ever read.
    $allDirs = @()
    foreach ($store in $stores) {
        $root = Join-Path $DataPath $store
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($a in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            foreach ($o in (Get-ChildItem -LiteralPath $a.FullName -Directory -ErrorAction SilentlyContinue)) {
                $allDirs += [pscustomobject]@{ Account = $a.Name; Org = $o.Name }
            }
        }
    }
    $match = @($allDirs | Where-Object { $_.Account -like "$AccountId*" -and $_.Org -like "$OrgId*" } |
              Select-Object -Property Account, Org -Unique)
    if ($match.Count -eq 0) {
        Fail "No existing folder matches account '$AccountId' org '$OrgId'. Run .\Show-ClaudeSessions.ps1 to see the ids on disk."
    }
    if ($match.Count -gt 1) {
        Write-Bad "That prefix matches more than one identity:"
        foreach ($m in $match) { Write-Info ("  " + $m.Account + " / " + $m.Org) }
        Fail "Give more of the id."
    }
    $targetAccount = $match[0].Account
    $targetOrg     = $match[0].Org
    Write-Info "Target given on the command line."
} else {
    $active = Get-ClaudeActiveIdentity
    if (-not $active) {
        Write-Bad "Could not work out which account is signed in."
        Write-Info "The app records it in main.log, which was not readable or has no"
        Write-Info "identity line yet. Start Claude once, then re-run; or name the"
        Write-Info "target yourself:"
        Write-Info "    .\Merge-ClaudeSessions.ps1 -AccountId <id> -OrgId <id>"
        Write-Info "Run .\Show-ClaudeSessions.ps1 to see the ids present on disk."
        exit 2
    }
    $targetAccount = $active.AccountId
    $targetOrg     = $active.OrgId
    Write-Info "Target is the signed-in identity, from the app's own log."
}

Write-Ok "Merging into account $targetAccount"
Write-Info "                org     $targetOrg"

# ------------------------------------------------------------- the planning ----

$transcripts = Get-ClaudeTranscriptIndex
$plan        = @()

foreach ($store in $stores) {
    $records = @(Get-ClaudeSessionRecords -DataPath $DataPath -Store $store)
    foreach ($r in $records) {
        $isTarget = ($r.AccountId -eq $targetAccount -and $r.OrgId -eq $targetOrg)
        if ($isTarget) { continue }

        $destDir  = Join-Path (Join-Path (Join-Path $DataPath $store) $targetAccount) $targetOrg
        $destPath = Join-Path $destDir ($r.SessionId + '.json')

        $action = 'copy'
        $reason = ''

        if (-not $r.Readable) {
            $action = 'skip'
            $reason = 'record is not valid JSON'
        } elseif (-not $r.CliSessionId) {
            $action = 'skip'
            $reason = 'record has no cliSessionId, so no transcript can be resolved'
        } elseif (-not $r.TranscriptPath -and -not $IncludeMissingTranscript) {
            $action = 'skip'
            $reason = 'transcript file is missing (use -IncludeMissingTranscript to merge anyway)'
        } elseif ((Test-Path -LiteralPath $destPath) -and -not $Overwrite) {
            $action = 'skip'
            $reason = 'already present in the target account'
        } elseif (Test-Path -LiteralPath $destPath) {
            $action = 'overwrite'
        }

        $plan += [pscustomobject]@{
            Store     = $store
            Action    = $action
            Reason    = $reason
            Title     = $r.Title
            From      = ($r.AccountId.Substring(0, [Math]::Min(8, $r.AccountId.Length)) + '/' +
                         $r.OrgId.Substring(0, [Math]::Min(8, $r.OrgId.Length)))
            Activity  = $r.LastActivityAt
            Source    = $r.RecordPath
            Dest      = $destPath
            DestDir   = $destDir
        }
    }
}

# ---------------------------------------------------------------- reporting ----

Write-Step "Plan"

if ($plan.Count -eq 0) {
    Write-Ok "Nothing to merge: every session on disk already belongs to this account."
    exit 0
}

$toCopy = @($plan | Where-Object { $_.Action -ne 'skip' })
$toSkip = @($plan | Where-Object { $_.Action -eq 'skip' })

Write-Host ""
Write-Host ("  {0,-30} {1,-19} {2,-19} {3}" -f 'TITLE', 'LAST ACTIVITY', 'FROM', 'ACTION') -ForegroundColor White
Write-Host ("  " + ('-' * 100)) -ForegroundColor DarkGray
foreach ($p in ($plan | Sort-Object -Property @{Expression='Action'}, @{Expression='Activity'; Descending=$true})) {
    $t = $p.Title
    if ($t.Length -gt 29) { $t = $t.Substring(0, 28) + '~' }
    $when = ''
    if ($p.Activity) { $when = $p.Activity.ToString('yyyy-MM-dd HH:mm') }
    $colour = 'Green'
    if ($p.Action -eq 'skip')      { $colour = 'DarkGray' }
    if ($p.Action -eq 'overwrite') { $colour = 'Yellow' }
    Write-Host ("  {0,-30} {1,-19} {2,-19} {3}" -f $t, $when, $p.From, $p.Action) -ForegroundColor $colour
}

if ($toSkip.Count -gt 0) {
    Write-Host ""
    Write-Info "Skipped, and why:"
    foreach ($g in ($toSkip | Group-Object Reason)) {
        Write-Info ("  {0,3} x {1}" -f $g.Count, $g.Name)
    }
}

Write-Host ""
Write-Info ("To merge: {0}    Skipped: {1}" -f $toCopy.Count, $toSkip.Count)

if ($toCopy.Count -eq 0) {
    Write-Host ""
    Write-Ok "Nothing left to do."
    exit 0
}

if (-not $Apply) {
    Write-Host ""
    Write-Warn "This was a dry run. Nothing has been changed."
    Write-Info "To do it:"
    Write-Info "    .\Merge-ClaudeSessions.ps1 -Apply"
    Write-Info "Close Claude first -- it rewrites records while it runs and would"
    Write-Info "overwrite the merge."
    exit 0
}

# ------------------------------------------------------------------- doing ----

Assert-NotInsideClaude -AllowSelfTerminate:$AllowSelfTerminate -ScriptPath $PSCommandPath
Stop-Claude

Write-Step "Merging"

# One backup of the target folder per run, before the first write. Cheap, and it
# makes the whole operation one Remove-Item away from undone.
$backupRoot = Join-Path $DataPath ('session-merge-backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
$backedUp   = @{}

$copied = 0
$failed = 0

foreach ($p in $toCopy) {
    if (-not (Test-Path -LiteralPath $p.DestDir)) {
        try {
            [IO.Directory]::CreateDirectory($p.DestDir) | Out-Null
        } catch {
            Write-Bad ("Could not create " + $p.DestDir + ": " + $_.Exception.Message)
            $failed++
            continue
        }
        if (-not (Test-Path -LiteralPath $p.DestDir)) {
            # The silent-mkdir failure mode of a virtualized path: CreateDirectory
            # reports success and nothing appears. Stop rather than report a merge
            # that did not happen.
            Write-Bad ("Created " + $p.DestDir + " but it does not exist.")
            Write-Info "That is the virtualized-path failure. Fix the data folder first:"
            Write-Info "    .\Test-ClaudePaths.ps1"
            Fail "Stopping: the target folder cannot be created."
        }
    }

    if (-not $backedUp.ContainsKey($p.DestDir)) {
        $relative = $p.DestDir.Substring($DataPath.Length).TrimStart('\')
        $backupDir = Join-Path $backupRoot $relative
        try {
            [IO.Directory]::CreateDirectory($backupDir) | Out-Null
            $existing = @(Get-ChildItem -LiteralPath $p.DestDir -Filter 'local_*.json' -File -ErrorAction SilentlyContinue)
            foreach ($e in $existing) {
                Copy-Item -LiteralPath $e.FullName -Destination $backupDir -Force
            }
            Write-Info ("Backed up " + $existing.Count + " existing record(s) from " + $relative)
        } catch {
            Write-Warn ("Could not back up " + $p.DestDir + ": " + $_.Exception.Message)
        }
        $backedUp[$p.DestDir] = $true
    }

    try {
        Copy-Item -LiteralPath $p.Source -Destination $p.Dest -Force
        # Confirm it actually landed: a copy onto a broken virtualized path can
        # report success without producing a file.
        if (-not (Test-Path -LiteralPath $p.Dest)) {
            throw "the copy reported success but the file is not there"
        }
        $copied++
    } catch {
        Write-Bad ("Failed: " + $p.Title + " -- " + $_.Exception.Message)
        $failed++
    }
}

Write-Host ""
if ($copied -gt 0) { Write-Ok "$copied session(s) merged." }
if ($failed -gt 0) { Write-Bad "$failed session(s) failed." }

if (Test-Path -LiteralPath $backupRoot) {
    Write-Info "The target account's previous records are backed up at:"
    Write-Info ("    " + $backupRoot)
    Write-Info "Delete it once you are happy with the result."
}

# ------------------------------------------------------------ verification ----

Write-Step "Verifying"

$after = @()
foreach ($store in $stores) {
    $after += @(Get-ClaudeSessionRecords -DataPath $DataPath -Store $store |
                Where-Object { $_.AccountId -eq $targetAccount -and $_.OrgId -eq $targetOrg })
}
$withTranscript = @($after | Where-Object { $_.TranscriptPath })
Write-Ok ("The signed-in account now has " + $after.Count + " session record(s), " +
          $withTranscript.Count + " with a transcript on disk.")

Write-Host ""
Write-Host "Next:" -ForegroundColor Cyan
Write-Host "  1. Start Claude from the Start menu." -ForegroundColor White
Write-Host "  2. Open the Code tab -- the merged sessions should be listed." -ForegroundColor White
Write-Host "  3. If any of them is empty when opened, its transcript was missing;" -ForegroundColor White
Write-Host "     .\Show-ClaudeSessions.ps1 reports which." -ForegroundColor White

if ($failed -gt 0) { exit 1 }
exit 0
