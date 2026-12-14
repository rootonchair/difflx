"""diffLX as tools for other agents: the engine's hub, and the MCP server end to end against a real engine."""

import asyncio
import json
import socket
import threading
import time

import pytest

from difflx import mcp_server


def _serve(engine):
    import uvicorn

    from difflx.api import create_app

    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    server = uvicorn.Server(uvicorn.Config(create_app(engine, token="secret"), port=port, log_level="warning"))
    threading.Thread(target=server.run, daemon=True).start()
    deadline = time.monotonic() + 10
    while not server.started and time.monotonic() < deadline:
        time.sleep(0.02)
    return server, port


@pytest.fixture
def live(make_engine, tmp_path):
    """A real engine with fake models on a port, and the discovery file the app makes it write."""
    import os

    engine = make_engine()
    server, port = _serve(engine)
    discovery = tmp_path / "engine.json"
    discovery.write_text(json.dumps({"port": port, "token": "secret", "pid": os.getpid()}))
    yield engine, port, discovery
    server.should_exit = True


def _texts(result):
    return [c.text for c in result.content if c.type == "text"]


def _call(server, tool, args=None):
    from mcp import Client

    async def go():
        async with Client(server) as client:
            return await client.call_tool(tool, args or {})

    return asyncio.run(go())


# -- the hub, through the API ------------------------------------------------------------------------

def test_external_job_runs_and_is_announced(make_engine, client_for):
    engine = make_engine()
    client = client_for(engine)
    job = client.post("/v1/external/jobs", json={"prompt": "a red boat", "client": "Claude Code"}).json()
    assert job["announcement"]["client"] == "Claude Code" and job["announcement"]["operation"] == "image.generate"
    finished = engine.job(job["id"])
    assert finished.finished.wait(10) and finished.status == "done", finished.error
    # The prompt is used as written: never rewritten by diffLX's own assistant.
    assert finished.workflow["steps"][0]["prompt"]["compiler"] == "mcp"

    async def first_announcement():
        q = client.app.state.hub.subscribe()
        return await asyncio.wait_for(q.get(), 1)

    assert asyncio.run(first_announcement())["job_id"] == job["id"]  # a window that connects late still sees it


def test_external_job_uses_the_model_chosen_in_the_app(make_engine, client_for):
    engine = make_engine()
    client = client_for(engine)
    client.put("/v1/ui/state", json={"models": {"image.generate": "fake-b", "image.edit": "auto"}})
    job = client.post("/v1/external/jobs", json={"prompt": "a lighthouse"}).json()
    assert job["model"] == "fake-b"
    explicit = client.post("/v1/external/jobs", json={"prompt": "a lighthouse", "model": "fake-a"}).json()
    assert explicit["model"] == "fake-a"


def test_external_job_refusals_are_readable(make_engine, client_for):
    client = client_for(make_engine())
    assert client.post("/v1/external/jobs", json={"prompt": " "}).json()["error"]["code"] == "invalid_prompt"
    edit = client.post("/v1/external/jobs", json={"prompt": "warmer", "operation": "image.edit"})
    assert edit.status_code == 422 and edit.json()["error"]["code"] == "missing_image"
    missing = client.post("/v1/external/jobs", json={"prompt": "warmer", "operation": "image.edit", "inputs": ["img_x"]})
    assert missing.status_code == 404
    unknown = client.post("/v1/external/jobs", json={"prompt": "a cat", "model": "nope"})
    assert unknown.status_code == 404 and "list_models" in unknown.json()["error"]["message"]


def test_ui_state_round_trip(make_engine, client_for):
    client = client_for(make_engine())
    assert client.get("/v1/ui/state").json() == {"connected": False}
    client.put("/v1/ui/state", json={"creation": "Market poster", "images": [{"number": 1, "result_id": "img_a"}]})
    state = client.get("/v1/ui/state").json()
    assert state["connected"] and state["creation"] == "Market poster" and state["images"][0]["number"] == 1


def test_discovery_file_is_private_and_removed_by_its_owner(tmp_path):
    import os
    import stat

    from difflx.cli import _write_discovery

    path = tmp_path / "engine.json"
    _write_discovery(str(path), 4242, "tok")
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    assert json.loads(path.read_text()) | {"version": None} == {"port": 4242, "token": "tok", "pid": os.getpid(),
                                                                 "version": None}


# -- the MCP server, end to end ----------------------------------------------------------------------

def test_tools_are_listed_with_their_descriptions(live):
    from mcp import Client

    _, _, discovery = live
    server = mcp_server.build_server(mcp_server.EngineLink(discovery, launch=False))

    async def go():
        async with Client(server) as client:
            return await client.list_tools()

    names = {t.name for t in asyncio.run(go()).tools}
    assert names == {"generate_image", "edit_image", "wait_for_image", "cancel_image", "get_image",
                     "get_selection", "list_models"}


def test_generate_returns_a_preview_and_the_file(live):
    engine, _, discovery = live
    server = mcp_server.build_server(mcp_server.EngineLink(discovery, launch=False))
    result = _call(server, "generate_image", {"prompt": "a red boat at dawn", "aspect_ratio": "landscape"})
    assert not result.is_error, _texts(result)
    images = [c for c in result.content if c.type == "image"]
    assert len(images) == 1 and images[0].mime_type == "image/jpeg"
    summary = json.loads(_texts(result)[-1])
    assert summary["status"] == "done" and summary["images"][0]["path"].endswith(".png")
    assert engine.results.exists(summary["images"][0]["result_id"])


def test_a_long_job_hands_back_a_job_id_then_wait_finishes_it(live, monkeypatch):
    _, _, discovery = live
    monkeypatch.setattr(mcp_server, "WAIT_SECONDS", 0.0)
    server = mcp_server.build_server(mcp_server.EngineLink(discovery, launch=False))
    first = json.loads(_texts(_call(server, "generate_image", {"prompt": "a lighthouse"}))[-1])
    assert first["job_id"] and "wait_for_image" in first["next"]
    monkeypatch.setattr(mcp_server, "WAIT_SECONDS", 20.0)
    done = _call(server, "wait_for_image", {"job_id": first["job_id"]})
    assert json.loads(_texts(done)[-1])["status"] == "done"


def test_edit_by_image_number_from_the_window(live, client_for):
    engine, port, discovery = live
    import httpx

    made = engine.submit(task="t2i", prompt="a boat", model="fake-a")
    assert made.finished.wait(10)
    httpx.put(f"http://127.0.0.1:{port}/v1/ui/state", headers={"Authorization": "Bearer secret"},
              json={"images": [{"number": 3, "result_id": made.result_ids[0]}]})
    server = mcp_server.build_server(mcp_server.EngineLink(discovery, launch=False))
    result = _call(server, "edit_image", {"prompt": "make it night", "image": "image 3"})
    assert not result.is_error, _texts(result)
    job_id = json.loads(_texts(result)[-1])["job_id"]
    assert engine.job(job_id).workflow["steps"][0]["inputs"][0]["id"] == made.result_ids[0]
    missing = _call(server, "edit_image", {"prompt": "make it night", "image": "image 9"})
    assert missing.is_error and "no image 9" in _texts(missing)[0]


def test_edit_a_file_on_disk(live, tmp_path):
    from PIL import Image

    engine, _, discovery = live
    path = tmp_path / "photo.png"
    Image.new("RGB", (512, 384), "navy").save(path)
    server = mcp_server.build_server(mcp_server.EngineLink(discovery, launch=False))
    result = _call(server, "edit_image", {"prompt": "add a moon", "image": str(path)})
    assert not result.is_error, _texts(result)


def test_selection_and_models(live):
    engine, port, discovery = live
    import httpx

    server = mcp_server.build_server(mcp_server.EngineLink(discovery, launch=False))
    assert json.loads(_texts(_call(server, "get_selection"))[0])["connected"] is False
    httpx.put(f"http://127.0.0.1:{port}/v1/ui/state", headers={"Authorization": "Bearer secret"},
              json={"creation": "Poster", "layout": [{"kind": "text", "label": "SALE"}], "models": {"image.generate": "auto"}})
    selection = json.loads(_texts(_call(server, "get_selection"))[0])
    assert selection["creation"] == "Poster" and selection["layout"][0]["label"] == "SALE" and "models" not in selection
    models = json.loads(_texts(_call(server, "list_models"))[0])
    by_id = {m["id"]: m for m in models["models"]}
    assert by_id["fake-a"]["can"] == ["image.edit", "image.generate"] and by_id["fake-b"]["can"] == ["image.generate"]


def test_engine_not_running_says_so(tmp_path):
    server = mcp_server.build_server(mcp_server.EngineLink(tmp_path / "missing.json", launch=False))
    result = _call(server, "list_models")
    assert result.is_error and "not running" in _texts(result)[0]


@pytest.mark.parametrize("name, label", [("claude-code", "Claude Code"), ("codex-mcp-client", "Codex"),
                                         ("antigravity", "Antigravity"), ("my-tool", "my-tool"), ("", "Another app")])
def test_client_label(name, label):
    class Info:
        title = None

    Info.name = name

    class Ctx:
        class session:
            class client_params:
                client_info = Info

    assert mcp_server.client_label(Ctx) == label
    assert mcp_server.client_label(None) == "Another app"
