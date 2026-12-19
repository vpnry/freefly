"""Local Live audio diagnostics use counts only (#2171)."""

import asyncio
import json
from unittest.mock import AsyncMock, Mock

from freefall.config import Config
from freefall.live.agent import LiveAgent
from freefall.live.base import LiveEvent
from freefall.live.fake import FakeLiveBackend
from freefall.server.session import Session
from freefall.telemetry import read_run


def replay(tmp_path, events, *, ws=None, speak=True):
    session = Session(Config(log_sessions=True, runs_dir=str(tmp_path)), ws=ws)
    agent = LiveAgent(session, FakeLiveBackend(), None, None, speak=speak)

    async def run():
        for event in [*events, LiveEvent("closed")]:
            agent.backend.q.put_nowait(event)
        await agent._events()
        await agent.close()

    try:
        asyncio.run(run())
    finally:
        session.telemetry.close()
    return [r for r in read_run(session.telemetry.path) if r["type"] == "live_audio"]


def test_live_audio_boundaries_and_privacy(tmp_path):
    audio = LiveEvent("audio_out", audio=b"private voice!")
    text = LiveEvent("transcript_out", text="private transcript")
    end = LiveEvent("turn_complete")
    cut = LiveEvent("interrupted")
    rows = replay(tmp_path, [audio, text, audio, end, cut, end, text, end, audio], ws=AsyncMock())
    assert [r["reason"] for r in rows] == ["turn_complete", "interrupted", "turn_complete", "close"]
    assert [r["audio_out_chunks"] for r in rows] == [2, 0, 0, 1]
    assert [r["transcript_out_chunks"] for r in rows] == [1, 0, 1, 0]
    assert {k: v for k, v in rows[0].items() if k != "t"} == {
        "type": "live_audio",
        "reason": "turn_complete",
        "speak": True,
        "transcript_out_chunks": 1,
        "audio_out_chunks": 2,
        "audio_out_bytes": 28,
        "sent_chunks": 2,
        "sent_bytes": 28,
        "send_errors": 0,
    }
    assert "private" not in json.dumps(rows)


def test_live_audio_counts_only_completed_sends(tmp_path):
    ws = AsyncMock()
    ws.send.side_effect = [None, OSError("private error"), None, OSError("failed final transcript")]
    audio = LiveEvent("audio_out", audio=b"ab")
    events = [audio, audio, LiveEvent("transcript_out", text="abc"), LiveEvent("turn_complete")]
    (row,) = replay(tmp_path, events, ws=ws)
    assert (row["audio_out_bytes"], row["sent_bytes"], row["send_errors"]) == (4, 2, 1)
    assert "private" not in json.dumps(row)
    for speak, ws in [(False, AsyncMock()), (True, None)]:
        (row,) = replay(tmp_path, [audio], speak=speak, ws=ws)
        assert row["speak"] is speak
        assert (row["audio_out_bytes"], row["sent_bytes"], row["send_errors"]) == (2, 0, 0)


def test_live_audio_is_opt_in_and_log_failure_does_not_block_interrupt():
    async def run():
        for enabled in (False, True):
            session = Session(Config(), ws=AsyncMock())
            session.cfg.log_sessions = enabled
            session.telemetry = Mock()
            session.telemetry.event.side_effect = OSError("disk full")
            agent = LiveAgent(session, FakeLiveBackend(), None, None, speak=True)
            await agent._on_event(LiveEvent("audio_out", audio=b"ab"))
            # _log_audio emits only at turn boundaries, never per audio chunk.
            assert not any(c.args[0] == "live_audio" for c in session.telemetry.event.call_args_list)
            await agent._on_event(LiveEvent("interrupted"))
            live_audio_calls = [c for c in session.telemetry.event.call_args_list if c.args[0] == "live_audio"]
            assert len(live_audio_calls) == int(enabled)
            assert json.loads(session.ws.send.await_args.args[0])["data"]["interrupted"] is True

    asyncio.run(run())
