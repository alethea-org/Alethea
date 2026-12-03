import json
import threading
import unittest
import urllib.error
import urllib.request

from services.laya_sidecar.server import (
    create_server, reranker_predictor, resolve_auth_token, resolve_task_backends, resolve_task_checkpoints,
)
from services.laya_sidecar.tasks import MAX_CANDIDATES, TASKS, TRIGGER_INSTRUCTIONS


class FakePredictor:
    def __init__(self, answers=None, error=None, gate=None):
        self.calls = []
        self.answers = answers
        self.error = error
        self.gate = gate

    def __call__(self, state, questions):
        self.calls.append((state, questions))
        if self.gate is not None:
            self.gate.wait(timeout=2)
        if self.error is not None:
            raise self.error
        if self.answers is not None:
            return self.answers
        return {qid: {"noul": 0.9 if i == 0 else 0.1} for i, qid in enumerate(questions)}


class RunningServer:
    def __init__(self, predictor, task_checkpoints=None, **options):
        checkpoints = task_checkpoints or {"trigger_match": "/ckpt/trigger"}
        self.loaded_from = []

        def factory(checkpoint):
            self.loaded_from.append(checkpoint)
            if isinstance(predictor, Exception):
                raise predictor
            return predictor

        self.server = create_server("127.0.0.1", 0, checkpoints, factory, **options)
        self.thread = threading.Thread(target=lambda: self.server.serve_forever(poll_interval=0.01), daemon=True)
        self.thread.start()
        host, port = self.server.server_address
        self.base_url = f"http://{host}:{port}"

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)

    def request(self, path, payload=None, headers=None):
        data = None if payload is None else json.dumps(payload).encode("utf-8")
        request = urllib.request.Request(self.base_url + path, data=data, headers=headers or {})
        if data is not None:
            request.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(request, timeout=5) as response:
                return response.status, json.loads(response.read())
        except urllib.error.HTTPError as error:
            return error.code, json.loads(error.read())


BODY = {
    "message": "Ayer me peleé con mi vieja.",
    "context": [],
    "candidates": [
        {"id": "trig-1", "condition": "Discusión con la madre"},
        {"id": "trig-2", "condition": "Problemas para dormir"},
    ],
}


class TriggerMatchTest(unittest.TestCase):
    def setUp(self):
        self.predictor = FakePredictor()
        self.server = RunningServer(self.predictor)

    def tearDown(self):
        self.server.close()

    def test_returns_probability_per_candidate_id(self):
        status, body = self.server.request("/v1/tasks/trigger_match", BODY)
        self.assertEqual(status, 200)
        self.assertEqual(body["probabilities"], {"trig-1": 0.9, "trig-2": 0.1})
        self.assertEqual(body["task"], "trigger_match")

    def test_sends_trained_prompt_without_caller_ids(self):
        self.server.request("/v1/tasks/trigger_match", BODY)
        state, questions = self.predictor.calls[0]
        self.assertEqual(state, "Ayer me peleé con mi vieja.")
        self.assertEqual(questions, {
            "c0": {"type": "noul", "instructions": TRIGGER_INSTRUCTIONS.format(condition="Discusión con la madre")},
            "c1": {"type": "noul", "instructions": TRIGGER_INSTRUCTIONS.format(condition="Problemas para dormir")},
        })

    def test_rejects_context_until_the_model_is_trained_with_it(self):
        status, body = self.server.request("/v1/tasks/trigger_match", dict(BODY, context=["hola"]))
        self.assertEqual((status, body["error"]["code"]), (422, "context_not_supported"))
        self.assertEqual(self.predictor.calls, [])

    def test_rejects_invalid_candidates(self):
        for candidates in ([], [{"id": "a"}], [{"id": "a", "condition": "x"}, {"id": "a", "condition": "y"}],
                           [{"id": str(i), "condition": "x"} for i in range(MAX_CANDIDATES + 1)]):
            status, body = self.server.request("/v1/tasks/trigger_match", dict(BODY, candidates=candidates))
            self.assertEqual((status, body["error"]["code"]), (422, "invalid_candidates"), candidates)

    def test_rejects_empty_message(self):
        status, body = self.server.request("/v1/tasks/trigger_match", dict(BODY, message=" "))
        self.assertEqual((status, body["error"]["code"]), (422, "invalid_message"))

    def test_unknown_task_is_404(self):
        status, body = self.server.request("/v1/tasks/speaker_roles", BODY)
        self.assertEqual((status, body["error"]["code"]), (404, "unknown_task"))

    def test_ready_lists_served_tasks(self):
        self.assertEqual(self.server.request("/health/ready"), (200, {"status": "ready", "tasks": ["trigger_match"]}))
        self.assertEqual(self.server.loaded_from, ["/ckpt/trigger"])


class FailureTest(unittest.TestCase):
    def test_invalid_model_answer_is_503(self):
        server = RunningServer(FakePredictor(answers={"c0": {"noul": 1.7}}))
        try:
            status, body = server.request("/v1/tasks/trigger_match", BODY)
            self.assertEqual((status, body["error"]["code"]), (503, "model_unavailable"))
        finally:
            server.close()

    def test_predictor_exception_is_503(self):
        server = RunningServer(FakePredictor(error=RuntimeError("boom")))
        try:
            status, body = server.request("/v1/tasks/trigger_match", BODY)
            self.assertEqual((status, body["error"]["code"]), (503, "model_unavailable"))
        finally:
            server.close()

    def test_predictor_error_never_echoes_patient_text(self):
        secret = "Mi vieja me pegó ayer, llamame al 11 5555 5555"
        server = RunningServer(FakePredictor(error=RuntimeError(secret)))
        try:
            request = urllib.request.Request(
                server.base_url + "/v1/tasks/trigger_match",
                data=json.dumps(dict(BODY, message=secret)).encode("utf-8"),
                headers={"Content-Type": "application/json"},
            )
            with self.assertRaises(urllib.error.HTTPError) as raised:
                urllib.request.urlopen(request, timeout=5)
            raw = raised.exception.read().decode("utf-8")
            raised.exception.close()
            self.assertEqual(raised.exception.code, 503)
            self.assertNotIn(secret, raw)
            self.assertNotIn("5555", raw)
        finally:
            server.close()

    def test_load_failure_reports_unavailable_and_calls_hook(self):
        failures = []
        server = RunningServer(RuntimeError("no weights"), on_load_failure=lambda: failures.append(1))
        try:
            self.assertEqual(server.request("/health/ready")[0], 503)
            status, body = server.request("/v1/tasks/trigger_match", BODY)
            self.assertEqual((status, body["error"]["code"]), (503, "model_loading"))
            self.assertEqual(failures, [1])
        finally:
            server.close()

    def test_busy_when_inference_slot_stays_taken(self):
        gate = threading.Event()
        server = RunningServer(FakePredictor(gate=gate), gate_wait=0.05)
        try:
            first = threading.Thread(target=lambda: server.request("/v1/tasks/trigger_match", BODY))
            first.start()
            for _ in range(100):
                if server.server.runtime.inference_gate._value == 0:
                    break
                threading.Event().wait(0.01)
            status, body = server.request("/v1/tasks/trigger_match", BODY)
            self.assertEqual((status, body["error"]["code"]), (503, "busy"))
            gate.set()
            first.join(timeout=2)
        finally:
            server.close()


class AuthAndConfigTest(unittest.TestCase):
    def test_requires_bearer_token_for_tasks_only(self):
        server = RunningServer(FakePredictor(), auth_token="secret")
        try:
            self.assertEqual(server.request("/v1/tasks/trigger_match", BODY)[0], 401)
            self.assertEqual(server.request("/health/live")[0], 200)
            ok = server.request("/v1/tasks/trigger_match", BODY, {"Authorization": "Bearer secret"})
            self.assertEqual(ok[0], 200)
        finally:
            server.close()

    def test_auth_token_fails_closed(self):
        with self.assertRaises(SystemExit):
            resolve_auth_token({})
        self.assertIsNone(resolve_auth_token({"SIDECAR_AUTH_DISABLED": "true"}))
        self.assertEqual(resolve_auth_token({"SIDECAR_AUTH_TOKEN": " t "}), "t")

    def test_auth_token_missing_blank_or_loosely_disabled_raises(self):
        for environ in ({}, {"SIDECAR_AUTH_TOKEN": "   "}, {"SIDECAR_AUTH_DISABLED": "1"}):
            with self.assertRaises(SystemExit, msg=environ):
                resolve_auth_token(environ)

    def test_backend_per_task_defaults_to_laya_and_accepts_reranker(self):
        self.assertEqual(resolve_task_backends({}), {"trigger_match": "laya"})
        self.assertEqual(resolve_task_backends({"LAYA_TRIGGER_MATCH_BACKEND": " reranker "}),
                         {"trigger_match": "reranker"})

    def test_unknown_backend_fails_boot(self):
        with self.assertRaises(SystemExit):
            resolve_task_backends({"LAYA_TRIGGER_MATCH_BACKEND": "bert"})

    def test_reranker_predictor_scores_each_condition_against_the_message(self):
        seen = []

        def scorer(message, conditions):
            seen.append((message, conditions))
            return [0.8, 0.05]

        predict = reranker_predictor(scorer)
        state, questions, ids = TASKS["trigger_match"]["build"](BODY)
        answers = predict(state, questions)
        self.assertEqual(seen, [(BODY["message"], ["Discusión con la madre", "Problemas para dormir"])])
        self.assertEqual(TASKS["trigger_match"]["parse"](answers, ids),
                         {"probabilities": {"trig-1": 0.8, "trig-2": 0.05}})

    def test_checkpoint_per_task_from_environment(self):
        self.assertEqual(resolve_task_checkpoints({"LAYA_TRIGGER_MATCH_CHECKPOINT": "/m/t"}), {"trigger_match": "/m/t"})
        with self.assertRaises(SystemExit):
            resolve_task_checkpoints({})


if __name__ == "__main__":
    unittest.main()
