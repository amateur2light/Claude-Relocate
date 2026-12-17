<#
.SYNOPSIS
    Lists Claude Code sessions stored on disk, shows which ones the app will
    not display because they belong to a different account or organization,
    and exports their transcripts to readable Markdown.

.DESCRIPTION
    Claude loads Claude Code sessions only from the folder for the account and
    org that is signed in right now:

        <data>\claude-code-sessions\<accountId>\<orgId>\local_*.json

    Sign in as a different account or organization and the older sessions are
    still on disk but invisible in the Code tab. This script finds them.

    What is where
      The local_*.json record holds metadata only - title, working directory,
      model, timestamps - plus a cliSessionId. The conversation itself lives
      in a separate file:

        %USERPROFILE%\.claude\projects\<encoded-cwd>\<cliSessionId>.jsonl

      Those transcripts are untouched by any relocation problem, so even a
      session the app refuses to list can be read and exported in full.

    How to get them back into the app
      Preferred: .\Merge-ClaudeSessions.ps1

      A session record contains no accountId or orgId - identity is just the
      folder it sits in - and the transcript it points at is not scoped to an
      account at all. So copying the record into the signed-in account's folder
      is enough, and that is what Merge-ClaudeSessions.ps1 does, keeping the
      original record's title, cwd and timestamps intact. It is a dry run until
      you pass -Apply.

      Alternative: the app's own importer

        Help > Troubleshooting > Import Claude Code CLI Sessions...

      It REBUILDS records from the transcripts in .claude\projects rather than
      copying the existing ones. Better when the records themselves are gone and
      only transcripts remain; worse otherwise, because the original metadata is
      discarded and the picker leaves out sessions already in your list,
      previously deleted, or "in folders you haven't trusted in Claude yet".

      This is the same data the CLI's "claude --resume" offers, which is why
      resume works there while the Code tab shows nothing: the CLI indexes
      transcripts by working directory and ignores accounts entirely.

      Either route writes session records, so neither can work while the data
      folder fails atomic writes. Run .\Test-ClaudePaths.ps1 first and fix that
      if it reports a problem.

    This script itself only ever reads. Merging is a separate, explicit step.

.PARAMETER DataPath
    The data folder to inspect. Defaults to %APPDATA%\Claude, or to
    $env:CLAUDE_USER_DATA_DIR when that is set.

.PARAMETER OrphanedOnly
    List only sessions whose account/org is not the one signed in now.

.PARAMETER SessionId
    Show full detail for one session. Accepts the full
    "local_<uuid>" id, the bare uuid, or any unambiguous prefix.

.PARAMETER Export
    Directory to write exports into. Each selected session produces a
    Markdown transcript and a copy of the raw .jsonl. Writes an index.md too.

.PARAMETER IncludeToolCalls
    Include tool calls and their results in the exported Markdown. Off by
    default, which keeps the prose readable.

.PARAMETER Help
    Show this help. Also works as -h, --help or /?.

.EXAMPLE
    .\Show-ClaudeSessions.ps1
    .\Show-ClaudeSessions.ps1 -OrphanedOnly
    .\Show-ClaudeSessions.ps1 -SessionId e22deee7
    .\Show-ClaudeSessions.ps1 -OrphanedOnly -Export "D:\claude-session-export"

.NOTES
    Read-only. Safe to run while Claude is open.
#>

[CmdletBinding()]
param(
    [string]$DataPath,
    [switch]$OrphanedOnly,
    [string]$SessionId,
    [string]$Export,
    [switch]$IncludeToolCalls,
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

if (-not $DataPath) {
    # The persisted setting, not just this shell's copy: a shell started before
    # CLAUDE_USER_DATA_DIR was set would otherwise look in the old location and
    # report no sessions at all.
    $DataPath = Get-ClaudeEffectiveDataPath
}

function Format-Size($bytes) {
    if ($null -eq $bytes) { return '-' }
    if ($bytes -ge 1MB) { return ("{0,7:N1} MB" -f ($bytes / 1MB)) }
    return ("{0,7:N0} KB" -f ($bytes / 1KB))
}

function Get-SafeName($text, $max) {
    if (-not $text) { $text = 'untitled' }
    $clean = ($text -replace '[^\w\- ]', '').Trim()
    $clean = $clean -replace '\s+', '-'
    if (-not $clean) { $clean = 'untitled' }
    if ($clean.Length -gt $max) { $clean = $clean.Substring(0, $max) }
    return $clean.Trim('-')
}

# Pulls the readable text out of one message content block.
function Get-BlockText($block) {
    if ($null -eq $block) { return $null }
    if ($block -is [string]) { return $block }
    switch ($block.type) {
        'text'     { return $block.text }
        'thinking' { return $null }   # internal reasoning, left out
        'tool_use' {
            if (-not $IncludeToolCalls) { return $null }
            $inputText = ''
            try { $inputText = ($block.input | ConvertTo-Json -Depth 4 -Compress) } catch { $inputText = '<unreadable>' }
            if ($inputText.Length -gt 1500) { $inputText = $inputText.Substring(0, 1500) + ' ...(truncated)' }
            return ("**[tool: {0}]**`n`n``````json`n{1}`n``````" -f $block.name, $inputText)
        }
        'tool_result' {
            if (-not $IncludeToolCalls) { return $null }
            $c = $block.content
            $txt = ''
            if ($c -is [string]) { $txt = $c }
            elseif ($c -is [array]) { $txt = (($c | ForEach-Object { $_.text }) -join "`n") }
            if ($txt.Length -gt 1500) { $txt = $txt.Substring(0, 1500) + ' ...(truncated)' }
            return ("**[tool result]**`n`n```````n{0}`n``````" -f $txt)
        }
    }
    return $null
}

<#
Renders a transcript .jsonl as Markdown. The transcript is conversation data,
so everything from it is emitted as literal text and never interpreted.
#>
function Export-Transcript {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$OutFile
    )

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# " + $Record.Title)
    [void]$sb.AppendLine()
    [void]$sb.AppendLine("| | |")
    [void]$sb.AppendLine("|---|---|")
    [void]$sb.AppendLine("| Session | ``$($Record.SessionId)`` |")
    [void]$sb.AppendLine("| Transcript | ``$($Record.CliSessionId)`` |")
    [void]$sb.AppendLine("| Working directory | ``$($Record.Cwd)`` |")
    [void]$sb.AppendLine("| Model | $($Record.Model) |")
    [void]$sb.AppendLine("| Created | $($Record.CreatedAt) |")
    [void]$sb.AppendLine("| Last activity | $($Record.LastActivityAt) |")
    [void]$sb.AppendLine("| Account / org | ``$($Record.AccountId)`` / ``$($Record.OrgId)`` |")
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('---')
    [void]$sb.AppendLine()

    $turns = 0
    if ($Record.TranscriptPath -and (Test-Path -LiteralPath $Record.TranscriptPath)) {
        $reader = [IO.File]::OpenText($Record.TranscriptPath)
        try {
            while ($null -ne ($line = $reader.ReadLine())) {
                if (-not $line.Trim()) { continue }
                $o = $null
                try { $o = $line | ConvertFrom-Json } catch { continue }
                if ($o.type -ne 'user' -and $o.type -ne 'assistant') { continue }
                if ($o.isSidechain) { continue }
                if (-not $o.message) { continue }

                $parts = @()
                $content = $o.message.content
                if ($content -is [string]) {
                    $parts += $content
                } elseif ($content -is [array]) {
                    foreach ($b in $content) {
                        $t = Get-BlockText $b
                        if ($t) { $parts += $t }
                    }
                }
                $body = ($parts -join "`n`n").Trim()
                if (-not $body) { continue }

                $who = 'User'
                if ($o.type -eq 'assistant') { $who = 'Claude' }
                $when = ''
                if ($o.timestamp) { $when = " - $($o.timestamp)" }

                [void]$sb.AppendLine("## $who$when")
                [void]$sb.AppendLine()
                [void]$sb.AppendLine($body)
                [void]$sb.AppendLine()
                $turns++
            }
        } finally {
            $reader.Close()
        }
    } else {
        [void]$sb.AppendLine('_No transcript file was found for this session._')
    }

    [IO.File]::WriteAllText($OutFile, $sb.ToString(), [Text.UTF8Encoding]::new($false))
    return $turns
}

# ----------------------------------------------------------------- gather ----

Write-Step "Reading session records from $DataPath"
$records = @(Get-ClaudeSessionRecords -DataPath $DataPath)
if ($records.Count -eq 0) {
    Write-Warn "No Claude Code session records found."
    exit 0
}
Write-Ok "$($records.Count) session record(s) found."

$active = Get-ClaudeActiveIdentity
if ($active) {
    Write-Info ("Signed in as : account $($active.AccountId)")
    Write-Info ("               org     $($active.OrgId)")
} else {
    Write-Warn "Could not read the signed-in account/org from the app log; nothing will be marked orphaned."
}

foreach ($r in $records) {
    $isOrphan = $false
    if ($active -and -not ($r.AccountId -eq $active.AccountId -and $r.OrgId -eq $active.OrgId)) {
        $isOrphan = $true
    }
    Add-Member -InputObject $r -NotePropertyName 'Orphaned' -NotePropertyValue $isOrphan -Force
}

$selected = $records
if ($OrphanedOnly) { $selected = @($records | Where-Object { $_.Orphaned }) }
if ($SessionId) {
    $needle = $SessionId.Trim()
    $selected = @($selected | Where-Object {
        $_.SessionId -eq $needle -or
        $_.CliSessionId -eq $needle -or
        $_.SessionId -like "*$needle*" -or
        ($_.CliSessionId -and $_.CliSessionId -like "$needle*")
    })
    if ($selected.Count -eq 0) { Fail "No session matched '$SessionId'." }
}

$selected = @($selected | Sort-Object -Property LastActivityAt -Descending)

# ------------------------------------------------------------------- list ----

Write-Step "Sessions"
Write-Host ""
Write-Host ("  {0,-30} {1,-19} {2,-10} {3,-10} {4}" -f 'TITLE', 'LAST ACTIVITY', 'RECORD', 'TRANSCRIPT', 'WHERE') -ForegroundColor White
Write-Host ("  " + ('-' * 104)) -ForegroundColor DarkGray

foreach ($r in $selected) {
    $title = $r.Title
    if ($title.Length -gt 29) { $title = $title.Substring(0, 28) + '~' }
    $when = '-'
    if ($r.LastActivityAt) { $when = $r.LastActivityAt.ToString('yyyy-MM-dd HH:mm') }

    $where = 'signed-in account'
    $colour = 'Green'
    if ($r.Orphaned) {
        $acctShort = $r.AccountId
        if ($acctShort.Length -gt 8) { $acctShort = $acctShort.Substring(0, 8) }
        $orgShort = $r.OrgId
        if ($orgShort.Length -gt 8) { $orgShort = $orgShort.Substring(0, 8) }
        $where  = "other account $acctShort/$orgShort"
        $colour = 'Yellow'
    }
    $tsize = Format-Size $r.TranscriptSize
    if (-not $r.TranscriptPath) { $tsize = 'MISSING'; $colour = 'Red' }

    Write-Host ("  {0,-30} {1,-19} {2,-10} {3,-10} {4}" -f `
        $title, $when, (Format-Size $r.RecordSize).Trim(), $tsize.Trim(), $where) -ForegroundColor $colour
}

$orphanCount = @($records | Where-Object { $_.Orphaned }).Count
Write-Host ""
if ($orphanCount -gt 0) {
    Write-Warn "$orphanCount session(s) belong to another account/org, so the Code tab will not list them."
    Write-Info ""
    Write-Info "To bring them into the account you are signed in as now:"
    Write-Info "    .\Merge-ClaudeSessions.ps1            (dry run, changes nothing)"
    Write-Info "    .\Merge-ClaudeSessions.ps1 -Apply     (close Claude first)"
    Write-Info ""
    Write-Info "A session record holds no accountId or orgId, and the transcript it"
    Write-Info "points at is not account-scoped, so copying the record into the"
    Write-Info "signed-in account's folder is all it takes. Originals are kept."
    Write-Info ""
    Write-Info "The app also has an importer that rebuilds records from transcripts:"
    Write-Info "    Help > Troubleshooting > Import Claude Code CLI Sessions..."
    Write-Info "Use that one if the records themselves are gone."
    Write-Info ""
    Write-Info "Importing has to write new session records, so fix any atomic-write"
    Write-Info "failure first (.\Test-ClaudePaths.ps1), or the import will fail too."
    Write-Info "You can also export the transcripts here and now with -Export."
}

# ----------------------------------------------------------------- detail ----

if ($SessionId -and $selected.Count -ge 1) {
    Write-Step "Detail"
    foreach ($r in $selected) {
        Write-Host ""
        Write-Info ("Title          : " + $r.Title)
        Write-Info ("Session id     : " + $r.SessionId)
        Write-Info ("Transcript id  : " + $r.CliSessionId)
        Write-Info ("Working dir    : " + $r.Cwd)
        Write-Info ("Model          : " + $r.Model)
        Write-Info ("Created        : " + $r.CreatedAt)
        Write-Info ("Last activity  : " + $r.LastActivityAt)
        Write-Info ("Archived       : " + $r.IsArchived)
        Write-Info ("Account / org  : " + $r.AccountId + " / " + $r.OrgId)
        Write-Info ("Listed by app  : " + $(if ($r.Orphaned) { 'NO - different account/org' } else { 'yes' }))
        Write-Info ("Record         : " + $r.RecordPath)
        if ($r.TranscriptPath) {
            Write-Info ("Transcript     : " + $r.TranscriptPath)
        } else {
            Write-Warn  "Transcript     : not found"
        }
    }
}

# ----------------------------------------------------------------- export ----

if ($Export) {
    $Export = [IO.Path]::GetFullPath($Export.Trim().Trim('"').TrimEnd('\'))
    Write-Step "Exporting $($selected.Count) session(s) to $Export"
    New-Item -ItemType Directory -Path $Export -Force | Out-Null

    $index = New-Object System.Text.StringBuilder
    [void]$index.AppendLine('# Exported Claude Code sessions')
    [void]$index.AppendLine()
    [void]$index.AppendLine("Exported $(Get-Date -Format 'yyyy-MM-dd HH:mm') from ``$DataPath``.")
    [void]$index.AppendLine()
    [void]$index.AppendLine('| Title | Last activity | Turns | Account / org | File |')
    [void]$index.AppendLine('|---|---|---|---|---|')

    $n = 0
    foreach ($r in $selected) {
        $n++
        $short = 'nocli'
        if ($r.CliSessionId -and $r.CliSessionId.Length -ge 8) { $short = $r.CliSessionId.Substring(0, 8) }
        $base = "{0:d2}-{1}-{2}" -f $n, (Get-SafeName $r.Title 40), $short
        $md   = Join-Path $Export ($base + '.md')

        $turns = Export-Transcript -Record $r -OutFile $md

        if ($r.TranscriptPath -and (Test-Path -LiteralPath $r.TranscriptPath)) {
            Copy-Item -LiteralPath $r.TranscriptPath -Destination (Join-Path $Export ($base + '.jsonl')) -Force
        }
        if (Test-Path -LiteralPath $r.RecordPath) {
            Copy-Item -LiteralPath $r.RecordPath -Destination (Join-Path $Export ($base + '.session.json')) -Force
        }

        $when = '-'
        if ($r.LastActivityAt) { $when = $r.LastActivityAt.ToString('yyyy-MM-dd HH:mm') }
        $acctShort = $r.AccountId
        if ($acctShort.Length -gt 8) { $acctShort = $acctShort.Substring(0, 8) }
        $orgShort = $r.OrgId
        if ($orgShort.Length -gt 8) { $orgShort = $orgShort.Substring(0, 8) }
        [void]$index.AppendLine("| $($r.Title) | $when | $turns | $acctShort / $orgShort | [$base.md](./$base.md) |")

        Write-Ok ("{0,-44} {1,4} turn(s)" -f ($base + '.md'), $turns)
    }

    [IO.File]::WriteAllText((Join-Path $Export 'index.md'), $index.ToString(), [Text.UTF8Encoding]::new($false))
    Write-Host ""
    Write-Ok "Wrote index.md"
    Write-Host ""
    Write-Host "Exported to $Export" -ForegroundColor Green
    Write-Host "Each session has a readable .md, the raw .jsonl transcript and its .session.json record." -ForegroundColor White
}
