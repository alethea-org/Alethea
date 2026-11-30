"""Cross-encoder scorer shared by the sidecar and `training/eval_trigger.py` (#524, round 4).

A Hugging Face sequence classifier with one logit (fine-tuned by `training/train_reranker.py`)
reads (condition, message) and returns the sigmoid of its logit. Serving and evaluation use
this same function, so the served probabilities are the measured ones.
"""

MAX_LEN = 160


class RerankerScorer:
    def __init__(self, checkpoint, device=None, max_len=MAX_LEN):
        import torch
        from transformers import AutoModelForSequenceClassification, AutoTokenizer

        self.torch = torch
        self.device = device or "cpu"
        self.tokenizer = AutoTokenizer.from_pretrained(checkpoint)
        self.model = AutoModelForSequenceClassification.from_pretrained(checkpoint).to(self.device).eval()
        self.max_len = max_len

    def __call__(self, message, conditions):
        encoded = self.tokenizer(list(conditions), [message] * len(conditions), padding=True, truncation=True,
                                 max_length=self.max_len, return_tensors="pt").to(self.device)
        with self.torch.no_grad():
            logits = self.model(**encoded).logits.squeeze(-1)
        return [float(p) for p in self.torch.sigmoid(logits).cpu()]
