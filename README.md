# Claude-Relocate

A PowerShell toolkit that solves the two things that make the Claude desktop app
painful to live with on Windows:

1. **It fills up your `C:` drive** and gives you no way to move its data
   anywhere else.
2. **It hides your Claude Code history when you switch accounts**, so changing
   or renewing a subscription means losing your conversations and re-explaining
   entire projects from scratch.

Both are fixable. Neither requires reinstalling, admin rights, or giving
anything up.

## Contents

- [What it solves](#what-it-solves)
- [Features](#features)
- [Requirements](#requirements)
- [Setup](#setup)
- [Usage](#usage)
- [Command reference](#command-reference)
- [Exit codes](#exit-codes)
- [How it works](#how-it-works)
- [Troubleshooting](#troubleshooting)
- [Safety](#safety)
- [License](#license)

## What it solves

### 1. Reclaiming disk space

`%APPDATA%\Claude` holds sessions, settings, plugin and skill manifests, model
caches, VM bundles and sign-in state. It routinely reaches tens of gigabytes,
and on a small or full system drive that is the difference between a usable
machine and a constant low-disk warning. The app has no setting to move it.

The obvious workaround — move the folder to another drive and leave a junction
behind — **appears to work and then quietly corrupts the install**: sessions
vanish on restart, settings stop saving, and you get signed out at random, with
no error message of any kind. ([Why](#why-a-junction-breaks-the-app).)

This toolkit moves the folder **the way the app itself supports**, with no
junction anywhere, and repairs an install where the junction route was already
taken.

### 2. Keeping your conversations when you change accounts

Claude Code stores each session under the identity that created it:

```
claude-code-sessions\<accountId>\<orgId>\local_*.json
```

and the app loads **only** the folder for the account and org signed in right
now. Sign out, sign in with a different account — a second account of your own,
a work org, a renewed subscription — and every earlier conversation disappears
from the Code tab. The data is all still on disk. The app simply will not look
at it.

In practice that means either re-feeding an entire project's context into a
fresh session, or staying tied to one account purely to keep your history.

Neither is necessary, because **a session record contains no account or
organization field at all**. Identity is positional: it is the folder the record
sits in, and nothing else. The conversation itself isn't even in the record — it
lives in a separate, completely unscoped transcript file. So a record copied into
the signed-in account's folder is indistinguishable from one written there.

`Merge-ClaudeSessions.ps1` does that copy. Use as many accounts as you like, on
one machine, and keep every Claude Code conversation visible from whichever one
you are signed in as. ([Details and verification](#why-merging-accounts-works).)

## Features

**Storage**

- Move Claude's data folder to **any drive or folder** using
  `CLAUDE_USER_DATA_DIR`, the app's own supported override — no junction, no
  symlink, no reparse point.
- **Repair an install already broken** by a junction-based move, without
  reinstalling and without losing data.
- **Diagnose** with a read-only probe that tests each Win32 file-creation
  disposition against the real data folder and reports exactly which one fails.
- **Pre-flight every destination** for filesystem type, drive type, free space,
  recursion and virtualization before copying a single byte.
- A **fallback layout** that keeps small files on `C:` and links only the bulk
  folders, for machines where the environment override does not take effect.

**Sessions across accounts**

- **Merge sessions from every account on the machine** into the one you are
  signed in as, so switching accounts no longer costs you your history.
- **Dry run by default** — see exactly what would move, and why anything is
  skipped, before changing anything.
- **Non-destructive**: records are copied, not moved, so the original account
  keeps its own list and the target's previous records are backed up first.
- **Transcript-aware**: a record whose conversation file is missing is skipped
  by default rather than merged into a session that opens empty.
- **Inspect and export** any session on disk to readable Markdown, including
  ones the app refuses to display.

**Throughout**

- Reversible — every script that changes something can undo it, and nothing is
  deleted before its replacement is verified.
- No administrator rights required, and no network access at any point.
- Detects whether Claude is the MSIX/Store package or the plain installer, and
  adapts, since only one of them has the junction problem.

## Requirements

| | |
|---|---|
| OS | Windows 10 or Windows 11 |
| Shell | Windows PowerShell 5.1 (preinstalled) or PowerShell 7+ |
| Privileges | Standard user. Do **not** run elevated — see [Safety](#safety). |
| Claude | Desktop app, either the MSIX/Store package or the plain installer |

## Setup

```powershell
git clone https://github.com/amateur2light/Claude-Relocate.git
```

If you downloaded a ZIP instead, unblock the scripts — Windows marks files from
the internet and refuses to run them:

```powershell
Get-ChildItem .\*.ps1 | Unblock-File
```

Nothing to install, no dependencies. Run the scripts from the folder they live
in; they find each other automatically.

> **Run them from your own PowerShell window**, opened from the Start menu — not
> from a terminal inside Claude. Any script that changes something has to close
> Claude first, which would kill the script partway through if it were running
> inside it. The scripts detect this and refuse unless you pass
> `-AllowSelfTerminate`.

## Usage

### Always start here

Read-only, and safe to run while Claude is open:

```powershell
powershell -ExecutionPolicy Bypass -File .\Test-ClaudePaths.ps1
```

It reports your install type, whether the data folder can actually be written
to, and whether sessions are missing because of an account mismatch. Everything
below is a response to what it prints.

### Move the data off `C:`

Whether you are relocating for the first time or repairing a junction-based
move, the command is the same:

```powershell
powershell -ExecutionPolicy Bypass -File .\Set-ClaudeDataDir.ps1 -DataDir "D:\Claude\AppData-Claude"
```

It closes Claude, copies the data, verifies the copy, sets
`CLAUDE_USER_DATA_DIR` for your user account, and keeps the original as
`%APPDATA%\Claude.bak` — it prints the command to delete that once you are
satisfied, and never deletes it for you. If your data is already at the target
with a junction pointing to it, nothing is copied: the junction is removed and
the variable is set, in seconds.

> **The variable only reaches processes started after it was set.** The Start
> menu launches Claude through Explorer, which caches its environment, so the
> script does *not* start Claude for you — it offers to restart Explorer, or you
> can sign out and back in. Start Claude too early and it uses its old location
> and comes up empty and signed out.

Then verify:

```powershell
powershell -ExecutionPolicy Bypass -File .\Test-ClaudePaths.ps1
```

You want `CLAUDE_USER_DATA_DIR` reported as set *and in effect*, with no `[X]`
lines. If it says the setting is pending, something was started before the
variable existed — restart Claude and run it again.

To undo everything and put the data back on `C:`:

```powershell
powershell -ExecutionPolicy Bypass -File .\Set-ClaudeDataDir.ps1 -Revert
```

### Merge sessions from your other accounts

See what is there. This changes nothing:

```powershell
powershell -ExecutionPolicy Bypass -File .\Merge-ClaudeSessions.ps1
```

It lists every session belonging to another account, which ones it would merge,
and what it would skip and why. When the plan looks right, close Claude and
apply it:

```powershell
powershell -ExecutionPolicy Bypass -File .\Merge-ClaudeSessions.ps1 -Apply
```

Start Claude again and the merged conversations are in the Code tab, openable
and continuable as if they had always been yours.

> **Fix storage first if the diagnostic reported failures.** On a broken data
> folder the app cannot save session records at all, so a merge would be undone
> the moment Claude touched it.

To inspect or export sessions instead of merging them:

```powershell
powershell -ExecutionPolicy Bypass -File .\Show-ClaudeSessions.ps1 -OrphanedOnly
powershell -ExecutionPolicy Bypass -File .\Show-ClaudeSessions.ps1 -OrphanedOnly -Export "D:\claude-export"
```

## Command reference

Every script supports `-Help` (also `-h`, `--help`, `/?`) and prints full
PowerShell comment-based help.

### `Test-ClaudePaths.ps1`

Read-only diagnosis. Run first. Safe while Claude is open.

| Parameter | Description |
|---|---|
| `-DataPath <path>` | Inspect a specific folder instead of the detected one. |
| `-Help` | Show help. |

```powershell
.\Test-ClaudePaths.ps1
.\Test-ClaudePaths.ps1 -DataPath "D:\Claude\AppData-Claude"
```

### `Set-ClaudeDataDir.ps1`

Moves the data folder, and repairs a junction-based move. Closes Claude.

| Parameter | Description |
|---|---|
| `-DataDir <path>` | Where the data should live. Prompted for if omitted. |
| `-Revert` | Restore `%APPDATA%\Claude` and clear the variable. |
| `-AllowSelfTerminate` | Permit running from inside Claude. Not recommended. |
| `-Help` | Show help. |

```powershell
.\Set-ClaudeDataDir.ps1 -DataDir "D:\Claude\AppData-Claude"
.\Set-ClaudeDataDir.ps1 -Revert
```

### `Merge-ClaudeSessions.ps1`

Copies sessions from your other accounts into the one signed in now. Dry run
unless `-Apply`. Closes Claude when applying.

| Parameter | Description |
|---|---|
| `-Apply` | Actually copy. Without it, reports the plan and changes nothing. |
| `-DataPath <path>` | Read from a specific data folder. |
| `-AccountId <id>` | Merge into this account instead of the signed-in one. Prefix accepted; needs `-OrgId`. |
| `-OrgId <id>` | Merge into this org instead of the signed-in one. Prefix accepted. |
| `-AllStores` | Also merge `local-agent-mode-sessions`, not just `claude-code-sessions`. |
| `-IncludeMissingTranscript` | Merge records whose conversation file is gone. Off by default. |
| `-Overwrite` | Replace a record already present in the target. Off by default. |
| `-AllowSelfTerminate` | Permit running from inside Claude. Not recommended. |
| `-Help` | Show help. |

```powershell
.\Merge-ClaudeSessions.ps1                       # dry run
.\Merge-ClaudeSessions.ps1 -Apply
.\Merge-ClaudeSessions.ps1 -AllStores -Apply
.\Merge-ClaudeSessions.ps1 -AccountId 7ee43a49 -OrgId 00a4704d
```

### `Show-ClaudeSessions.ps1`

Lists every session record on disk, marks the ones the app will not display, and
exports transcripts. Read-only.

| Parameter | Description |
|---|---|
| `-DataPath <path>` | Read from a specific data folder. |
| `-OrphanedOnly` | Only sessions belonging to another account or organization. |
| `-SessionId <prefix>` | Full detail for one session; an id prefix is enough. |
| `-Export <dir>` | Write `.md` transcripts, raw `.jsonl`, records and an index. |
| `-IncludeToolCalls` | Keep tool calls and results in the export; prose only by default. |
| `-Help` | Show help. |

```powershell
.\Show-ClaudeSessions.ps1
.\Show-ClaudeSessions.ps1 -OrphanedOnly
.\Show-ClaudeSessions.ps1 -SessionId e22deee7
.\Show-ClaudeSessions.ps1 -OrphanedOnly -Export "D:\claude-export"
```

### `Split-ClaudeData.ps1`

Fallback layout: keeps `%APPDATA%\Claude` a real folder and links only the bulk
subfolders, so files needing atomic writes stay on `C:`. For machines where
`CLAUDE_USER_DATA_DIR` does not take effect. Closes Claude. See
[the caveat](#caveat-on-split-claudedataps1).

| Parameter | Description |
|---|---|
| `-Destination <path>` | The folder the data was already moved to. |
| `-BulkFolders <names>` | Which subfolders to link. Default: `vm_bundles`, `claude-code`, `claude-code-vm`. |
| `-CleanTarget` | Remove the non-bulk leftovers from the destination afterwards. |
| `-StrictVerify` | Treat any warning as fatal and roll back. |
| `-AllowSelfTerminate` | Permit running from inside Claude. Not recommended. |
| `-Help` | Show help. |

```powershell
.\Split-ClaudeData.ps1 -Destination "D:\Claude\AppData-Claude" -CleanTarget
```

### `Move-ClaudeData.ps1`

The plain junction move. Correct on an unpackaged install; refuses up front on
an MSIX one, where it cannot work. Closes Claude.

| Parameter | Description |
|---|---|
| `-Destination <path>` | Base folder to move the data into. |
| `-KeepBackup` | Keep `%APPDATA%\Claude.bak` instead of offering to delete it. |
| `-Rollback` | Undo the move: remove the junction and restore the data. |
| `-Force` | Proceed even where the layout is known not to work. |
| `-AllowSelfTerminate` | Permit running from inside Claude. Not recommended. |
| `-Help` | Show help. |

```powershell
.\Move-ClaudeData.ps1 -Destination "D:\ClaudeData"
.\Move-ClaudeData.ps1 -Rollback
```

### `Repair-ClaudeJunction.ps1`

Answers "can't I just recreate the junction?" from your own machine's state. It
diagnoses, explains why not, and stops.

| Parameter | Description |
|---|---|
| `-Destination <path>` | The junction target to test against. |
| `-Force` | Recreate the junction anyway. |
| `-AllowSelfTerminate` | Permit running from inside Claude. Not recommended. |
| `-Help` | Show help. |

### `ClaudeRelocate.Common.ps1`

Shared library, dot-sourced by all of the above — the write probe, install
detection, shutdown logic, destination checks and session readers. Not a script;
do not run it directly.

## Exit codes

`Test-ClaudePaths.ps1` is scriptable:

| Code | Meaning |
|---|---|
| 0 | No problems found |
| 1 | Atomic writes are failing under the data folder |
| 2 | Writes are fine, but the sessions on disk belong to another account or org |
| 3 | No data folder to inspect |

The scripts that change things exit `0` on success and `1` on error.
`Move-ClaudeData.ps1` and `Repair-ClaudeJunction.ps1` use `2` to mean they
refused a layout that cannot work on this machine, and
`Merge-ClaudeSessions.ps1` uses `2` when no target identity could be determined
— deliberate stops, not failures.

## How it works

### Why merging accounts works

Three things, each checkable on your own machine:

**A session record has no identity in it.** Open any `local_*.json` and look:
`sessionId`, `cliSessionId`, `cwd`, `title`, `model`, timestamps, permissions.
No `accountId`, no `orgId`, no `userId`. The only thing tying a session to an
account is which folder it is in.

**The conversation is stored separately, with no scoping whatsoever.** The
record points at a `cliSessionId`; the actual transcript lives at:

```
%USERPROFILE%\.claude\projects\<encoded-cwd>\<cliSessionId>.jsonl
```

indexed by working directory, with no account anywhere in the path. This is also
why `claude --resume` in the terminal happily lists sessions the Code tab
refuses to show: the CLI indexes transcripts by directory and ignores accounts
entirely, while the app looks only in the signed-in account's folder.

**The app reads whatever is in that folder.** It logs
`Loaded N persisted sessions from ...<account>...<org>...` on startup. A record
copied in is a record it loads.

So merging is a file copy into the right folder, and
`Merge-ClaudeSessions.ps1` is mostly care around the edges: resolving the target
identity from the app's own log, confirming each record parses and its
transcript exists, backing up the target folder, never overwriting by default,
and verifying that each copy actually landed.

Records are **copied, not moved**, so signing back into the original account
still shows its own sessions. Nothing is taken away from anywhere.

There is also a supported route for the same goal:

```
Help > Troubleshooting > Import Claude Code CLI Sessions...
```

It rebuilds records from the transcripts in `.claude\projects`. It is the better
option when the records themselves are gone and only transcripts remain. It is
the worse option otherwise, because it discards the original record's metadata
and hides sessions *"in folders you haven't trusted in Claude yet"*. Both routes
need the data folder to be writable first.

### Why a junction breaks the app

After `%APPDATA%\Claude` is moved behind a junction: sessions are present while
the app is open and gone after a restart, you are signed out repeatedly, added
MCP servers and plugins disappear, no error is ever shown, and
`%LOCALAPPDATA%\Claude\logs\main.log` fills with `EEXIST: file already exists`
on paths ending in `.tmp`.

Claude for Windows ships as an **MSIX package** whose manifest enables
`FileSystemWriteVirtualization`. That makes `%APPDATA%\Claude` a copy-on-write
*virtualized* path, and a reparse point at the root of one breaks the
`FILE_CREATE` disposition. Measured on an affected machine:

| Path | `CREATE_NEW` |
|---|---|
| the target folder directly, e.g. `D:\Claude\AppData-Claude` | OK |
| a new junction to that **same target** under another name | OK |
| a new junction named `Claude2` directly under `Roaming` | OK |
| the live `%APPDATA%\Claude` junction | **ERROR_FILE_EXISTS (80)** |

The target is fine, junctions are fine, and the live junction's reparse buffer
is byte-identical to a working one. **The path is the problem, not the link** —
which is why recreating the junction cannot help, and why
`Repair-ClaudeJunction.ps1` refuses to pretend otherwise.

Only `CREATE_NEW` fails. `CREATE_ALWAYS`, `OPEN_ALWAYS` and `OPEN_EXISTING` all
succeed, and `mkdir` reports success while silently doing nothing. That is the
whole bug, because Claude saves every durable record *atomically*: create
`<name>.tmp` with an exclusive create, write it, rename it over the real file.
The create fails, so the save never happens — while every overwrite keeps
working, which is why the app looks healthy. Affected writes include session
records, `claude_desktop_config.json`, plugin and skill manifests, and the
device registry.

Sessions therefore vanish on the next launch. And because the device credential
can never reach disk, the sign-in is eventually rejected as stale
(`session_stale_relogin`) and the app signs you out
(`[signin] ... involuntary=1: yes`).

### Why `CLAUDE_USER_DATA_DIR` is the fix

Claude's main process reads it at startup and calls
`app.setPath("userData", ...)` with it, plus `app.setPath("logs", ...)` for
`<DataDir>\Logs`. Several other code paths branch on the same variable, so it is
a first-class override rather than a debug hook. No reparse point is involved
anywhere, so none of the above applies.

### Caveat on `Split-ClaudeData.ps1`

This layout keeps `%APPDATA%\Claude` a real folder and links only `vm_bundles`,
`claude-code` and `claude-code-vm`. Those links are themselves reparse points
inside the same virtualized location, and the app creates directories inside them
(`claude-code\<version>` when Claude Code updates). Whether that holds up over
time was never verified — testing it properly means closing Claude and waiting
for an update. The script probes inside every link it creates and reports any
that came out broken, rather than assuming they are fine.

Prefer `Set-ClaudeDataDir.ps1`, which needs no junction at all.

## Troubleshooting

**"... cannot be loaded because running scripts is disabled."**
Use the `powershell -ExecutionPolicy Bypass -File ...` form shown throughout, or
`Unblock-File` the scripts first.

**The script refuses to run inside Claude.**
By design — it would kill itself partway through. Open PowerShell from the Start
menu instead.

**`Test-ClaudePaths.ps1` says the setting is pending.**
Something was started before `CLAUDE_USER_DATA_DIR` existed, often the shell you
are running from. Close Claude, restart Explorer or sign out and in, then
re-run.

**Merged sessions are not in the Code tab.**
Claude caches its session list in memory and rewrites records as it runs, so it
must be fully closed when the merge is applied — from the system tray, not just
the window — and started again afterwards.

**A merged session opens empty.**
Its transcript file is missing, so only the metadata came across. Run
`.\Show-ClaudeSessions.ps1` to see which records have no transcript on disk.

**No Claude install found.**
Detection tries running processes, the Appx cmdlets, the per-user AppModel
registry, `WindowsApps` and the unpackaged install folders. If Claude is
installed under a different Windows user, run the script as that user.

**Running under PowerShell 7 and install details look thin.**
The `Appx` cmdlets do not exist there, so detection falls back to the registry.
Use `powershell.exe` (5.1) if anything looks wrong.

**Claude is empty and signed out after relocating.**
It was started before the environment variable reached it. Close it fully from
the system tray and start it again.

## Safety

- **Do not run elevated.** `CLAUDE_USER_DATA_DIR` is a per-user variable;
  elevating as a different account writes it to that account's profile, where
  the Claude you actually use will never see it. `Set-ClaudeDataDir.ps1` warns
  if it notices.
- Nothing is deleted before its replacement is verified; failures restore the
  previous state.
- Merging copies records and never deletes the originals, and backs up the
  target account's existing records before the first write.
- Where the data lives is always established *before* a junction is removed, so
  a wrong argument cannot strip the link and leave nothing to restore from.
- On `-Revert`, the data is restored *before* the variable is cleared, so a
  failed copy still leaves a working configuration.
- Junction removal always uses `rmdir`, never `Remove-Item -Recurse`, which on
  Windows PowerShell 5.1 deletes *through* a junction into the real data.
- Claude is asked to quit before being force-killed. A forced kill of Electron
  skips the clean shutdown and can lose the last flush of the cookie store.
- Destinations are checked before anything is copied: the drive must exist, be
  fixed rather than removable or network, be NTFS where a junction is involved,
  have the free space, and not sit inside the source or a virtualized location.
- `Test-ClaudePaths.ps1` and `Show-ClaudeSessions.ps1` only read, apart from the
  probe files the first one writes and removes again.
- No script contacts the network or touches your account.

This works on your own data, on one machine, across accounts you control. It
moves local files between local folders; it does not touch authentication,
entitlements or anything server-side.

Exported transcripts contain real conversation text; `.gitignore` excludes them,
and they should be treated as private.

## Contributing

Findings here were established by measurement, and the scripts re-measure rather
than assume. If your machine disagrees with the tables above, the probe output
is the authority — please open an issue with the output of:

```powershell
powershell -ExecutionPolicy Bypass -File .\Test-ClaudePaths.ps1
```

Note that it prints account and organization IDs; redact them if you would
rather not share them.

## License

MIT — see [LICENSE](LICENSE).
