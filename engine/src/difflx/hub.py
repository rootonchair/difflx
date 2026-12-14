"""What links other agents (over MCP) with the app's window.

- The app keeps `ui_state` up to date: the open creation, its images, what is attached in the message box
  (Crop / Draw results) and the layout boxes. The MCP server reads it for `get_selection`.
- Jobs that another agent starts are announced on the activity feed. The app follows it and shows each
  job in its window as it runs, like one of its own.
"""

from __future__ import annotations

import asyncio
import threading
import time
from typing import Any

from difflx.engine import Engine, RequestError
from difflx.workflow import WorkflowError, WorkflowPlan

OPERATIONS = ("image.generate", "image.edit")
MAX_INPUTS = 4


class Hub:
    def __init__(self, engine: Engine):
        self.engine = engine
        self._lock = threading.Lock()
        self._ui_state: dict[str, Any] = {}
        self._ui_updated = 0.0
        # Every external job of this engine run, oldest first: a window that connects late still shows them.
        self._external: list[dict] = []
        self._subscribers: list[tuple[asyncio.AbstractEventLoop, asyncio.Queue]] = []

    # -- the app's selection ----------------------------------------------------------------------
    def set_ui_state(self, state: dict) -> None:
        if not isinstance(state, dict):
            raise RequestError("invalid_request", "Send the window's state as a JSON object.", 422)
        with self._lock:
            self._ui_state = state
            self._ui_updated = time.time()

    def ui_state(self) -> dict:
        with self._lock:
            if not self._ui_updated:
                return {"connected": False}
            return {"connected": True, "updated": self._ui_updated, **self._ui_state}

    def _chosen_model(self, operation: str) -> str | None:
        """The model picked in the app's menu for this kind of job, when it is not Auto."""
        with self._lock:
            chosen = (self._ui_state.get("models") or {}).get(operation)
        if isinstance(chosen, str) and chosen and chosen != "auto" and chosen in self.engine.registry:
            return chosen
        return None

    # -- jobs from other agents -------------------------------------------------------------------
    def submit_external(self, body: dict) -> dict:
        """Start an image for another agent. Same checks as the app's own jobs (memory, models)."""
        if not isinstance(body, dict):
            raise RequestError("invalid_request", "Send the job as a JSON object.", 422)
        operation = str(body.get("operation") or "image.generate")
        if operation not in OPERATIONS:
            raise RequestError("unsupported_operation", f"Use one of: {', '.join(OPERATIONS)}.", 422)
        prompt = str(body.get("prompt") or "").strip()
        if not prompt:
            raise RequestError("invalid_prompt", "The prompt is empty.", 422)
        inputs = [str(i) for i in body.get("inputs") or [] if str(i).strip()]
        if operation == "image.edit" and not inputs:
            raise RequestError("missing_image", "An edit needs the image to change.", 422)
        if operation == "image.generate" and inputs:
            raise RequestError("unexpected_input", "A new image takes no input images; use an edit.", 422)
        if len(inputs) > MAX_INPUTS:
            raise RequestError("too_many_images", f"Send at most {MAX_INPUTS} images.", 422)
        for rid in inputs:
            try:
                self.engine.results.path(rid)
            except KeyError:
                raise RequestError("image_not_found", f"No image with id {rid}.", 404) from None
        model = str(body["model"]) if body.get("model") and body["model"] != "auto" else self._chosen_model(operation)
        if model and model not in self.engine.registry:
            raise RequestError("model_not_found", f"Unknown model '{model}'. list_models names the ones on this Mac.", 404)
        parameters: dict[str, Any] = {}
        if body.get("size"):
            parameters["size"] = str(body["size"])
        if body.get("seed") is not None:
            parameters["seed"] = int(body["seed"])
        if body.get("layout") is not None:
            parameters["layout"] = body["layout"]
        client = str(body.get("client") or "Another app")[:60]
        plan = {
            "steps": [{
                "operation": operation,
                "executor": model,
                "inputs": [{"id": rid, "role": "source" if i == 0 else "reference", "order": i}
                           for i, rid in enumerate(inputs)],
                # The other agent writes the prompt itself: used as it is, never rewritten.
                "prompt": {"user": prompt, "positive": prompt, "enhancement_mode": "off", "compiler": "mcp"},
                "parameters": parameters,
            }],
            "route": {"intent": operation, "router": f"mcp:{client}"},
        }
        try:
            job = self.engine.submit_workflow(WorkflowPlan.from_dict(plan))
        except WorkflowError as exc:
            raise RequestError(exc.code, str(exc), 422) from exc
        announcement = {
            "job_id": job.id,
            "client": client,
            "operation": operation,
            "prompt": prompt,
            "model": job.model_id,
            "size": f"{job.request.width}x{job.request.height}",
            "seed": job.request.seed,
            "inputs": inputs,
            "layout": parameters.get("layout"),
            "created": job.created,
        }
        self._announce(announcement)
        return {**job.as_dict(), "announcement": announcement}

    def _announce(self, announcement: dict) -> None:
        with self._lock:
            self._external.append(announcement)
            subscribers = list(self._subscribers)
        for loop, q in subscribers:
            loop.call_soon_threadsafe(q.put_nowait, announcement)

    def subscribe(self) -> asyncio.Queue:
        loop = asyncio.get_running_loop()
        q: asyncio.Queue = asyncio.Queue()
        with self._lock:
            for item in self._external:
                q.put_nowait(item)
            self._subscribers.append((loop, q))
        return q

    def unsubscribe(self, q: asyncio.Queue) -> None:
        with self._lock:
            self._subscribers = [(l, s) for (l, s) in self._subscribers if s is not q]
