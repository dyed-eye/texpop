# adapters\agy.ps1 -- ChatSourceAdapter for Antigravity CLI (agy).
#
# Part of texpop (https://github.com/dyed-eye/texpop).
#
# Transcript layout (verified against live Windows Antigravity CLI):
#   $env:USERPROFILE\.gemini\antigravity-cli\
#     conversation_summaries.db                       -- SQLite index (title, workspace_uris, status, parent_conversation_id)
#     presence\<conversationId>.lock                  -- OS-locked 0-byte file held by active conversations
#     brain\<conversationId>\.system_generated\logs\
#       transcript_full.jsonl                         -- full untruncated transcript (preferred)
#       transcript.jsonl                              -- compact transcript (may truncate long content; fallback)
#
# Each line of transcript_full.jsonl is a JSON object:
#   User turn:
#     {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE",
#      "content":"<USER_REQUEST>\n...\n</USER_REQUEST>\n<ADDITIONAL_METADATA>..."}
#   Assistant turn:
#     {"step_index":92,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE",
#      "content":"<markdown prose>","thinking":"...","tool_calls":[...]}
#   Tool output:
#     {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"..."}
#
# Only PLANNER_RESPONSE lines with a non-empty string `content` carry visible
# assistant prose (tool-only steps have `thinking` + `tool_calls` and no `content`).
#
# Dot-sourced from show.ps1 AND stream.ps1; depends on:
#   - $script:Adapters : array, this file appends to it
#   - Log              : function defined in the host script
# References [LatexPopup.Native] only behind a runtime type check so it is safe
# to dot-source in stream.ps1 (where [TexpopStream.Native] is compiled instead).

# ---------- Shared-read file helpers ----------

function Read-AgyJsonlTailLines {
    param([System.IO.FileInfo]$file, [int]$maxBytes = 2097152)
    try {
        $fs = [System.IO.File]::Open($file.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $seeked = $false
        try {
            $size = $fs.Length
            if ($size -le 0) { return ,@() }
            $chunk = [int][Math]::Min($maxBytes, $size)
            if ($size -gt $chunk) {
                [void]$fs.Seek(-[int64]$chunk, [System.IO.SeekOrigin]::End)
                $seeked = $true
            }
            $buf = [byte[]]::new($chunk)
            $read = $fs.Read($buf, 0, $chunk)
            $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
        } finally { $fs.Dispose() }
        if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
        $arr = $text.Split([char]"`n")
        if ($seeked -and $arr.Count -gt 1) { $arr = $arr[1..($arr.Count - 1)] }
        return ,$arr
    } catch {
        Log "Read-AgyJsonlTailLines failed: $_"
        return ,@()
    }
}

# ---------- Paths & metadata discovery ----------

function Get-AgyHome {
    if ($env:TEXPOP_AGY_HOME)  { return $env:TEXPOP_AGY_HOME }
    if ($env:ANTIGRAVITY_HOME) { return $env:ANTIGRAVITY_HOME }
    return (Join-Path $env:USERPROFILE '.gemini\antigravity-cli')
}

function Normalize-AgyPath {
    param([string]$p)
    if (-not $p) { return '' }
    $s = $p.Trim()
    if ($s -match '^file:///([A-Za-z]:/.*)$') {
        $s = $Matches[1]
        try { $s = [uri]::UnescapeDataString($s) } catch { }
    } elseif ($s -match '^file://(.*)$') {
        $s = $Matches[1]
        try { $s = [uri]::UnescapeDataString($s) } catch { }
    }
    $s = $s.Replace('/', '\').TrimEnd('\').ToLower()
    return $s
}

function Normalize-AgyTitle {
    param([string]$t)
    if (-not $t) { return '' }
    # Strip leading spinner/status glyphs (e.g. Braille/emoji/symbols) and
    # optional "<state> <middot> " prefix, plus trailing ellipsis from 40-char truncation.
    $s = ($t -replace '^[\s\W]+', '').Trim()
    $s = ($s -replace '(?i)^(working|running|input|done|error)\s*[\u00B7|\-]\s*', '').Trim()
    $s = ($s -replace '[\u2026]+$', '').Trim()
    $s = ($s -replace '\s+', ' ').ToLower()
    return $s
}

function Test-AgyPresenceLocked {
    param([string]$agyHome, [string]$convId)
    if (-not $agyHome -or -not $convId) { return $false }
    $lockPath = Join-Path $agyHome ("presence\$convId.lock")
    if (-not (Test-Path -LiteralPath $lockPath -PathType Leaf)) { return $false }
    try {
        # Request exclusive read without writing; if agy holds a lock on the
        # file, Open throws IOException immediately.
        $fs = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        $fs.Dispose()
        return $false
    } catch [System.IO.IOException] {
        return $true
    } catch {
        return $false
    }
}

function Get-AgyTranscriptFile {
    param([string]$agyHome, [string]$convId)
    $logsDir = Join-Path $agyHome ("brain\$convId\.system_generated\logs")
    $full = Join-Path $logsDir 'transcript_full.jsonl'
    if (Test-Path -LiteralPath $full -PathType Leaf) {
        try { return (Get-Item -LiteralPath $full -ErrorAction Stop) } catch { }
    }
    $compact = Join-Path $logsDir 'transcript.jsonl'
    if (Test-Path -LiteralPath $compact -PathType Leaf) {
        try { return (Get-Item -LiteralPath $compact -ErrorAction Stop) } catch { }
    }
    return $null
}

# Read conversation metadata from conversation_summaries.db via Python's stdlib
# sqlite3 (read-only URI mode, WAL-safe). Returns $null if Python/DB unavailable.
function Read-AgySummariesFromDb {
    param([string]$dbPath)
    if (-not (Test-Path -LiteralPath $dbPath -PathType Leaf)) { return $null }
    $pyExe = $null
    foreach ($cand in @('py', 'python', 'python3')) {
        $cmd = Get-Command $cand -ErrorAction SilentlyContinue
        if ($cmd) { $pyExe = $cmd.Source; break }
    }
    if (-not $pyExe) { return $null }

    $code = @'
import json, sqlite3, sys
db = sys.argv[1]
c = sqlite3.connect("file:" + db.replace("\\", "/") + "?mode=ro", uri=True, timeout=0.5)
rows = c.execute(
    "SELECT conversation_id, title, workspace_uris, status, last_modified_time, last_user_input_time "
    "FROM conversation_summaries WHERE parent_conversation_id = '' "
    "ORDER BY last_modified_time DESC LIMIT 200"
).fetchall()
out = [
    {"id": r[0], "title": r[1] or "", "workspaces": r[2] or "[]",
     "status": r[3] or "", "mtime": r[4] or "", "userTime": r[5] or ""}
    for r in rows
]
print(json.dumps(out))
'@
    try {
        $raw = $code | & $pyExe - $dbPath 2>$null
        if (-not $raw) { return $null }
        $joined = ($raw -join "`n").Trim()
        if (-not $joined.StartsWith('[')) { return $null }
        $parsed = $joined | ConvertFrom-Json -ErrorAction Stop
        return ,@($parsed)
    } catch {
        Log "Agy: sqlite metadata read failed: $_"
        return $null
    }
}

# Enumerate top-level agy conversations -> array of PSCustomObjects:
#   @{ id; title; workspaces(string[]); status; isLive; jsonl(FileInfo); mtime(DateTime) }
function Get-AgyConversations {
    param([string]$agyHome)
    $out = [System.Collections.Generic.List[object]]::new()
    if (-not $agyHome -or -not (Test-Path -LiteralPath $agyHome)) { return ,$out.ToArray() }

    $dbPath = Join-Path $agyHome 'conversation_summaries.db'
    $rows = Read-AgySummariesFromDb -dbPath $dbPath
    if ($null -ne $rows -and $rows.Count -gt 0) {
        foreach ($r in $rows) {
            $cid = [string]$r.id
            if (-not $cid) { continue }
            $fi = Get-AgyTranscriptFile -agyHome $agyHome -convId $cid
            if (-not $fi) { continue }
            $wsList = [System.Collections.Generic.List[string]]::new()
            if ($r.workspaces) {
                try {
                    $wArr = $r.workspaces | ConvertFrom-Json -ErrorAction Stop
                    foreach ($w in @($wArr)) {
                        $nw = Normalize-AgyPath ([string]$w)
                        if ($nw) { [void]$wsList.Add($nw) }
                    }
                } catch { }
            }
            $isLive = Test-AgyPresenceLocked -agyHome $agyHome -convId $cid
            [void]$out.Add([pscustomobject]@{
                id         = $cid
                title      = [string]$r.title
                workspaces = $wsList.ToArray()
                status     = [string]$r.status
                isLive     = $isLive
                jsonl      = $fi
                mtime      = $fi.LastWriteTimeUtc
            })
        }
        return ,$out.ToArray()
    }

    # Fallback when Python/DB is unavailable: scan brain/<id>/.system_generated/logs directly.
    $brainDir = Join-Path $agyHome 'brain'
    if (-not (Test-Path -LiteralPath $brainDir)) { return ,$out.ToArray() }
    $dirs = Get-ChildItem -LiteralPath $brainDir -Directory -ErrorAction SilentlyContinue
    foreach ($d in $dirs) {
        $fi = Get-AgyTranscriptFile -agyHome $agyHome -convId $d.Name
        if (-not $fi) { continue }
        $isLive = Test-AgyPresenceLocked -agyHome $agyHome -convId $d.Name
        [void]$out.Add([pscustomobject]@{
            id         = $d.Name
            title      = ''
            workspaces = @()
            status     = ''
            isLive     = $isLive
            jsonl      = $fi
            mtime      = $fi.LastWriteTimeUtc
        })
    }
    return ,$out.ToArray()
}

# ---------- Transcript content extraction ----------

function Get-AgyUserText {
    param([string]$raw)
    if (-not $raw) { return '' }
    $m = [regex]::Match($raw, '<USER_REQUEST>\s*([\s\S]*?)\s*</USER_REQUEST>')
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    # Strip system metadata blocks if no <USER_REQUEST> wrapper is present.
    $clean = [regex]::Replace($raw, '<ADDITIONAL_METADATA>[\s\S]*?</ADDITIONAL_METADATA>', '')
    $clean = [regex]::Replace($clean, '<USER_SETTINGS_CHANGE>[\s\S]*?</USER_SETTINGS_CHANGE>', '')
    return $clean.Trim()
}

# Ordered conversation messages for stream navigation:
#   @( @{ role='user'|'assistant'; markdown='...' }, ... )
function Get-AgyMessages {
    param([System.IO.FileInfo]$file)
    $out = [System.Collections.Generic.List[object]]::new()
    $lines = Read-AgyJsonlTailLines -file $file -maxBytes (2 * 1024 * 1024)
    if (-not $lines -or $lines.Count -eq 0) { return $out.ToArray() }
    foreach ($line in $lines) {
        if (-not $line -or $line.Length -lt 20) { continue }
        $isUser = $line.Contains('"type":"USER_INPUT"')
        $isAsst = $line.Contains('"type":"PLANNER_RESPONSE"')
        if (-not $isUser -and -not $isAsst) { continue }
        $obj = $null
        try { $obj = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($isUser) {
            if ($obj.type -ne 'USER_INPUT') { continue }
            if (-not $obj.content) { continue }
            $txt = Get-AgyUserText ([string]$obj.content)
            if ($txt) { [void]$out.Add(@{ role = 'user'; markdown = $txt }) }
        } else {
            if ($obj.type -ne 'PLANNER_RESPONSE') { continue }
            if (-not ($obj.content -is [string])) { continue }
            $txt = $obj.content
            if ($txt -and $txt.Trim()) { [void]$out.Add(@{ role = 'assistant'; markdown = $txt }) }
        }
    }
    return $out.ToArray()
}

# ---------- Multi-tab disambiguation helpers ----------

function Select-AgyBestCandidate {
    param($list)
    if (-not $list -or $list.Count -eq 0) { return $null }
    if ($list.Count -eq 1) { return $list[0] }
    # Prefer live presence lock, then actively running status, then newest transcript mtime.
    return ($list | Sort-Object `
        @{ Expression = { if ($_.isLive) { 1 } else { 0 } } }, `
        @{ Expression = { if ($_.status -eq 'CASCADE_RUN_STATUS_RUNNING') { 1 } else { 0 } } }, `
        @{ Expression = { $_.mtime } } -Descending | Select-Object -First 1)
}

function Find-AgyByTitle {
    param($convs, [string]$wtTabName, [string]$foregroundTitle)
    $rawTitles = @()
    if ($wtTabName)       { $rawTitles += $wtTabName }
    if ($foregroundTitle) { $rawTitles += $foregroundTitle }
    if ($rawTitles.Count -eq 0) { return $null }

    $normTitles = @()
    foreach ($rt in $rawTitles) {
        $nt = Normalize-AgyTitle $rt
        if ($nt.Length -ge 3) { $normTitles += $nt }
    }
    if ($normTitles.Count -eq 0) { return $null }

    # Exact normalized title match first
    $exact = @()
    foreach ($c in $convs) {
        if (-not $c.title) { continue }
        $ct = Normalize-AgyTitle $c.title
        if ($ct.Length -lt 3) { continue }
        if ($normTitles -contains $ct) { $exact += $c }
    }
    if ($exact.Count -gt 0) { return (Select-AgyBestCandidate $exact) }

    # Substring match (when tab title wraps the conversation title, e.g. "agy - Adapt For AGY")
    $sub = @()
    foreach ($c in $convs) {
        if (-not $c.title) { continue }
        $ct = Normalize-AgyTitle $c.title
        if ($ct.Length -lt 4) { continue }
        foreach ($nt in $normTitles) {
            if ($nt.Contains($ct) -or $ct.Contains($nt)) {
                $sub += $c
                break
            }
        }
    }
    if ($sub.Count -gt 0) { return (Select-AgyBestCandidate $sub) }
    return $null
}

function Resolve-AgyOwnerPid {
    param([System.IO.FileInfo]$file, $candidates)
    $agyCands = @()
    foreach ($c in @($candidates)) {
        $name = if ($c.Name) { $c.Name.ToLower() } else { '' }
        if ($name -eq 'agy.exe' -or $name -eq 'antigravity.exe' -or $name -eq 'antigravity-cli.exe') {
            $agyCands += $c
        }
    }
    if ($agyCands.Count -eq 1) { return [int]$agyCands[0].ProcessId }
    if ($agyCands.Count -gt 1 -and ('LatexPopup.Native' -as [type])) {
        # Match against the chosen conversation's workspace CWD if available.
        $agyHome = Get-AgyHome
        $convs = Get-AgyConversations -agyHome $agyHome
        $picked = $convs | Where-Object { $_.jsonl.FullName -ieq $file.FullName } | Select-Object -First 1
        if ($picked -and $picked.workspaces -and $picked.workspaces.Count -gt 0) {
            $hits = @()
            foreach ($ac in $agyCands) {
                $cwd = ''
                try { $cwd = Normalize-AgyPath ([LatexPopup.Native]::GetProcessCwd([int]$ac.ProcessId)) } catch { }
                if ($cwd -and ($picked.workspaces -contains $cwd)) { $hits += $ac }
            }
            if ($hits.Count -eq 1) { return [int]$hits[0].ProcessId }
        }
    }
    return 0
}

# ---------- Adapter scriptblocks ----------

$agyMatch = {
    param($candidates)
    foreach ($c in $candidates) {
        $name = if ($c.Name) { $c.Name.ToLower() } else { '' }
        if ($name -eq 'agy.exe' -or $name -eq 'antigravity.exe' -or $name -eq 'antigravity-cli.exe') {
            return $true
        }
    }
    return $false
}

# Confident ownership of the focused tab when mixed with Claude/Kiro tabs in one WT window.
$agyClaimsFocused = {
    param($candidates, $foregroundTitle, $wtTabName, $wtOtherTabs)
    $hasAgy = & $agyMatch $candidates
    if (-not $hasAgy) { return $false }

    # If the selected tab / window title explicitly names agy or Antigravity, claim it.
    foreach ($t in @($wtTabName, $foregroundTitle)) {
        if (-not $t) { continue }
        if ($t -match '(?i)\b(agy|antigravity)\b') { return $true }
    }

    # If the selected tab / window title matches a known agy conversation title, claim it.
    $agyHome = Get-AgyHome
    $convs = Get-AgyConversations -agyHome $agyHome
    if ($convs -and $convs.Count -gt 0) {
        $byTitle = Find-AgyByTitle -convs $convs -wtTabName $wtTabName -foregroundTitle $foregroundTitle
        if ($byTitle) { return $true }
    }
    return $false
}

$agyFindFocused = {
    param($candidates, $foregroundTitle, $wtTabName, $wtOtherTabs)

    $agyHome = Get-AgyHome
    Log "Agy home: $agyHome"
    if (-not (Test-Path -LiteralPath $agyHome)) {
        Log "Agy adapter: home does not exist; skipping"
        return $null
    }

    $convs = Get-AgyConversations -agyHome $agyHome
    if (-not $convs -or $convs.Count -eq 0) {
        Log "Agy adapter: no conversations with transcripts found under $agyHome"
        return $null
    }
    $liveCount = @($convs | Where-Object { $_.isLive }).Count
    Log "Agy: $($convs.Count) conversation(s), $liveCount live lock(s)"

    # 1. Title match against selected WT tab / foreground window title.
    $byTitle = Find-AgyByTitle -convs $convs -wtTabName $wtTabName -foregroundTitle $foregroundTitle
    if ($byTitle) {
        Log "Agy: title match '$($byTitle.title)' -> $($byTitle.jsonl.FullName)"
        return $byTitle.jsonl
    }

    # 2. PEB CWD match from focused tree's agy.exe candidates -> workspace_uris.
    $agyCands = @()
    foreach ($c in @($candidates)) {
        $name = if ($c.Name) { $c.Name.ToLower() } else { '' }
        if ($name -eq 'agy.exe' -or $name -eq 'antigravity.exe' -or $name -eq 'antigravity-cli.exe') {
            $agyCands += $c
        }
    }
    Log "Agy candidates in tree: $($agyCands.Count)"

    $cwds = [System.Collections.Generic.List[string]]::new()
    if ($agyCands.Count -gt 0 -and ('LatexPopup.Native' -as [type])) {
        foreach ($ac in $agyCands) {
            $cwd = ''
            try { $cwd = Normalize-AgyPath ([LatexPopup.Native]::GetProcessCwd([int]$ac.ProcessId)) } catch { }
            if ($cwd) {
                Log "  agy pid=$($ac.ProcessId) cwd='$cwd'"
                if (-not $cwds.Contains($cwd)) { [void]$cwds.Add($cwd) }
            }
        }
    }

    if ($cwds.Count -gt 0) {
        $wsMatches = @()
        foreach ($conv in $convs) {
            foreach ($w in @($conv.workspaces)) {
                if ($cwds.Contains($w)) { $wsMatches += $conv; break }
            }
        }
        Log "Agy: workspace CWD matches: $($wsMatches.Count)"
        if ($wsMatches.Count -gt 0) {
            # Exclude conversations whose titles belong to non-selected WT tabs.
            if ($wtOtherTabs -and $wtOtherTabs.Count -gt 0 -and $wsMatches.Count -gt 1) {
                $otherNorm = @($wtOtherTabs | ForEach-Object { Normalize-AgyTitle $_ } | Where-Object { $_.Length -ge 3 })
                $filtered = @($wsMatches | Where-Object {
                    $ct = Normalize-AgyTitle $_.title
                    (-not $ct) -or ($otherNorm -notcontains $ct)
                })
                if ($filtered.Count -gt 0) { $wsMatches = $filtered }
            }
            $pick = Select-AgyBestCandidate $wsMatches
            if ($pick) {
                Log "Agy: CWD match -> $($pick.id) ('$($pick.title)') $($pick.jsonl.FullName)"
                return $pick.jsonl
            }
        }
    }

    # 3. Tab title matches a unique conversation's workspace folder leaf.
    $leafTitles = @()
    foreach ($t in @($wtTabName, $foregroundTitle)) {
        if ($t) {
            $b = Normalize-AgyTitle ($t -replace '\s*\(\d+\)\s*$', '')
            if ($b) { $leafTitles += $b }
        }
    }
    if ($leafTitles.Count -gt 0) {
        $leafHits = @()
        foreach ($conv in $convs) {
            foreach ($w in @($conv.workspaces)) {
                $leaf = ''
                try { $leaf = (Split-Path -Leaf $w).ToLower() } catch { }
                if ($leaf -and ($leafTitles -contains $leaf)) { $leafHits += $conv; break }
            }
        }
        if ($leafHits.Count -gt 0) {
            $pick = Select-AgyBestCandidate $leafHits
            if ($pick) {
                Log "Agy: workspace leaf match -> $($pick.id) ('$($pick.title)')"
                return $pick.jsonl
            }
        }
    }

    # 4. Fallback: live presence lock recency, then overall newest transcript.
    $pick = Select-AgyBestCandidate $convs
    if ($pick) {
        Log "Agy: fallback recency -> $($pick.id) ('$($pick.title)') live=$($pick.isLive)"
        return $pick.jsonl
    }
    return $null
}

$agyGetLastAssistantTurn = {
    param([System.IO.FileInfo]$file)

    $lines = Read-AgyJsonlTailLines -file $file -maxBytes (2 * 1024 * 1024)
    if (-not $lines -or $lines.Count -eq 0) { Log "Parser[agy]: no lines"; return '' }
    Log "Parser[agy]: file=$($file.Name) size=$($file.Length) lines=$($lines.Count)"

    # Walk backward: collect PLANNER_RESPONSE prose until the USER_INPUT that
    # started this turn. A trailing USER_INPUT with no reply yet is skipped so
    # we still display the previous completed answer while agy is thinking.
    $frags = [System.Collections.Generic.List[string]]::new()
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = $lines[$i]
        if (-not $line -or $line.Length -lt 20) { continue }
        $isUser = $line.Contains('"type":"USER_INPUT"')
        $isAsst = $line.Contains('"type":"PLANNER_RESPONSE"')
        if (-not $isUser -and -not $isAsst) { continue }
        if ($isUser) {
            if ($frags.Count -gt 0) { break }
            else { continue }
        }
        $obj = $null
        try { $obj = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($obj.type -ne 'PLANNER_RESPONSE') { continue }
        if ($obj.content -is [string] -and $obj.content.Trim()) {
            [void]$frags.Add($obj.content)
        }
    }
    if ($frags.Count -eq 0) { Log "Parser[agy]: no assistant turn found"; return '' }

    $arr = $frags.ToArray()
    [array]::Reverse($arr)
    $result = ($arr -join "`n`n")
    Log "Parser[agy]: matched assistant turn (length $($result.Length))"
    return $result
}

$script:Adapters += @(
    @{
        Name                 = 'agy'
        Description          = 'Antigravity CLI (~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript_full.jsonl)'
        Match                = $agyMatch
        ClaimsFocusedTab     = $agyClaimsFocused
        FindFocusedSession   = $agyFindFocused
        GetLastAssistantTurn = $agyGetLastAssistantTurn
    }
)
