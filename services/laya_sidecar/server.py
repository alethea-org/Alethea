"""Alethea internal Laya sidecar (#524): local typed decisions, no text leaves the host.

`POST /v1/tasks/<task>` answers one decision task with the checkpoint configured for it
(`tasks.TASKS`). Each task loads its own checkpoint in the background at startup, so a
second task (speaker roles, #527) is one more entry in `TASKS` and one more environment
variable, served by the same process, auth and inference gate.
"""
import argparse
import hmac
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from services.laya_sidecar.tasks import TASKS, TaskInputError, trigger_condition

MAX_BODY_BYTES = 256 * 1024
# A trigger match runs inside the patient's reply path with a ~5 s client timeout,
# so a request waits at most this long for the inference slot, then fails fast.
GATE_WAIT_SECONDS = 2.0
TASK_PREFIX = "/v1/tasks/"


def create_laya_predictor(checkpoint, device=None):
    import laya

    agent = laya.Agent(checkpoint, device=device)

    def predict(state, questions):
        return agent.predict(state, questions)["answers"]

    return predict


def reranker_predictor(scorer):
    """Adapts a `(message, conditions) -> [p]` scorer to the Laya `predict(state, questions)` shape."""

    def predict(state, questions):
        ids = list(questions)
        probabilities = scorer(state, [trigger_condition(questions[qid]) for qid in ids])
        return {qid: {"noul": p} for qid, p in zip(ids, probabilities)}

    return predict


def create_reranker_predictor(checkpoint, device=None):
    from services.laya_sidecar.reranker import RerankerScorer

    return reranker_predictor(RerankerScorer(checkpoint, device))


PREDICTOR_BACKENDS = {"laya": create_laya_predictor, "reranker": create_reranker_predictor}


class TaskRuntime:
    """One loaded predictor per configured task, behind a single inference gate."""

    def __init__(self, task_checkpoints, predictor_factory, load_in_background=False,
                 on_load_failure=None, gate_wait=GATE_WAIT_SECONDS):
        self.inference_gate = threading.BoundedSemaphore(value=1)
        self.gate_wait = gate_wait
        self.predictors = {}
        self.loaded = threading.Event()
        self.on_load_failure = on_load_failure
        if load_in_background:
            threading.Thread(target=self._load, args=(task_checkpoints, predictor_factory),
                             daemon=True).start()
        else:
            self._load(task_checkpoints, predictor_factory)

    def _load(self, task_checkpoints, predictor_factory):
        failed = False
        try:
            for task, checkpoint in task_checkpoints.items():
                self.predictors[task] = predictor_factory(checkpoint)
        except BaseException:
            failed = True
            self.predictors = {}
        finally:
            self.loaded.set()
        if failed and self.on_load_failure is not None:
            self.on_load_failure()

    def ready(self):
        return self.loaded.is_set() and bool(self.predictors)

    def run(self, task, body):
        spec = TASKS.get(task)
        if spec is None or (self.ready() and task not in self.predictors):
            raise UnknownTask()
        state, questions, ids = spec["build"](body)
        if not self.ready() or task not in self.predictors:
            raise ModelUnavailable("model_loading")
        if not self.inference_gate.acquire(timeout=self.gate_wait):
            raise ModelBusy()
        try:
            answers = self.predictors[task](state, questions)
            return spec["parse"](answers, ids)
        except Exception as error:
            raise ModelUnavailable("model_unavailable") from error
        finally:
            self.inference_gate.release()


class UnknownTask(Exception):
    pass


class ModelBusy(Exception):
    pass


class ModelUnavailable(Exception):
    def __init__(self, code):
        super().__init__(code)
        self.code = code


class LayaHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 16

    def __init__(self, server_address, runtime, auth_token=None):
        self.runtime = runtime
        self.auth_token = auth_token or None
        super().__init__(server_address, LayaRequestHandler)


class LayaRequestHandler(BaseHTTPRequestHandler):
    server_version = "AletheaLayaSidecar/1"

    def do_GET(self):
        runtime = self.server.runtime
        if self.path == "/health/live":
            self.send_json(200, {"status": "ok"})
        elif self.path == "/health/ready":
            if not runtime.loaded.is_set():
                self.send_error_json(503, "model_loading", "Model is loading")
            elif not runtime.ready():
                self.send_error_json(503, "model_unavailable", "Model is unavailable")
            else:
                self.send_json(200, {"status": "ready", "tasks": sorted(runtime.predictors)})
        else:
            self.send_error_json(404, "not_found", "Endpoint not found")

    def do_POST(self):
        if not self.path.startswith(TASK_PREFIX):
            self.send_error_json(404, "not_found", "Endpoint not found")
            return
        task = self.path[len(TASK_PREFIX):]
        if not self.authorized():
            self.send_error_json(401, "unauthorized", "Missing or invalid bearer token")
            return
        payload = self.read_json_body()
        if payload is None:
            return
        try:
            result = self.server.runtime.run(task, payload)
            self.send_json(200, dict(result, task=task, version="v1"))
        except UnknownTask:
            self.send_error_json(404, "unknown_task", "Task is not served")
        except TaskInputError as error:
            self.send_error_json(422, error.code, "Request does not match the task contract")
        except ModelBusy:
            self.send_error_json(503, "busy", "Model is busy")
        except ModelUnavailable as error:
            self.send_error_json(503, error.code, "Model is unavailable")

    def authorized(self):
        token = self.server.auth_token
        if token is None:
            return True
        expected = f"Bearer {token}".encode("utf-8")
        provided = (self.headers.get("Authorization") or "").encode("utf-8")
        return hmac.compare_digest(provided, expected)

    def read_json_body(self):
        try:
            length = int(self.headers.get("Content-Length"))
        except (TypeError, ValueError):
            self.send_error_json(400, "invalid_content_length", "Content-Length is required")
            return None
        if length < 1:
            self.send_error_json(400, "invalid_json", "JSON body is required")
            return None
        if length > MAX_BODY_BYTES:
            self.send_error_json(413, "body_too_large", "Request body is too large")
            return None
        try:
            return json.loads(self.rfile.read(length))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self.send_error_json(400, "invalid_json", "Request body must be valid JSON")
            return None

    def send_error_json(self, status, code, message):
        self.send_json(status, {"error": {"code": code, "message": message}})

    def send_json(self, status, payload):
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, _format, *_args):
        # Never log request paths, inputs or bodies from clinical traffic.
        return


def resolve_task_checkpoints(environ):
    checkpoints = {}
    for task, spec in TASKS.items():
        value = environ.get(spec["checkpoint_env"], "").strip()
        if value:
            checkpoints[task] = value
    if not checkpoints:
        names = ", ".join(spec["checkpoint_env"] for spec in TASKS.values())
        raise SystemExit("no task checkpoint configured (set at least one of: %s)" % names)
    return checkpoints


def resolve_task_backends(environ):
    """Model family per task: `laya` (default) or `reranker` (only `trigger_match` has one)."""
    backends = {}
    for task, spec in TASKS.items():
        value = environ.get(spec["backend_env"], "").strip() or "laya"
        if value not in PREDICTOR_BACKENDS:
            raise SystemExit("%s must be one of: %s" % (spec["backend_env"], ", ".join(PREDICTOR_BACKENDS)))
        backends[task] = value
    return backends


def resolve_auth_token(environ):
    # Fail closed, like the emotion sidecar: no token means no inference unless local use opts out.
    token = environ.get("SIDECAR_AUTH_TOKEN", "").strip()
    if token:
        return token
    if environ.get("SIDECAR_AUTH_DISABLED") == "true":
        return None
    raise SystemExit("SIDECAR_AUTH_TOKEN is required (set SIDECAR_AUTH_DISABLED=true for local use)")


def create_server(host, port, task_checkpoints, predictor_factory, auth_token=None,
                  load_in_background=False, on_load_failure=None, gate_wait=GATE_WAIT_SECONDS):
    runtime = TaskRuntime(task_checkpoints, predictor_factory, load_in_background=load_in_background,
                          on_load_failure=on_load_failure, gate_wait=gate_wait)
    return LayaHTTPServer((host, port), runtime, auth_token)


def exit_after_load_failure():
    sys.stderr.write("laya checkpoint failed to load; exiting\n")
    sys.stderr.flush()
    os._exit(1)


def main():
    parser = argparse.ArgumentParser(description="Alethea internal Laya sidecar")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8090)
    args = parser.parse_args()
    device = os.environ.get("LAYA_DEVICE") or None
    checkpoints = resolve_task_checkpoints(os.environ)
    backends = resolve_task_backends(os.environ)
    backend_by_checkpoint = {checkpoint: backends[task] for task, checkpoint in checkpoints.items()}
    server = create_server(
        args.host, args.port, checkpoints,
        lambda checkpoint: PREDICTOR_BACKENDS[backend_by_checkpoint[checkpoint]](checkpoint, device),
        auth_token=resolve_auth_token(os.environ), load_in_background=True,
        on_load_failure=exit_after_load_failure,
    )
    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
