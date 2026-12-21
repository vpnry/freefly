"""Daily Markdown conversation log (`YYYY-MM-DD.md`), local-only.

One file per calendar day under `~/Documents/Freefall/Transcripts/` by default,
with a `## Session` heading for each session that produces at least one message.
Logs recognized user speech (Live/Push-to-Talk), typed prompts, and AI replies,
redacting API keys/secrets via `redact()` and using owner-only permissions.
"""

from __future__ import annotations

import os
from collections.abc import Callable, Iterable
from datetime import datetime
from pathlib import Path

from .redact import redact

try:
    import fcntl
except ImportError:  # pragma: no cover - Windows
    fcntl = None  # type: ignore[assignment]

DEFAULT_TRANSCRIPTS_DIR = str(Path.home() / "Documents" / "Freefall" / "Transcripts")


def _clean_text(text: str) -> str:
    return text.replace("\r\n", "\n").replace("\r", "\n").strip()


class TranscriptLog:
    """Append-only daily Markdown conversation logger with lazy file creation."""

    def __init__(
        self,
        directory: str | Path,
        session_id: str,
        *,
        mode: str = "",
        model: str = "",
        enabled: bool = True,
        now: Callable[[], datetime] | None = None,
        secrets: Iterable[str] = (),
    ) -> None:
        self.directory = Path(os.path.expanduser(str(directory)))
        self.session_id = session_id
        self.mode = mode
        self.model = model
        self.enabled = enabled
        self._now = now or (lambda: datetime.now().astimezone())
        self._secrets = tuple(s for s in secrets if s)
        self._written_day: str | None = None
        self.last_path: Path | None = None

    def set_context(self, *, mode: str | None = None, model: str | None = None) -> None:
        if mode is not None:
            self.mode = mode
        if model is not None:
            self.model = model

    def log_user(self, text: str, *, source: str = "typed") -> bool:
        if not self.enabled:
            return False
        cleaned = _clean_text(text)
        if not cleaned:
            return False
        safe = redact(cleaned, self._secrets)
        dt = self._now()
        stamp = dt.strftime("%H:%M:%S")
        label = source if source in ("live", "voice", "typed") else "typed"
        return self._append(dt, f"\n**[{stamp}] You ({label}):** {safe}\n")

    def log_ai(self, text: str, *, interrupted: bool = False) -> bool:
        if not self.enabled:
            return False
        cleaned = _clean_text(text)
        if not cleaned:
            return False
        safe = redact(cleaned, self._secrets)
        dt = self._now()
        stamp = dt.strftime("%H:%M:%S")
        tag = "AI *(interrupted)*" if interrupted else "AI"
        return self._append(dt, f"\n**[{stamp}] {tag}:** {safe}\n")

    def _session_header(self, dt: datetime) -> str:
        short_id = self.session_id[:16]
        stamp = dt.strftime("%H:%M:%S")
        lines = [f"\n## Session {stamp} (`{short_id}`)"]
        meta: list[str] = []
        if self.mode:
            meta.append(f"**Mode:** {redact(self.mode, self._secrets)}")
        if self.model:
            meta.append(f"**Model:** {redact(self.model, self._secrets)}")
        if meta:
            lines.append("- " + " · ".join(meta))
        return "\n".join(lines) + "\n"

    def _append(self, dt: datetime, block: str) -> bool:
        day = dt.strftime("%Y-%m-%d")
        path = self.directory / f"{day}.md"
        try:
            self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
            fd = os.open(path, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
        except OSError:
            return False
        try:
            if fcntl is not None:
                fcntl.flock(fd, fcntl.LOCK_EX)
            try:
                is_empty = os.fstat(fd).st_size == 0
                parts: list[str] = []
                if is_empty:
                    parts.append(f"# {day}\n")
                if self._written_day != day:
                    parts.append(self._session_header(dt))
                parts.append(block)
                payload = "".join(parts).encode("utf-8")
                view = memoryview(payload)
                written = 0
                while written < len(view):
                    n = os.write(fd, view[written:])
                    if n <= 0:
                        return False
                    written += n
                self._written_day = day
                self.last_path = path
                return True
            finally:
                if fcntl is not None:
                    fcntl.flock(fd, fcntl.LOCK_UN)
        except OSError:
            return False
        finally:
            os.close(fd)
