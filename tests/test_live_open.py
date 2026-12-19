"""Tests for Live mode `open "Name"` prompt guidance and execution."""

import asyncio
from contextlib import contextmanager
from types import SimpleNamespace
from unittest.mock import AsyncMock

from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.live import LIVE_PROMPT, TOOLS, LiveAgent, live_prompt
from freefall.live.fake import FakeLiveBackend


def test_live_prompt_macos_app_client_background():
    prompt = live_prompt(platform="macos", app_client=True, background=True)
    assert 'open "Name"' in prompt
    assert 'open "Google Chrome"' in prompt
    assert "Never use Spotlight (cmd+space) or cmd+tab" in prompt
    assert "Mode: background." in prompt
    assert LIVE_PROMPT  # module-level default stays populated


def test_live_prompt_local_omits_app_client_open_guidance():
    prompt = live_prompt(platform="macos", app_client=False)
    assert 'open "Name"' not in prompt
    assert "Never use Spotlight" not in prompt


def test_live_prompt_guide_omits_open_and_forbids_act():
    prompt = live_prompt(platform="macos", app_client=True, guide=True)
    assert "Mode: guide. Never call act" in prompt
    assert 'open "Name"' not in prompt


def test_live_agent_start_passes_session_aware_prompt():
    async def run():
        session = SimpleNamespace(
            ring=FrameRing(),
            clock=SessionClock(),
            platform="macos",
            local=False,
            mode="background",
        )
        backend = FakeLiveBackend()
        agent = LiveAgent(session, backend, None, None)
        await agent.start()
        try:
            assert 'open "Name"' in backend.system
            assert "Never use Spotlight (cmd+space) or cmd+tab" in backend.system
            assert "Mode: background." in backend.system
            assert "act" in backend.tools
            act_tool = next(t for t in TOOLS if t.name == "act")
            assert 'open "Name"' in act_tool.description
        finally:
            await agent.close()

    asyncio.run(run())


def test_live_agent_tool_act_runs_open_without_resolver():
    @contextmanager
    def live_turn():
        yield True

    act = AsyncMock(return_value=['open "Chrome" (ok)'])
    session = SimpleNamespace(ring=FrameRing(), clock=SessionClock(), live_act=act, live_turn=live_turn)
    resolver = SimpleNamespace(find=AsyncMock(side_effect=AssertionError("resolver.find should not run for open")))
    agent = LiveAgent(session, FakeLiveBackend(), resolver, None)

    result = asyncio.run(agent.tool_act(['open "Chrome"']))
    assert result == {"ok": True, "done": ['open "Chrome" (ok)']}
    act.assert_awaited_once_with(['open "Chrome"'])
    resolver.find.assert_not_awaited()
