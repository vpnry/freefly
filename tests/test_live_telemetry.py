"""Tests for Live mode telemetry logging and Gemini Live audio normalization."""

import asyncio
import base64
import json
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

from freefall.config import Config
from freefall.live import LiveAgent
from freefall.live.base import LiveEvent, resample_pcm16
from freefall.live.fake import FakeLiveBackend
from freefall.live.gemini import GeminiLiveBackend
from freefall.server.session import Session
from freefall.telemetry import read_run


class StubGeminiSession:
    def __init__(self, msgs):
        self.msgs = list(msgs)

    async def recv_message(self):
        if not self.msgs:
            from freefall.providers.base import ProviderError

            raise ProviderError("closed")
        return self.msgs.pop(0)


def test_gemini_events_handle_snake_case_and_resample_non_24khz():
    pcm_16k = (b"\x01\x00\x02\x00" * 80)  # 160 samples at 16 kHz = 10 ms
    pcm_24k = b"\x05\x00\x06\x00" * 20
    backend = GeminiLiveBackend(api_key="k")
    backend.session = StubGeminiSession(
        [
            {
                "server_content": {
                    "model_turn": {
                        "parts": [
                            {
                                "inline_data": {
                                    "mime_type": "audio/pcm;rate=16000",
                                    "data": base64.b64encode(pcm_16k).decode("ascii"),
                                }
                            },
                            {
                                "inlineData": {
                                    "mimeType": "audio/pcm;rate=24000",
                                    "data": base64.b64encode(pcm_24k).decode("ascii"),
                                }
                            },
                        ]
                    },
                    "output_transcription": {"text": "Hello world"},
                    "turn_complete": True,
                }
            }
        ]
    )

    async def run():
        return [ev async for ev in backend.events()]

    events = asyncio.run(run())
    audio = [ev.audio for ev in events if ev.kind == "audio_out"]
    assert len(audio) == 2
    assert audio[0] == resample_pcm16(pcm_16k, 16_000, 24_000)
    assert audio[1] == pcm_24k
    assert any(ev.kind == "transcript_out" and ev.text == "Hello world" for ev in events)
    assert any(ev.kind == "turn_complete" for ev in events)


def test_live_session_writes_telemetry_including_playback(tmp_path):
    async def run():
        ws = SimpleNamespace(send=AsyncMock(), close=AsyncMock())
        cfg = Config(provider="fake:demo", decider="fake", log_sessions=True, runs_dir=str(tmp_path))
        s = Session(cfg, ws=ws)
        try:
            backend = FakeLiveBackend(script=[])
            agent = LiveAgent(s, backend, None, None, speak=True)
            s.live = agent
            await agent.start()

            await agent._on_event(LiveEvent("activity", active=True))
            await agent._on_event(LiveEvent("transcript_in", text="say hello", final=True))
            await agent._on_event(LiveEvent("audio_out", audio=b"\x01\x02" * 240))
            await agent._on_event(LiveEvent("transcript_out", text="Hello there"))
            await agent._on_event(LiveEvent("turn_complete"))
            await agent._on_event(LiveEvent("interrupted"))

            await s.receive(
                json.dumps(
                    {
                        "type": "live.playback",
                        "data": {
                            "event": "start",
                            "chunks_in": 1,
                            "bytes_in": 480,
                            "scheduled": 1,
                            "played": 0,
                            "active": 1,
                            "flushes": 0,
                            "restarts": 0,
                            "config_changes": 0,
                            "engine_running": True,
                            "node_playing": True,
                        },
                    }
                )
            )
            await s.live_stop()
        finally:
            await s.close()
        return Path(s.telemetry.path)

    log_path = asyncio.run(run())
    records = read_run(log_path)
    types = [r["type"] for r in records]
    for expected in (
        "live_start",
        "live_activity",
        "live_transcript",
        "live_audio_out",
        "live_turn_complete",
        "live_interrupted",
        "live_playback",
        "live_stop",
    ):
        assert expected in types, f"missing {expected} in {types}"
    playback = next(r for r in records if r["type"] == "live_playback")
    assert playback["event"] == "start" and playback["scheduled"] == 1 and playback["engine_running"] is True
