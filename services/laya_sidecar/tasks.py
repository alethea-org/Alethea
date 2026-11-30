"""Decision tasks the Laya sidecar serves (#524, S8).

A task owns three things: the checkpoint that answers it, how its request becomes a Laya
state plus questions, and how the Laya answers become the response. Training and evaluation
import the same builders, so the model is trained on exactly the prompt it is served with.

Only `trigger_match` exists today. A second task (speaker roles, #527) is added by writing
its builder and registering it in `TASKS`; the HTTP route, auth and inference gate are shared.
"""

MAX_CANDIDATES = 32
MAX_TEXT_BYTES = 4096
MAX_CONDITION_BYTES = 1024

TRIGGER_INSTRUCTIONS = "¿El mensaje del paciente cumple esta condición? {condition}"


class TaskInputError(ValueError):
    """The request body does not fit the task's contract; `code` is the stable error."""

    def __init__(self, code):
        super().__init__(code)
        self.code = code


def trigger_question(condition, template=None):
    """The Noul question for one condition; `template` lets training compare prompt wordings."""
    return {"type": "noul", "instructions": (template or TRIGGER_INSTRUCTIONS).format(condition=condition)}


def trigger_condition(question):
    """The condition inside a `trigger_question` built with the default template (reranker input)."""
    prefix, suffix = TRIGGER_INSTRUCTIONS.split("{condition}")
    text = question["instructions"]
    if not (text.startswith(prefix) and text.endswith(suffix)):
        raise ValueError("question was not built with TRIGGER_INSTRUCTIONS")
    return text[len(prefix):len(text) - len(suffix)]


def trigger_state(message):
    """The Laya state for one patient burst.

    Recent conversation context (#493) is not part of the trained prompt yet; when it is,
    it joins the state here and the training script picks it up through this function.
    """
    return message


def _bounded_text(value, limit, code):
    if not isinstance(value, str) or not value.strip():
        raise TaskInputError(code)
    if len(value.encode("utf-8")) > limit:
        raise TaskInputError(code)
    return value


def build_trigger_match(body):
    """`{message, candidates: [{id, condition}], context?: []}` -> (state, questions, ids)."""
    if not isinstance(body, dict):
        raise TaskInputError("invalid_body")
    message = _bounded_text(body.get("message"), MAX_TEXT_BYTES, "invalid_message")
    context = body.get("context", [])
    if not isinstance(context, list):
        raise TaskInputError("invalid_context")
    if context:
        # The checkpoint was not trained with context; answering with it would be uncalibrated.
        raise TaskInputError("context_not_supported")
    candidates = body.get("candidates")
    if not isinstance(candidates, list) or not candidates or len(candidates) > MAX_CANDIDATES:
        raise TaskInputError("invalid_candidates")
    questions = {}
    ids = []
    for index, candidate in enumerate(candidates):
        if not isinstance(candidate, dict):
            raise TaskInputError("invalid_candidates")
        candidate_id = candidate.get("id")
        if not isinstance(candidate_id, str) or not candidate_id or candidate_id in ids:
            raise TaskInputError("invalid_candidates")
        condition = _bounded_text(candidate.get("condition"), MAX_CONDITION_BYTES, "invalid_candidates")
        # Positional question ids keep caller ids out of the model input.
        questions["c%d" % index] = trigger_question(condition)
        ids.append(candidate_id)
    return trigger_state(message), questions, ids


def parse_trigger_match(answers, ids):
    """Laya answers -> `{"probabilities": {id: p}}`; a missing or invalid answer is an error."""
    probabilities = {}
    for index, candidate_id in enumerate(ids):
        answer = answers.get("c%d" % index) if isinstance(answers, dict) else None
        value = answer.get("noul") if isinstance(answer, dict) else None
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not 0.0 <= value <= 1.0:
            raise ValueError("invalid_model_answer")
        probabilities[candidate_id] = float(value)
    return {"probabilities": probabilities}


TASKS = {
    "trigger_match": {
        "build": build_trigger_match,
        "parse": parse_trigger_match,
        "checkpoint_env": "LAYA_TRIGGER_MATCH_CHECKPOINT",
        "backend_env": "LAYA_TRIGGER_MATCH_BACKEND",
    },
}
