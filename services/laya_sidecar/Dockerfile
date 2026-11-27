FROM python:3.12.8-slim-bookworm

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HF_HOME=/home/sidecar/.cache/huggingface \
    LAYA_DEVICE=cpu

RUN useradd --create-home --uid 10001 sidecar \
    && install --directory --owner=sidecar --group=sidecar "$HF_HOME" /models

WORKDIR /app
COPY requirements.txt ./
RUN python -m pip install --no-cache-dir --requirement requirements.txt

# The fine-tuned checkpoint is not baked into the image: mount it at /models
# (see README.md, "Reproducing the checkpoint") and point
# LAYA_TRIGGER_MATCH_CHECKPOINT at it.
COPY --chown=sidecar:sidecar . ./services/laya_sidecar/
USER sidecar

EXPOSE 8090
HEALTHCHECK --interval=30s --timeout=5s --start-period=120s --retries=5 \
  CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8090/health/ready', timeout=2)"]

CMD ["python", "-m", "services.laya_sidecar.server", "--host", "0.0.0.0", "--port", "8090"]
