from __future__ import annotations

import json
import os
import sqlite3
from pathlib import Path
from typing import Iterable
from urllib.parse import unquote

from proc import ProcessInfo, cli_name

from . import ChatSourceAdapter
from .common import mtime_or_zero, read_jsonl_tail


class AgyAdapter(ChatSourceAdapter):
    name = "agy"
    aliases = ("antigravity",)
    description = "Antigravity CLI (~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript_full.jsonl)"

    def find_focused_session(self, processes: Iterable[ProcessInfo]) -> Path | None:
        cwds = {
            _norm_path(info.cwd)
            for info in processes
            if cli_name(info) == "agy" and info.cwd
        }
        home = agy_home()
        if cwds:
            matches = _sessions_matching_cwds(home, cwds)
            if matches:
                return max(matches, key=mtime_or_zero)
        return self.newest_session()

    def newest_session(self) -> Path | None:
        brain = agy_home() / "brain"
        if not brain.is_dir():
            return None
        candidates: list[Path] = []
        for conv_dir in brain.iterdir():
            if not conv_dir.is_dir():
                continue
            path = _transcript_for(conv_dir)
            if path is not None:
                candidates.append(path)
        return max(candidates, key=mtime_or_zero) if candidates else None

    def get_last_assistant_turn(self, session_path: Path) -> str:
        fragments: list[str] = []
        for line in reversed(read_jsonl_tail(session_path)):
            if '"PLANNER_RESPONSE"' not in line and '"USER_INPUT"' not in line:
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            step_type = obj.get("type")
            if step_type == "USER_INPUT":
                if fragments:
                    break
                continue
            if step_type != "PLANNER_RESPONSE":
                continue
            content = obj.get("content")
            if isinstance(content, str) and content.strip():
                fragments.append(content)
        if not fragments:
            return ""
        fragments.reverse()
        return "\n\n".join(fragments)


def agy_home() -> Path:
    explicit = os.environ.get("TEXPOP_AGY_HOME") or os.environ.get("ANTIGRAVITY_HOME")
    if explicit:
        return Path(explicit).expanduser()
    return Path.home() / ".gemini" / "antigravity-cli"


def _transcript_for(conv_dir: Path) -> Path | None:
    logs_dir = conv_dir / ".system_generated" / "logs"
    full = logs_dir / "transcript_full.jsonl"
    if full.is_file():
        return full
    compact = logs_dir / "transcript.jsonl"
    if compact.is_file():
        return compact
    return None


def _norm_path(raw: str) -> str:
    s = raw.strip()
    if s.startswith("file://"):
        s = unquote(s[len("file://") :])
    return s.rstrip("/").lower()


def _sessions_matching_cwds(home: Path, cwds: set[str]) -> list[Path]:
    db_path = home / "conversation_summaries.db"
    if not db_path.is_file():
        return []
    out: list[Path] = []
    try:
        conn = sqlite3.connect(f"file:{db_path.as_posix()}?mode=ro", uri=True, timeout=0.5)
        try:
            rows = conn.execute(
                "SELECT conversation_id, workspace_uris FROM conversation_summaries "
                "WHERE parent_conversation_id = '' ORDER BY last_modified_time DESC LIMIT 200"
            ).fetchall()
        finally:
            conn.close()
    except sqlite3.Error:
        return []
    for conv_id, raw_uris in rows:
        try:
            uris = json.loads(raw_uris or "[]")
        except json.JSONDecodeError:
            continue
        if any(_norm_path(str(u)) in cwds for u in uris):
            path = _transcript_for(home / "brain" / str(conv_id))
            if path is not None:
                out.append(path)
    return out
