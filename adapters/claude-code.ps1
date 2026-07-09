# adapters\claude-code.ps1 -- ChatSourceAdapter for Anthropic Claude Code CLI.
#
# Part of texpop (https://github.com/dyed-eye/texpop).
#
# Transcript layout:
#   $env:USERPROFILE\.claude\projects\<encoded-cwd>\*.jsonl
# where <encoded-cwd> is the working directory with ':' '\' '.' all replaced by '-'.
#
# Each line is a JSON object. Assistant text lines look roughly like:
#   {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"..."}]},"requestId":"..."}
# Project sessions are also tagged by an 'aiTitle' line which mirrors the WT tab title.
#
# Dot-sourced from show.ps1; depends on:
#   - $script:Adapters       : array, this file appends to it
#   - Log                    : function defined in show.ps1
#   - $script:ClaudeProjectsRoot : root path (set by show.ps1 from -ProjectsRoot)

# ---------- Helpers (Claude-specific) ----------

function Resolve-ClaudeProjectDirForCwd {
    param([string]$cwd, [string]$projectsRoot)
    if (-not $cwd) { return $null }
    # Claude Code encodes project dir names by replacing EVERY non-alphanumeric
    # codepoint with '-', not just ':' '\' '.'. Underscores, spaces, and
    # non-ASCII letters (Cyrillic etc.) all collapse to one '-' per codepoint.
    # PowerShell's -replace is Unicode-aware so the character class works on
    # codepoints as expected. Examples:
    #   C:\path\to\my_repo                 -> C--path-to-my-repo
    #   C:\path\to\repo with spaces        -> C--path-to-repo-with-spaces
    $encoded = ($cwd -replace '[^A-Za-z0-9]', '-')
    $candidates = @(
        $encoded,
        ($encoded.Substring(0,1).ToLower() + $encoded.Substring(1))
    )
    foreach ($c in $candidates) {
        $p = Join-Path $projectsRoot $c
        if (Test-Path $p) {
            Log "  CWD '$cwd' -> project dir '$c'"
            return $p
        }
    }
    Log "  CWD '$cwd' -> NO project dir match (tried: $($candidates -join ', '))"
    return $null
}

function Find-ClaudeNewestJsonl {
    param([string]$projectDir)
    Get-ChildItem -Path $projectDir -Filter '*.jsonl' -File `
        -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
}

# Read last ~60KB of a jsonl, find the most recent {"type":"ai-title","aiTitle":"..."} line.
function Get-ClaudeAiTitle {
    param([System.IO.FileInfo]$file)
    try {
        $size      = $file.Length
        $chunkSize = [int][Math]::Min(60000, $size)
        $stream = [System.IO.File]::Open($file.FullName, 'Open', 'Read', 'ReadWrite')
        try {
            if ($size -gt $chunkSize) {
                $stream.Seek(-$chunkSize, [System.IO.SeekOrigin]::End) | Out-Null
            }
            $buf = [byte[]]::new([int][Math]::Min($size, $chunkSize))
            $br  = $stream.Read($buf, 0, $buf.Length)
            $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $br)
        } finally { $stream.Dispose() }

        $matches = [regex]::Matches($text, '"aiTitle":"((?:[^"\\]|\\.)*)"')
        if ($matches.Count -eq 0 -and $size -gt $chunkSize) {
            # Tail read missed it; try the head too. The aiTitle line is
            # usually written near the start of long transcripts.
            $stream2 = [System.IO.File]::Open($file.FullName, 'Open', 'Read', 'ReadWrite')
            try {
                $buf2 = [byte[]]::new([int][Math]::Min(60000, $size))
                $br2  = $stream2.Read($buf2, 0, $buf2.Length)
                $head = [System.Text.Encoding]::UTF8.GetString($buf2, 0, $br2)
                $matches = [regex]::Matches($head, '"aiTitle":"((?:[^"\\]|\\.)*)"')
            } finally { $stream2.Dispose() }
        }
        if ($matches.Count -eq 0) { return $null }
        return $matches[$matches.Count - 1].Groups[1].Value
    } catch { return $null }
}

# Read the entire jsonl into a string array of lines, capped at ~maxBytes from
# the tail. Returns @() on error. Used by the modal-detection helpers below.
function Read-ClaudeJsonlTail {
    param([System.IO.FileInfo]$file, [int]$maxBytes = 1500000)
    try {
        $size      = $file.Length
        $chunkSize = [int][Math]::Min($maxBytes, $size)
        $stream = [System.IO.File]::Open($file.FullName, 'Open', 'Read', 'ReadWrite')
        try {
            if ($size -gt $chunkSize) {
                $stream.Seek(-$chunkSize, [System.IO.SeekOrigin]::End) | Out-Null
            }
            $buf = [byte[]]::new($chunkSize)
            [void]$stream.Read($buf, 0, $chunkSize)
            $text = [System.Text.Encoding]::UTF8.GetString($buf)
        } finally { $stream.Dispose() }
        $lines = $text.Split([char]"`n")
        if ($size -gt $chunkSize -and $lines.Count -gt 0) {
            # Drop the partial first line.
            $lines = $lines | Select-Object -Skip 1
        }
        return ,$lines
    } catch {
        return ,@()
    }
}

# Return the most recent ExitPlanMode tool_use line (raw JSON string) that has
# NOT been resolved by a following tool_result. Returns $null if none active.
function Get-ActivePlanModeLine {
    param([string[]]$lines)
    # Find latest tool_use for ExitPlanMode.
    $planIdx     = -1
    $planToolId  = $null
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = $lines[$i]
        if (-not $line) { continue }
        if (-not $line.Contains('"name":"ExitPlanMode"')) { continue }
        if (-not $line.Contains('"type":"tool_use"')) { continue }
        $m = [regex]::Match($line, '"type":"tool_use","id":"([^"]+)","name":"ExitPlanMode"')
        if ($m.Success) {
            $planIdx    = $i
            $planToolId = $m.Groups[1].Value
            break
        }
    }
    if ($planIdx -lt 0) { return $null }

    # Look forward for a tool_result referencing $planToolId. Any such match
    # means the plan was resolved (approved/rejected) -- not active.
    for ($j = $planIdx + 1; $j -lt $lines.Count; $j++) {
        $line = $lines[$j]
        if (-not $line) { continue }
        if ($line.Contains("`"tool_use_id`":`"$planToolId`"")) {
            return $null
        }
    }
    return $lines[$planIdx]
}

# Extract the markdown plan body from a tool_use ExitPlanMode line.
function Get-PlanModeMarkdown {
    param([string]$line)
    if (-not $line) { return $null }
    try {
        $obj = $line | ConvertFrom-Json -ErrorAction Stop
    } catch { return $null }
    if (-not $obj.message -or -not $obj.message.content) { return $null }
    foreach ($c in @($obj.message.content)) {
        if ($c.type -eq 'tool_use' -and $c.name -eq 'ExitPlanMode' -and $c.input -and $c.input.plan) {
            return [string]$c.input.plan
        }
    }
    return $null
}

# Return @{ kind = 'plan'; markdown = '...' } or $null.
# Modal detection: if the most-recent significant event in the transcript is an
# unresolved plan-mode preview, render that instead. /aside detection is
# text-marker-based and lives in the GetLastAssistantTurn scriptblock.
function Get-ClaudeActiveModalContent {
    param([System.IO.FileInfo]$file)

    $lines = Read-ClaudeJsonlTail -file $file
    if (-not $lines -or $lines.Count -eq 0) { return $null }

    # Plan mode -- only consider it active when no tool_result has resolved
    # it yet. This is the strongest "modal" signal.
    $planLine = Get-ActivePlanModeLine -lines $lines
    if ($planLine) {
        $planMd = Get-PlanModeMarkdown -line $planLine
        if ($planMd) {
            $header  = "## Plan mode active`r`n`r`n> Awaiting your approval`r`n`r`n"
            return @{ kind = 'plan'; markdown = $header + $planMd }
        }
    }

    return $null
}

function Normalize-ClaudeTitle {
    param([string]$t)
    if (-not $t) { return '' }
    # Strip leading decoration chars (e.g. "* ", emoji, whitespace) and lowercase.
    return (($t -replace '^[\W_]+', '').Trim().ToLower())
}

# Parse a --resume <UUID> argument from a claude.exe command line. The UUID
# is the canonical session identifier set by Claude itself and remains
# reliable when WT tab title and aiTitle diverge (e.g. after branching, or
# when Claude sets tab titles from a separate signal like project name).
function Get-ClaudeResumeUuid {
    param([string]$cmd)
    if (-not $cmd) { return $null }
    $m = [regex]::Match($cmd, '(?i)--resume\s+([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})')
    if ($m.Success) { return $m.Groups[1].Value.ToLower() }
    return $null
}

# Walk the fork chain from $baseJsonl down to the most recently-written
# descendant. Branching in Claude Code creates a new jsonl whose first line
# carries {"forkedFrom":{"sessionId":"<parent>",...}} and a fresh sessionId.
# The original claude.exe process still has --resume <parent> in its cmdline,
# so UUID-match correctly identifies the chat but stops at the pre-branch
# transcript. This walks the chain forward: at each node pick the freshest
# child whose forkedFrom points back at the current sessionId, recurse until
# no more children exist.
function Resolve-ClaudeForkLeaf {
    param([System.IO.FileInfo]$baseJsonl, [string]$projectDir)
    $siblings = Get-ChildItem -Path $projectDir -Filter '*.jsonl' -File `
        -ErrorAction SilentlyContinue
    if (-not $siblings -or $siblings.Count -le 1) { return $baseJsonl }

    # Build (parent sessionId) -> List[child FileInfo] by reading first line
    # of each sibling. Cheap: one line per file.
    $childMap = @{}
    foreach ($s in $siblings) {
        try {
            $first = Get-Content -LiteralPath $s.FullName -TotalCount 1 -ErrorAction Stop
            if (-not $first) { continue }
            $obj = $first | ConvertFrom-Json -ErrorAction Stop
            if ($obj.forkedFrom -and $obj.forkedFrom.sessionId) {
                $parent = [string]$obj.forkedFrom.sessionId
                if (-not $childMap.ContainsKey($parent)) {
                    $childMap[$parent] = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
                }
                [void]$childMap[$parent].Add($s)
            }
        } catch { }
    }
    if ($childMap.Count -eq 0) { return $baseJsonl }

    # Walk down from base. At each step, follow the freshest child by mtime.
    # Loop guard via visited set in case the on-disk graph contains a cycle.
    $current = $baseJsonl
    $visited = @{}
    while ($true) {
        $sid = [System.IO.Path]::GetFileNameWithoutExtension($current.Name)
        if ($visited.ContainsKey($sid)) { break }
        $visited[$sid] = $true
        if (-not $childMap.ContainsKey($sid)) { break }
        $children = $childMap[$sid]
        if (-not $children -or $children.Count -eq 0) { break }
        $next = $children | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $next) { break }
        # Only descend if the child has been written to MORE recently than
        # the current node. Otherwise the user has /resume'd back into the
        # parent and the child branch is now stale -- stop here.
        if ($next.LastWriteTime -le $current.LastWriteTime) {
            Log "  Fork-chain: stop at $sid (newest child $($next.BaseName) mtime=$($next.LastWriteTime) <= current mtime=$($current.LastWriteTime))"
            break
        }
        Log "  Fork-chain: $sid -> $($next.BaseName) (mtime=$($next.LastWriteTime))"
        $current = $next
    }
    return $current
}

# Best-effort: which claude.exe owns $file (the resolved session). Used only to
# drive stream mode's "live" indicator (green while the chat's process runs, gray
# once it exits). Returns 0 when it cannot be determined confidently -- callers
# treat 0 as "unknown, assume alive" so the indicator never falsely reports a
# live chat as closed.
#
# CAUTION: $candidates is the descendant tree of the whole FOREGROUND WINDOWS
# TERMINAL WINDOW, not just the focused tab -- WT is single-process, so this spans
# EVERY tab in that window. And $file may have been resolved to an orphan claude
# that is not in $candidates at all (global title / segment match). So a bare
# "one candidate -> that's the owner" shortcut can attribute a DIFFERENT tab's
# claude.exe to $file. We therefore require a POSITIVE tie to $file:
#   1. a candidate whose cmdline --resume'd $file's UUID (exact), else
#   2. exactly one candidate whose cwd maps to $file's own project dir.
# Anything ambiguous (none / several) -> 0. Residual: two chats in the SAME
# project dir where the focused one is an orphan can still mis-pick between them,
# but that no longer crosses projects, and the worst case is a wrong dot, not a
# crash. Runs only in show.ps1's process ([LatexPopup.Native] lives there).
function Resolve-ClaudeOwnerPid {
    param([System.IO.FileInfo]$file, $candidates, [string]$projectsRoot)
    if (-not $file -or -not $candidates) { return 0 }
    $claude = @()
    foreach ($c in $candidates) {
        $name = if ($c.Name) { $c.Name.ToLower() } else { '' }
        $cmd  = if ($c.CommandLine) { $c.CommandLine } else { '' }
        if (($name -eq 'claude.exe') -or (($name -eq 'node.exe') -and ($cmd -match '(?i)\bclaude\b'))) {
            $claude += $c
        }
    }
    if ($claude.Count -eq 0) { return 0 }

    # 1. Strongest tie: a candidate that explicitly --resume'd THIS session's UUID.
    $uuid = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
    foreach ($c in $claude) {
        $cmd = if ($c.CommandLine) { $c.CommandLine } else { '' }
        if ($cmd -match ('(?i)--resume\s+' + [regex]::Escape($uuid))) { return [int]$c.ProcessId }
    }

    # 2. Else a candidate is the owner only if its cwd maps to $file's project dir.
    #    Require a UNIQUE match so a second same-dir chat can't be mis-picked.
    $fileDir = Split-Path -Parent $file.FullName
    $matched = @()
    foreach ($c in $claude) {
        $cwd = $null
        try { $cwd = [LatexPopup.Native]::GetProcessCwd([int]$c.ProcessId) } catch { }
        if (-not $cwd) { continue }
        $pd = Resolve-ClaudeProjectDirForCwd -cwd $cwd -projectsRoot $projectsRoot
        if ($pd -and [string]::Equals($pd, $fileDir, [System.StringComparison]::OrdinalIgnoreCase)) {
            $matched += [int]$c.ProcessId
        }
    }
    if ($matched.Count -eq 1) { return $matched[0] }
    return 0
}

function Find-ClaudeSessionByTitle {
    param([string]$targetTitle, $projectDirs)
    $norm = Normalize-ClaudeTitle $targetTitle
    if (-not $norm) { return $null }
    Log "Title-match target: '$targetTitle' (normalized='$norm')"
    foreach ($pd in $projectDirs) {
        $jsonls = Get-ChildItem -Path $pd -Filter '*.jsonl' -File `
            -ErrorAction SilentlyContinue
        foreach ($j in $jsonls) {
            $title = Get-ClaudeAiTitle $j
            if (-not $title) { continue }
            $jNorm = Normalize-ClaudeTitle $title
            Log "  '$($j.Name)' aiTitle='$title' (norm='$jNorm')"
            if ($jNorm -eq $norm) {
                Log "  MATCH"
                return $j
            }
        }
    }
    Log "Title-match: no aiTitle matched"
    return $null
}

# ---------- Adapter scriptblocks ----------

$claudeMatch = {
    param($candidates)
    foreach ($c in $candidates) {
        $name = if ($c.Name) { $c.Name.ToLower() } else { '' }
        $cmd  = if ($c.CommandLine) { $c.CommandLine } else { '' }
        if ($name -eq 'claude.exe') { return $true }
        # Word-boundary match so paths like C:\Users\claude\... or scripts
        # named preclaude.js don't false-positive. Mirror the codex adapter.
        if (($name -eq 'node.exe') -and ($cmd -match '(?i)\bclaude\b')) { return $true }
    }
    return $false
}

$claudeFindFocused = {
    param($candidates, $foregroundTitle, $wtTabName, $wtOtherTabs)

    $projectsRoot = $script:ClaudeProjectsRoot

    # Filter candidates down to Claude-specific ones (the Match block already
    # confirmed at least one exists, but the candidate list is shared across
    # adapters so we re-filter here).
    $claudeCandidates = @()
    foreach ($c in $candidates) {
        $name = if ($c.Name) { $c.Name.ToLower() } else { '' }
        $cmd  = if ($c.CommandLine) { $c.CommandLine } else { '' }
        $isClaude = ($name -eq 'claude.exe') -or
                    (($name -eq 'node.exe') -and ($cmd -match '(?i)\bclaude\b'))
        if ($isClaude) { $claudeCandidates += $c }
    }
    # Normally this adapter is dispatched only after the descendant walk found a
    # claude candidate, so $claudeCandidates is non-empty here. show.ps1's
    # empty-tree recovery, however, calls us with NO descendants on purpose so
    # the global claude.exe enumeration + title match below can resolve an
    # orphan / focus-mode chat from the window title alone. Keep going in that
    # case; only bail when there is also no title to match against.
    $haveTitle = [bool]$foregroundTitle -or [bool]$wtTabName
    if (($claudeCandidates.Count -eq 0) -and (-not $haveTitle)) { return $null }

    # Collect unique project dirs from candidate CWDs. Cache per-candidate
    # context (cwd, project dir, --resume UUID) so the UUID-match pass below
    # doesn't have to re-read PEBs.
    $projectDirs = [System.Collections.Generic.List[string]]::new()
    $candidateCtx = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($c in $claudeCandidates) {
        $cwd = $null
        try { $cwd = [LatexPopup.Native]::GetProcessCwd([int]$c.ProcessId) } catch { Log "  PEB read pid=$($c.ProcessId) threw: $_" }
        Log "  pid=$($c.ProcessId)  CWD='$cwd'"
        if (-not $cwd) { continue }
        $pd = Resolve-ClaudeProjectDirForCwd -cwd $cwd -projectsRoot $projectsRoot
        if (-not $pd) { continue }
        if (-not $projectDirs.Contains($pd)) { [void]$projectDirs.Add($pd) }
        $uuid = Get-ClaudeResumeUuid $c.CommandLine
        [void]$candidateCtx.Add(@{ Pid = $c.ProcessId; Cwd = $cwd; ProjectDir = $pd; Uuid = $uuid })
    }
    Log "Candidate project dirs: $($projectDirs.Count)"

    # Enumerate ALL claude.exe processes globally and resolve their cwds
    # to project dirs. The WT-descendant BFS misses orphaned claudes
    # (parent cmd.exe died, PID recycled) or claudes launched via
    # detaching mechanisms; those still belong to a focused tab whose UI
    # the user is looking at, so we want them as candidates. The
    # 'descendant' set stays as the primary, more-trusted list; the
    # 'global' superset is consulted only when the primary fails.
    $globalProjectDirs = [System.Collections.Generic.List[string]]::new()
    foreach ($pd in $projectDirs) { [void]$globalProjectDirs.Add($pd) }
    try {
        $globalClaudes = Get-CimInstance Win32_Process -Filter "Name='claude.exe'" `
            -Property ProcessId, ParentProcessId, Name -ErrorAction Stop
        if ($globalClaudes) {
            $candidatePids = @{}
            foreach ($cc in $claudeCandidates) { $candidatePids[[int]$cc.ProcessId] = $true }
            $orphanCount = 0
            foreach ($g in $globalClaudes) {
                $gPid = [int]$g.ProcessId
                if ($candidatePids.ContainsKey($gPid)) { continue }
                $gCwd = $null
                try { $gCwd = [LatexPopup.Native]::GetProcessCwd($gPid) } catch { }
                Log "  global-only claude pid=$gPid ppid=$($g.ParentProcessId) cwd='$gCwd' (NOT in WT descendant tree)"
                $orphanCount++
                if ($gCwd) {
                    $gPd = Resolve-ClaudeProjectDirForCwd -cwd $gCwd -projectsRoot $projectsRoot
                    if ($gPd -and (-not $globalProjectDirs.Contains($gPd))) {
                        [void]$globalProjectDirs.Add($gPd)
                    }
                }
            }
            if ($orphanCount -eq 0) {
                Log "  global claude.exe count matches descendant tree (no orphans)"
            } else {
                Log "  $orphanCount claude.exe NOT in WT descendant tree; total project dirs (descendant + orphan): $($globalProjectDirs.Count)"
            }
        }
    } catch { Log "  Global claude.exe enumeration failed: $_" }

    # Build a per-jsonl exclusion set from non-selected WT tab names (both
    # in the focused window and in any other WT windows). WT multiplexes
    # all windows under one WindowsTerminal.exe process so the process-tree
    # walk above pulls in claude.exe descendants from every tab at once;
    # any jsonl whose ai-title equals the title of a non-selected tab
    # almost certainly belongs to that other tab and should be skipped by
    # the newest-jsonl fallback below. The title-match step still runs
    # without exclusion -- an exact ai-title match against the foreground
    # title is a stronger signal than any tab-scope heuristic.
    $excludedJsonls = @{}
    if ($wtOtherTabs -and $wtOtherTabs.Count -gt 0 -and $projectDirs.Count -gt 0) {
        $otherNorm = @{}
        foreach ($t in $wtOtherTabs) {
            $n = Normalize-ClaudeTitle $t
            if ($n) { $otherNorm[$n] = $true }
        }
        if ($otherNorm.Count -gt 0) {
            foreach ($pd in $projectDirs) {
                $jsonls = Get-ChildItem -Path $pd -Filter '*.jsonl' -File `
                    -ErrorAction SilentlyContinue
                foreach ($j in $jsonls) {
                    $aiT = Get-ClaudeAiTitle $j
                    if (-not $aiT) { continue }
                    $aiN = Normalize-ClaudeTitle $aiT
                    if ($otherNorm.ContainsKey($aiN)) {
                        $excludedJsonls[$j.FullName] = $true
                    }
                }
            }
            Log "Tab-scope exclusion: $($excludedJsonls.Count) jsonl(s) match non-selected WT tab titles"
        }
    }

    # PRIMARY signal: exact match of the SELECTED-tab title against ai-title.
    # A positive match of the foreground title identifies the focused chat
    # directly and is stronger evidence than the UUID-match below. UUID-match
    # only proves a --resume session is "not one of the OTHER tabs" (a negative
    # filter via tab-scope exclusion); a background or split-pane claude whose
    # aiTitle matches NO open tab also survives that filter and, if it is the
    # lone survivor, gets mispicked. So the exact title match runs first;
    # UUID-match is the fallback for the title-vs-aiTitle divergence case (tab
    # title derived from project name) where this finds nothing. Fork-leaf is
    # applied so a branched chat still resolves to its freshest descendant; it
    # walks forward from whatever node the title matched (the chain root OR an
    # already-branched mid-chain child whose aiTitle carried over), so applying
    # it to a non-root match is safe -- the mtime guard stops at the leaf.
    # Pass 1 -- descendant-tree project dirs (more trusted).
    # Pass 2 -- the global superset (orphan claudes whose parent chain does
    #           not reach WT); only consulted when global adds dirs.
    $titleSources = @()
    if ($foregroundTitle) { $titleSources += $foregroundTitle }
    if ($wtTabName -and ($wtTabName -ne $foregroundTitle)) { $titleSources += $wtTabName }
    foreach ($t in $titleSources) {
        $match = Find-ClaudeSessionByTitle -targetTitle $t -projectDirs $projectDirs
        if ($match) {
            $mDir  = Split-Path -Parent $match.FullName
            $mLeaf = Resolve-ClaudeForkLeaf -baseJsonl $match -projectDir $mDir
            if ($mLeaf -and $mLeaf.FullName -ne $match.FullName) {
                Log "Title-match picked (fork leaf): $($mLeaf.FullName)"
                return $mLeaf
            }
            Log "Title-match picked: $($match.FullName)"
            return $match
        }
    }
    if ($globalProjectDirs.Count -gt $projectDirs.Count) {
        foreach ($t in $titleSources) {
            $match = Find-ClaudeSessionByTitle -targetTitle $t -projectDirs $globalProjectDirs
            if ($match) {
                $mDir  = Split-Path -Parent $match.FullName
                $mLeaf = Resolve-ClaudeForkLeaf -baseJsonl $match -projectDir $mDir
                if ($mLeaf -and $mLeaf.FullName -ne $match.FullName) {
                    Log "Title-match via global enum (orphan claude, fork leaf): $($mLeaf.FullName)"
                    return $mLeaf
                }
                Log "Title-match via global enum (orphan claude): $($match.FullName)"
                return $match
            }
        }
    }

    # UUID-from-cmdline match (fallback when the exact title match above finds
    # nothing -- i.e. the WT tab title diverges from the session aiTitle, e.g.
    # after branching or when Claude derives the tab title from project name).
    # Each candidate's --resume <UUID> arg is the canonical session identifier
    # set by Claude itself. Map UUIDs to their jsonl files in the corresponding
    # project dirs, drop any excluded by other-tab matching, and pick if exactly
    # one remains. Only consults the descendant tree -- orphan claudes (parent
    # chain broken) are still handled by the segment / mtime passes below.
    $uuidMatches = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    foreach ($ctx in $candidateCtx) {
        if (-not $ctx.Uuid) { continue }
        $jsonlPath = Join-Path $ctx.ProjectDir "$($ctx.Uuid).jsonl"
        if (-not (Test-Path -LiteralPath $jsonlPath)) {
            Log "  UUID-match skip (jsonl missing): pid=$($ctx.Pid) uuid=$($ctx.Uuid)"
            continue
        }
        if ($excludedJsonls.ContainsKey($jsonlPath)) {
            Log "  UUID-match skip (other-tab exclusion): pid=$($ctx.Pid) uuid=$($ctx.Uuid)"
            continue
        }
        $jsonl = Get-Item -LiteralPath $jsonlPath -ErrorAction SilentlyContinue
        if ($jsonl) {
            Log "  UUID-match candidate: pid=$($ctx.Pid) -> $($jsonl.Name)"
            [void]$uuidMatches.Add($jsonl)
        }
    }
    Log "UUID-match: $($uuidMatches.Count) candidate(s) from --resume args"
    if ($uuidMatches.Count -eq 1) {
        $picked  = $uuidMatches[0]
        $pickDir = Split-Path -Parent $picked.FullName
        $leaf    = Resolve-ClaudeForkLeaf -baseJsonl $picked -projectDir $pickDir
        if ($leaf -and $leaf.FullName -ne $picked.FullName) {
            Log "UUID-match picked (fork leaf): $($leaf.FullName)"
            return $leaf
        }
        Log "UUID-match picked: $($picked.FullName)"
        return $picked
    } elseif ($uuidMatches.Count -gt 1) {
        Log "UUID-match ambiguous (multiple --resume candidates remain after tab exclusion), falling through"
    }

    # Segment-match fallback: when the tab title was manually renamed to a
    # short label (e.g. "alpha" for a tab whose claude runs in
    # C:\proj\some-alpha), the title won't match any aiTitle but it often
    # matches a single path segment of one project dir name. We only
    # accept a UNIQUE match across all active project dirs; ambiguous
    # multi-match falls through to the refuse gate.
    $titleNormForSegment = $null
    if ($wtTabName) { $titleNormForSegment = Normalize-ClaudeTitle $wtTabName }
    if (-not $titleNormForSegment -and $foregroundTitle) {
        $titleNormForSegment = Normalize-ClaudeTitle $foregroundTitle
    }
    if ($titleNormForSegment) {
        $segmentMatches = [System.Collections.Generic.List[string]]::new()
        foreach ($pd in $globalProjectDirs) {
            $leaf = Split-Path $pd -Leaf
            $segments = ($leaf.ToLower() -split '-') | Where-Object { $_ }
            if ($segments -contains $titleNormForSegment) {
                [void]$segmentMatches.Add($pd)
            }
        }
        Log "Segment-match: title='$titleNormForSegment' matched $($segmentMatches.Count) of $($globalProjectDirs.Count) project dir(s)"
        if ($segmentMatches.Count -eq 1) {
            $picked = Find-ClaudeNewestJsonl -projectDir $segmentMatches[0]
            if ($picked) {
                Log "Segment-match picked: $($picked.FullName)"
                return $picked
            }
        } elseif ($segmentMatches.Count -gt 1) {
            Log "Segment-match ambiguous, not using"
        }
    }

    # Safety gate: refuse to guess when multiple distinct Claude project dirs
    # are running (descendant + orphan) and we have no reliable per-tab signal.
    # The mtime fallback would just be a guess across unrelated chats. Fires in
    # two situations:
    #   (a) Windows Terminal is foreground with a manually-renamed tab
    #       ($wtTabName set) -- the user deliberately broke the title-match
    #       channel by overriding the aiTitle.
    #   (b) The empty-tree recovery path (no descendant candidates -- e.g. focus
    #       mode hid the UIA tab strip AND the focused claude is an orphan whose
    #       parent chain never reached the WT window). Here $wtTabName is
    #       structurally null, but falling through would let show.ps1's
    #       global-newest pick whichever chat wrote last -- the exact bug this
    #       recovery path exists to prevent.
    # In both cases the right answer is "do not open a popup" rather than show
    # the wrong chat. The flag tells show.ps1's main to skip global-newest too.
    # (Single-chat recovery, globalProjectDirs.Count -eq 1, is left to fall
    # through: global-newest reliably resolves to the lone active chat.)
    $noDescendants = ($claudeCandidates.Count -eq 0)
    if (($wtTabName -or $noDescendants) -and $globalProjectDirs.Count -gt 1) {
        Log "Refusing fallback: $($globalProjectDirs.Count) candidate project dirs (descendant + orphan), no title/segment match (renamedTab=$([bool]$wtTabName) noDescendants=$noDescendants)"
        $script:adapterAborted = $true
        return $null
    }

    # Fallback: newest jsonl across candidate project dirs, excluding any
    # whose ai-title appeared as a tab in a different WT window.
    $best = $null
    $bestProj = $null
    foreach ($pd in $projectDirs) {
        $jsonls = Get-ChildItem -Path $pd -Filter '*.jsonl' -File `
            -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
        foreach ($j in $jsonls) {
            if ($excludedJsonls.ContainsKey($j.FullName)) {
                Log "  fallback skip (other-tab): $($j.Name) in $($pd | Split-Path -Leaf)"
                continue
            }
            if (-not $best -or $j.LastWriteTime -gt $best.LastWriteTime) {
                $best = $j
                $bestProj = $pd
            }
            # Newest non-excluded jsonl per project dir is enough for the
            # cross-project comparison; stop scanning older ones.
            break
        }
    }
    if ($best) { Log "Tree-walk fallback chose: $($best.FullName)" }
    return $best
}

$claudeGetLastAssistantTurn = {
    param([System.IO.FileInfo]$file)

    # Modal-first: plan-mode preview takes precedence over the latest assistant
    # turn. /aside is detected by text marker after the turn is extracted.
    try {
        $modal = Get-ClaudeActiveModalContent -file $file
    } catch {
        Log "Parser[claude]: modal detect threw: $_"
        $modal = $null
    }
    if ($modal -and $modal.markdown) {
        Log "Parser[claude]: modal active kind=$($modal.kind)  len=$($modal.markdown.Length)"
        return $modal.markdown
    }

    $size      = $file.Length
    if ($size -le 0) {
        Log "Parser[claude]: file=$($file.Name) is empty -- nothing to render"
        return ''
    }
    $chunkSize = [int][Math]::Min(500000, $size)
    # Minimum length for a candidate JSONL line. The shortest valid assistant
    # text line includes type/role/requestId envelope + text content; values
    # below this are partial / control / noise lines.
    $MIN_LINE_LEN = 80
    $stream = [System.IO.File]::Open($file.FullName, 'Open', 'Read', 'ReadWrite')
    try {
        if ($size -gt $chunkSize) {
            $stream.Seek(-$chunkSize, [System.IO.SeekOrigin]::End) | Out-Null
        }
        $buf = [byte[]]::new($chunkSize)
        [void]$stream.Read($buf, 0, $chunkSize)
        $text = [System.Text.Encoding]::UTF8.GetString($buf)
    } finally {
        $stream.Dispose()
    }

    $lines = $text.Split([char]"`n")
    if ($size -gt $chunkSize -and $lines.Count -gt 0) {
        $lines = $lines | Select-Object -Skip 1
    }
    Log "Parser[claude]: file=$($file.Name) size=$size  chunkSize=$chunkSize  lines=$($lines.Count)"

    $lastReqId = $null
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = $lines[$i]
        if ($line.Length -lt $MIN_LINE_LEN) { continue }
        if (-not $line.Contains('"role":"assistant"')) { continue }
        if (-not $line.Contains('"type":"text"')) { continue }
        $m = [regex]::Match($line, '"requestId":"([^"]+)"')
        if ($m.Success) {
            $lastReqId = $m.Groups[1].Value
            break
        }
    }
    if (-not $lastReqId) { Log "Parser[claude]: no last-assistant requestId found"; return '' }
    Log "Parser[claude]: last requestId=$lastReqId"

    $sb = [System.Text.StringBuilder]::new()
    foreach ($line in $lines) {
        if ($line.Length -lt $MIN_LINE_LEN) { continue }
        if (-not $line.Contains($lastReqId)) { continue }
        if (-not $line.Contains('"type":"text"')) { continue }
        if (-not $line.Contains('"role":"assistant"')) { continue }
        try {
            $obj = $line | ConvertFrom-Json -ErrorAction Stop
            if ($obj.message -and $obj.message.content) {
                foreach ($c in @($obj.message.content)) {
                    if ($c.type -eq 'text' -and $c.text) {
                        [void]$sb.Append($c.text)
                    }
                }
            }
        } catch { }
    }

    $turn = $sb.ToString()
    if (-not $turn) { return '' }

    # /btw and /aside detection -- look at the user message that PRECEDED this
    # assistant turn. /btw is a built-in Claude Code slash command; /aside is
    # a user-installed one. Neither gives the assistant response a recognizable
    # text prefix, so the only reliable signal is the user message that
    # triggered it.
    #
    # Scan backwards from the line that introduced the last requestId; the
    # first user message we hit is the prompt we're responding to.
    $lastUserText = $null
    $reachedReq   = $false
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = $lines[$i]
        if (-not $reachedReq) {
            if ($line.Contains($lastReqId)) { $reachedReq = $true }
            continue
        }
        if (-not $line.Contains('"type":"user"')) { continue }
        if (-not $line.Contains('"role":"user"')) { continue }
        try {
            $obj = $line | ConvertFrom-Json -ErrorAction Stop
            if ($obj.type -ne 'user' -or -not $obj.message) { continue }
            if ($obj.message.role -ne 'user') { continue }
            $content = $obj.message.content
            if ($content -is [string]) {
                $lastUserText = $content
            } elseif ($content) {
                foreach ($c in @($content)) {
                    if ($c.type -eq 'text' -and $c.text) {
                        $lastUserText = $c.text
                        break
                    }
                }
            }
            if ($lastUserText) { break }
        } catch { }
    }

    if ($lastUserText) {
        $trimmed = $lastUserText.TrimStart()
        if ($trimmed -match '^/(btw|aside)\b') {
            $cmd = $matches[1].ToLower()
            Log "Parser[claude]: /$cmd slash-command detected from user message"
            $tag    = if ($cmd -eq 'btw') { 'By the way' } else { 'Side question' }
            $header = "## /$cmd`r`n`r`n> $tag response`r`n`r`n"
            return $header + $turn
        }
    }

    return $turn
}

$script:Adapters += @(
    @{
        Name                 = 'claude-code'
        Description          = 'Anthropic Claude Code CLI (~/.claude/projects/*.jsonl)'
        Match                = $claudeMatch
        FindFocusedSession   = $claudeFindFocused
        GetLastAssistantTurn = $claudeGetLastAssistantTurn
    }
)
