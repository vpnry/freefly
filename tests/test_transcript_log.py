"""Tests for daily Markdown conversation logging (`src/freefall/transcript_log.py`)."""

from __future__ import annotations

import asyncio
import json
import stat
from datetime import datetime, timezone
from unittest.mock import AsyncMock

import pytest

from freefall.config import CWD_CONFIG_UNTRUSTED, Config, load_config
from freefall.live.agent import LiveAgent
from freefall.live.base import LiveEvent
from freefall.live.fake import FakeLiveBackend
from freefall.server.session import Session
from freefall.transcript_log import TranscriptLog


def test_lazy_creation_daily_file_sessions_rollover_and_redaction(tmp_path):
    clock_times = [
        datetime(2026, 12, 21, 20, 43, 20, tzinfo=timezone.utc),
        datetime(2026, 12, 21, 20, 43, 25, tzinfo=timezone.utc),
        datetime(2026, 12, 21, 21, 0, 1, tzinfo=timezone.utc),
        datetime(2026, 12, 22, 0, 5, 10, tzinfo=timezone.utc),
    ]
    idx = 0

    def fake_now():
        nonlocal idx
        dt = clock_times[min(idx, len(clock_times) - 1)]
        idx += 1
        return dt

    log1 = TranscriptLog(
        tmp_path,
        "s_first1234567890",
        mode="background",
        model="gemini-4-live",
        now=fake_now,
        secrets=("my-secret-value-1234",),
    )
    # Idle session writes nothing.
    assert not list(tmp_path.glob("*.md"))
    assert log1.log_user("   ", source="voice") is False
    assert not list(tmp_path.glob("*.md"))

    assert log1.log_user("Hello my key is my-secret-value-1234", source="live") is True
    assert log1.log_ai("Hi there! Key sk-proj-abcdef1234567890 is safe.", interrupted=False) is True

    # A second session on the same day appends its own heading.
    log2 = TranscriptLog(
        tmp_path,
        "s_second987654321",
        mode="dry-run",
        model="openrouter:anthropic/claude-haiku-5.5",
        now=fake_now,
    )
    assert log2.log_user("Check my calendar", source="typed") is True

    # Rollover to the next day creates a new file.
    assert log1.log_ai("Partial answer—", interrupted=True) is True

    day1 = tmp_path / "2026-12-21.md"
    day2 = tmp_path / "2026-12-22.md"
    assert day1.exists() and day2.exists()
    assert stat.S_IMODE(day1.stat().st_mode) == 0o600
    assert stat.S_IMODE(tmp_path.stat().st_mode) == 0o700

    text1 = day1.read_text(encoding="utf-8")
    assert text1.startswith("# 2026-12-21\n")
    assert "## Session 20:43:20 (`s_first123456789`)" in text1
    assert "- **Mode:** background · **Model:** gemini-4-live" in text1
    assert "**[20:43:20] You (live):** Hello my key is [redacted]" in text1
    assert "my-secret-value-1234" not in text1
    assert "sk-proj-abcdef1234567890" not in text1
    assert "## Session 21:00:01 (`s_second98765432`)" in text1
    assert "**[21:00:01] You (typed):** Check my calendar" in text1

    text2 = day2.read_text(encoding="utf-8")
    assert text2.startswith("# 2026-12-22\n")
    assert "**[00:05:10] AI *(interrupted)*:** Partial answer—" in text2


def test_live_and_session_logging_and_scripted_skip(tmp_path):
    async def run():
        cfg = Config(
            provider="gemini:gemini-4-live",
            decider="local",
            transcripts_dir=str(tmp_path),
            save_transcripts=True,
        )
        s = Session(cfg, ws=AsyncMock())
        try:
            # Live session with real provider name (not fake:).
            backend = FakeLiveBackend(script=[])
            backend.name = "gemini-live:gemini-4-live"
            agent = LiveAgent(s, backend, None, None, speak=True)
            s.live = agent

            await agent._on_event(LiveEvent("transcript_in", text="Please count ", final=False))
            await agent._on_event(LiveEvent("transcript_in", text="to three.", final=False))
            await agent._on_event(LiveEvent("activity", active=False))
            await agent._on_event(LiveEvent("transcript_out", text="One, two, "))
            await agent._on_event(LiveEvent("transcript_out", text="three."))
            await agent._on_event(LiveEvent("turn_complete"))

            # Interrupted Live reply preserves partial text.
            await agent._on_event(LiveEvent("activity", active=True))
            await agent._on_event(LiveEvent("transcript_in", text="Tell me a long story", final=True))
            await agent._on_event(LiveEvent("transcript_out", text="Once upon a time"))
            await agent._on_event(LiveEvent("interrupted"))

            # say() and answer card emit AI turns; duplicate consecutive say is skipped.
            await s.emit("say", text="Done opening Notes.")
            await s.emit("say", text="Done opening Notes.")
            await s.emit("ink.draw", shape="answer", params={"text": "Here is your summary."})

            # Typed prompt and Push-to-Talk voice transcript.
            s.start = AsyncMock()
            await s.receive(json.dumps({"type": "input.text.append", "data": {"text": "Open Safari"}}))
            await s.listen(b"", transcript="What time is it?")

            # Scripted provider turns are never written.
            s_demo = Session(
                Config(provider="fake:demo", transcripts_dir=str(tmp_path), save_transcripts=True),
                ws=AsyncMock(),
            )
            s_demo.log_user_turn("should not appear", source="typed")
            s_demo.log_ai_turn("also should not appear")
            await s_demo.close()
        finally:
            await s.close()

    asyncio.run(run())
    files = list(tmp_path.glob("*.md"))
    assert len(files) == 1
    content = files[0].read_text(encoding="utf-8")
    assert "You (live):** Please count to three." in content
    assert "AI:** One, two, three." in content
    assert "You (live):** Tell me a long story" in content
    assert "AI *(interrupted)*:** Once upon a time" in content
    assert content.count("Done opening Notes.") == 1
    assert "AI:** Here is your summary." in content
    assert "You (typed):** Open Safari" in content
    assert "You (voice):** What time is it?" in content
    assert "should not appear" not in content


def test_config_security_and_validation(tmp_path, monkeypatch):
    assert "save_transcripts" in CWD_CONFIG_UNTRUSTED
    assert "transcripts_dir" in CWD_CONFIG_UNTRUSTED

    cfg_path = tmp_path / "config.toml"
    cfg_path.write_text("", encoding="utf-8")

    monkeypatch.setenv("FREEFALL_TRANSCRIPTS_DIR", "   ")
    monkeypatch.setenv("FREEFALL_SAVE_TRANSCRIPTS", "true")
    with pytest.raises(ValueError, match="transcripts_dir cannot be blank"):
        load_config(path=cfg_path)

    monkeypatch.setenv("FREEFALL_SAVE_TRANSCRIPTS", "false")
    cfg = load_config(path=cfg_path)
    assert cfg.save_transcripts is False
