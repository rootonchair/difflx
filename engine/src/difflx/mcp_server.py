"""diffLX as tools for other agents (Claude Code, Codex, Antigravity…), over MCP on stdio.

The agent's own model plans the work; diffLX makes the images. This process holds no model: it talks to the
engine of the running diffLX app (opening the app when needed), so there is one engine and one set of memory
checks, and every image also appears in the diffLX window as it renders.

Image jobs take 10 s to a few minutes, longer than some clients wait for one tool call (Codex: 60 s by
default). So generate_image and edit_image wait up to WAIT_SECONDS, then hand back a job id, and
wait_for_image picks it up again: every call stays under the clients' limits.
"""

from __future__ import annotations

import asyncio
import io
import json
import logging
import os
import subprocess
import time
from pathlib import Path
from typing import Annotated, Any, Literal

import httpx
from pydantic import Field

from mcp.server import MCPServer
from mcp.server.mcpserver import Context, Image
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import TextContent, ToolAnnotations

from difflx import __version__, paths

log = logging.getLogger("difflx.mcp")

WAIT_SECONDS = float(os.environ.get("DIFFLX_MCP_WAIT", "40"))
LAUNCH_SECONDS = 90.0
PREVIEW_SIDE = 768
BUNDLE_ID = os.environ.get("DIFFLX_BUNDLE_ID", "io.github.difflx.app")
ASPECTS = {"square": "1024x1024", "landscape": "1216x832", "portrait": "832x1216"}
TERMINAL = ("done", "error", "cancelled")

INSTRUCTIONS = """\
diffLX makes and edits images on this Mac with local models. Every image also appears live in the diffLX app's
window, where the user can compare versions, mark changes (Crop / Draw) and save.

- Write the full prompt yourself: diffLX uses it exactly as written.
- generate_image / edit_image return the image when it is ready within about 40 seconds. Otherwise they return
  a job_id: call wait_for_image with it until it is done (larger models take a few minutes).
- Before editing "this one" or "the one I marked", call get_selection: it lists the images in the open creation,
  the version the user picked, images attached in diffLX's message box (Crop / Draw results) and layout boxes.
- Refer to images by result_id, by their number in diffLX ("image 3"), or by an absolute file path.
"""


# The tools' parameters, described for the agent.
Prompt = Annotated[str, Field(description="The full image prompt. diffLX uses it exactly as written.")]
Model = Annotated[str | None, Field(description="A model id from list_models. Leave empty for the model chosen in diffLX (or its default).")]
Seed = Annotated[int | None, Field(description="Seed for a repeatable result. Leave empty for a random one.")]
Layout = Annotated[list[dict] | None, Field(description=(
    "Only for models with takes_layout in list_models: boxes to place things, each "
    "{\"kind\": \"obj\"|\"text\", \"label\": \"words to draw (text) or name\", \"desc\": \"what it looks like\", "
    "\"box\": [y_min, x_min, y_max, x_max] on a 0–1000 grid}. At most 12."))]


class EngineUnavailable(ToolError):
    pass


class EngineLink:
    """The running app's engine, found through the file it writes (DIFFLX_HOME/engine.json)."""

    def __init__(self, discovery: Path | None = None, launch: bool = True):
        self.discovery = discovery or paths.home() / "engine.json"
        self.launch = launch
        self._base: str | None = None
        self._token = ""
        self._lock = asyncio.Lock()

    def _read(self) -> tuple[str, str] | None:
        try:
            info = json.loads(self.discovery.read_text())
            pid, port = int(info["pid"]), int(info["port"])
        except (OSError, ValueError, KeyError, TypeError):
            return None
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return None
        except PermissionError:
            pass
        return f"http://127.0.0.1:{port}", str(info.get("token") or "")

    async def _healthy(self, base: str) -> bool:
        try:
            async with httpx.AsyncClient(timeout=3) as client:
                return (await client.get(f"{base}/health")).status_code == 200
        except httpx.HTTPError:
            return False

    async def connect(self) -> tuple[str, str]:
        async with self._lock:
            if self._base and await self._healthy(self._base):
                return self._base, self._token
            found = self._read()
            if found and await self._healthy(found[0]):
                self._base, self._token = found
                return found
            if not self.launch:
                raise EngineUnavailable("diffLX is not running. Open the diffLX app, then try again.")
            await asyncio.to_thread(_open_app)
            deadline = time.monotonic() + LAUNCH_SECONDS
            while time.monotonic() < deadline:
                await asyncio.sleep(1)
                found = self._read()
                if found and await self._healthy(found[0]):
                    self._base, self._token = found
                    return found
            raise EngineUnavailable(
                "Opened diffLX, but its engine did not start within 90 seconds. Check the diffLX window.")

    async def request(self, method: str, path: str, *, timeout: float = 30, **kwargs) -> Any:
        base, token = await self.connect()
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        try:
            async with httpx.AsyncClient(timeout=timeout) as client:
                response = await client.request(method, f"{base}{path}", headers=headers, **kwargs)
        except httpx.HTTPError as exc:
            self._base = None
            raise EngineUnavailable(f"Lost the connection to diffLX ({exc.__class__.__name__}). Try again.") from exc
        if response.status_code >= 400:
            try:
                error = response.json().get("error") or {}
            except ValueError:
                error = {}
            raise ToolError(error.get("message") or f"diffLX answered {response.status_code}.")
        if response.headers.get("content-type", "").startswith("application/json"):
            return response.json()
        return response.content

    async def events(self, job_id: str, budget: float):
        """The job's events (all of them so far, then live) until it ends or `budget` seconds pass."""
        base, token = await self.connect()
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        deadline = time.monotonic() + budget
        name = "message"
        try:
            async with httpx.AsyncClient(timeout=httpx.Timeout(budget + 5, connect=5)) as client:
                async with client.stream("GET", f"{base}/v1/jobs/{job_id}/events", headers=headers) as response:
                    if response.status_code >= 400:
                        raise ToolError(f"No job {job_id} in diffLX (it may have been started before diffLX restarted).")
                    lines = response.aiter_lines()
                    while True:
                        left = deadline - time.monotonic()
                        if left <= 0:
                            return
                        try:
                            line = await asyncio.wait_for(anext(lines), timeout=left)
                        except (asyncio.TimeoutError, StopAsyncIteration):
                            return
                        if line.startswith("event:"):
                            name = line[6:].strip()
                        elif line.startswith("data:"):
                            try:
                                payload = json.loads(line[5:].strip())
                            except ValueError:
                                payload = {}
                            yield name, payload
                            if name in TERMINAL:
                                return
        except httpx.HTTPError as exc:
            self._base = None
            raise EngineUnavailable(f"Lost the connection to diffLX ({exc.__class__.__name__}). Try again.") from exc


def _open_app() -> None:
    """Open diffLX in the background (it starts its engine), by bundle id, else by name."""
    for args in (["open", "-g", "-b", BUNDLE_ID], ["open", "-g", "-a", "diffLX"]):
        if subprocess.run(args, capture_output=True).returncode == 0:
            return
    raise EngineUnavailable("diffLX is not running and could not be opened. Install it from https://difflx.dmlx.app.")


def client_label(ctx: Context | None) -> str:
    """The calling app's name for the diffLX window: "Claude Code", "Codex", "Antigravity", else its own name."""
    name = ""
    try:
        info = ctx.session.client_params.client_info  # type: ignore[union-attr]
        name = (getattr(info, "title", None) or info.name or "").strip()
    except AttributeError:
        pass
    lowered = name.lower()
    for key, label in (("claude", "Claude Code"), ("codex", "Codex"), ("antigravity", "Antigravity"),
                       ("agy", "Antigravity"), ("gemini", "Gemini CLI"), ("cursor", "Cursor")):
        if key in lowered:
            return label
    return name[:60] or "Another app"


def _preview(png: bytes) -> bytes:
    """A JPEG at most PREVIEW_SIDE on its longest side: enough for the model to look at, small for its context."""
    from PIL import Image as PILImage

    with PILImage.open(io.BytesIO(png)) as image:
        image = image.convert("RGB")
        image.thumbnail((PREVIEW_SIDE, PREVIEW_SIDE))
        out = io.BytesIO()
        image.save(out, format="JPEG", quality=85)
        return out.getvalue()


def build_server(link: EngineLink | None = None) -> MCPServer:
    link = link or EngineLink()
    mcp = MCPServer("diffLX", title="diffLX", version=__version__, instructions=INSTRUCTIONS,
                    website_url="https://difflx.dmlx.app")

    async def ui_state() -> dict:
        return await link.request("GET", "/v1/ui/state")

    async def resolve_image(ref: str) -> str:
        """A result id, an image number in the diffLX window ("image 3", "3"), or a file path (uploaded)."""
        ref = ref.strip()
        if not ref:
            raise ToolError("Name the image: a result_id, its number in diffLX (\"image 3\") or a file path.")
        expanded = Path(ref).expanduser()
        if ref.startswith(("/", "~")):
            if not expanded.is_file():
                raise ToolError(f"No file at {ref}.")
            uploaded = await link.request("POST", "/v1/uploads", timeout=60,
                                          files={"file": (expanded.name, expanded.read_bytes())})
            return uploaded["id"]
        number = ref.lower().removeprefix("image").strip().lstrip("#")
        if number.isdigit():
            state = await ui_state()
            for item in state.get("images") or []:
                if str(item.get("number")) == number and item.get("result_id"):
                    return item["result_id"]
            raise ToolError(f"There is no image {number} in the creation open in diffLX. Call get_selection.")
        return ref

    async def finished(job_id: str, report: dict, result_ids: list[str]) -> list:
        content: list = []
        images = []
        for rid in result_ids:
            png = await link.request("GET", f"/v1/results/{rid}", timeout=60)
            content.append(Image(data=_preview(png), format="jpeg"))
            images.append({"result_id": rid, "path": str(paths.results_dir() / f"{rid}.png")})
        summary = {
            "status": "done",
            "job_id": job_id,
            "images": images,
            "model": report.get("model"),
            "seed": report.get("seed"),
            "seconds": report.get("total_seconds"),
            "shown_in": "the diffLX window, as the newest image of the open creation",
        }
        if (report.get("structure") or {}).get("note"):
            summary["note"] = report["structure"]["note"]
        content.append(TextContent(type="text", text=json.dumps(summary, indent=1)))
        return content

    async def follow(job_id: str, ctx: Context | None, budget: float) -> list:
        status = "queued"
        phase = "Waiting to start"
        async for name, payload in link.events(job_id, budget):
            if name == "queued":
                phase = "Waiting for other images to finish" if (payload.get("position") or 1) > 1 else "Starting"
            elif name == "loading":
                phase = f"Loading {payload.get('component') or 'the model'}"
            elif name == "step":
                status = "running"
                step, total = payload.get("step") or 0, payload.get("total") or 0
                phase = f"Step {step} of {total}"
                if ctx is not None and total:
                    await ctx.report_progress(step, total, phase)
                continue
            elif name == "decoding":
                phase = "Finishing"
            elif name == "done":
                job = await link.request("GET", f"/v1/jobs/{job_id}")
                return await finished(job_id, {**(job.get("report") or {}), **(payload.get("report") or {}),
                                               "model": job.get("model")}, payload.get("result_ids") or job["result_ids"])
            elif name == "error":
                raise ToolError(payload.get("message") or "The image failed.")
            elif name == "cancelled":
                raise ToolError("The image was cancelled (in diffLX or with cancel_image).")
        return [TextContent(type="text", text=json.dumps({
            "status": status if status != "queued" else "waiting",
            "job_id": job_id,
            "progress": phase,
            "next": "Not finished yet. Call wait_for_image with this job_id.",
        }, indent=1))]

    async def start(ctx: Context | None, **job) -> list:
        submitted = await link.request("POST", "/v1/external/jobs", json={**job, "client": client_label(ctx)})
        return await follow(submitted["id"], ctx, WAIT_SECONDS)

    @mcp.tool(annotations=ToolAnnotations(title="Make an image", readOnlyHint=False, openWorldHint=False))
    async def generate_image(
        prompt: Prompt,
        aspect_ratio: Annotated[Literal["square", "landscape", "portrait"] | None, Field(
            description="square 1024×1024, landscape 1216×832, portrait 832×1216. Ignored when size is set.")] = None,
        size: Annotated[str | None, Field(description="Exact size as WIDTHxHEIGHT, e.g. 1344x768.")] = None,
        model: Model = None,
        seed: Seed = None,
        layout: Layout = None,
        ctx: Context | None = None,
    ) -> list:
        """Make a new image from a prompt, on this Mac. Returns the image when it is ready within about 40 seconds,
        else a job_id for wait_for_image. It also appears live in the diffLX window."""
        return await start(ctx, operation="image.generate", prompt=prompt, model=model, seed=seed, layout=layout,
                           size=size or ASPECTS.get(aspect_ratio or "", None))

    @mcp.tool(annotations=ToolAnnotations(title="Edit an image", readOnlyHint=False, openWorldHint=False))
    async def edit_image(
        prompt: Annotated[str, Field(description="What to change, as a full instruction, e.g. \"Make the sky a warm sunset; keep everything else.\"")],
        image: Annotated[str, Field(description="The image to change: a result_id, its number in diffLX (\"image 3\"), or an absolute file path.")],
        references: Annotated[list[str] | None, Field(description="Up to 3 more images to use as references (same forms as image).")] = None,
        model: Model = None,
        seed: Seed = None,
        ctx: Context | None = None,
    ) -> list:
        """Edit an existing image, on this Mac. Returns the new version when it is ready within about 40 seconds,
        else a job_id for wait_for_image. It also appears live in the diffLX window."""
        inputs = [await resolve_image(image)] + [await resolve_image(r) for r in (references or [])[:3]]
        return await start(ctx, operation="image.edit", prompt=prompt, model=model, seed=seed, inputs=inputs)

    @mcp.tool(annotations=ToolAnnotations(title="Wait for an image", readOnlyHint=True, openWorldHint=False))
    async def wait_for_image(
        job_id: Annotated[str, Field(description="The job_id from generate_image or edit_image.")],
        ctx: Context | None = None,
    ) -> list:
        """Wait up to about 40 seconds for an image job. Returns the image when done, else its progress (call again)."""
        return await follow(job_id.strip(), ctx, WAIT_SECONDS)

    @mcp.tool(annotations=ToolAnnotations(title="Cancel an image", readOnlyHint=False, destructiveHint=False,
                                          openWorldHint=False))
    async def cancel_image(job_id: Annotated[str, Field(description="The job_id to stop.")]) -> str:
        """Stop an image job that is still running; frees its memory."""
        job = await link.request("DELETE", f"/v1/jobs/{job_id.strip()}")
        return f"Job {job_id} is {job.get('status', 'cancelled')}."

    @mcp.tool(annotations=ToolAnnotations(title="Show an image", readOnlyHint=True, openWorldHint=False))
    async def get_image(
        image: Annotated[str, Field(description="A result_id, an image number in diffLX (\"image 3\").")],
    ) -> list:
        """Look at an image diffLX made or holds: a preview, its file path, and the prompt and settings it was made with."""
        rid = await resolve_image(image)
        png = await link.request("GET", f"/v1/results/{rid}", timeout=60)
        try:
            meta = await link.request("GET", f"/v1/results/{rid}/meta")
        except ToolError:
            meta = {}
        info = {"result_id": rid, "path": str(paths.results_dir() / f"{rid}.png"),
                **{k: meta.get(k) for k in ("prompt", "model", "seed", "width", "height") if meta.get(k) is not None}}
        return [Image(data=_preview(png), format="jpeg"), TextContent(type="text", text=json.dumps(info, indent=1))]

    @mcp.tool(annotations=ToolAnnotations(title="See what is selected in diffLX", readOnlyHint=True, openWorldHint=False))
    async def get_selection() -> str:
        """What the user has open in the diffLX window: the creation and its images (with the version they picked),
        images attached in the message box (e.g. marked with Crop / Draw) and layout boxes they drew."""
        state = await ui_state()
        if not state.get("connected"):
            return json.dumps({"connected": False, "note": "The diffLX window has not reported yet. Try again in a moment."})
        state.pop("models", None)
        return json.dumps(state, indent=1)

    @mcp.tool(annotations=ToolAnnotations(title="List image models", readOnlyHint=True, openWorldHint=False))
    async def list_models() -> str:
        """The image models downloaded on this Mac, what each can do, and the ones chosen in diffLX."""
        listed = (await link.request("GET", "/v1/models")).get("data") or []
        state = await ui_state()
        models = [
            {
                "id": m["id"],
                "name": m.get("name"),
                "can": sorted(op for op in (m.get("capabilities") or {}) if op in ("image.generate", "image.edit")),
                "max_reference_images": m.get("max_references"),
                "takes_layout": bool(m.get("prompt_format")),
                "fits_this_mac": m.get("fits_this_mac"),
            }
            for m in listed if m.get("downloaded")
        ]
        return json.dumps({"models": models, "chosen_in_difflx": state.get("models") or {}}, indent=1)

    return mcp


def run() -> None:
    # stdout carries the protocol: logs go to stderr only.
    logging.basicConfig(level=logging.WARNING, stream=__import__("sys").stderr)
    logging.getLogger().setLevel(logging.WARNING)  # the CLI set INFO; per-request httpx lines are noise here
    build_server().run("stdio")
