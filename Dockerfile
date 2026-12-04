FROM python:3.11.18-alpine3.24@sha256:7fbad8e4652eae0186429a6f26cf5b23e27e8c6fd7ac4d0cfd7a6988cdeea1e1 AS builder

WORKDIR /app

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1

# Dependencies go into a pip-free virtualenv so only the app's own packages are shipped;
# the builder's pip is replaced first with a pinned, hash-checked release so no vulnerable
# or unverified installer touches the downloads
COPY requirements-build.txt .
RUN python -m pip install --require-hashes --no-deps -r requirements-build.txt \
 && python -m venv --without-pip /opt/venv

# requirements.txt is a fully pinned, hashed lock: pip rejects any package or file that doesn't match it
COPY requirements.txt .
# --only-binary keeps the build compiler-free: every package must ship a prebuilt musl wheel
RUN pip --python /opt/venv/bin/python install --require-hashes --no-deps --only-binary=:all: -r requirements.txt

FROM python:3.11.18-alpine3.24@sha256:7fbad8e4652eae0186429a6f26cf5b23e27e8c6fd7ac4d0cfd7a6988cdeea1e1 AS runner

WORKDIR /app

# Fault simulation stays off unless a local/isolated environment overrides it
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PATH="/opt/venv/bin:$PATH" \
    DEMO_API_FAULT_SIMULATION_ENABLED=false

# The base image can lag behind Alpine security fixes, so OS packages are upgraded at build
# time. Trade-off: a later rebuild of the same commit may pick up newer patch releases.
RUN apk upgrade --no-cache

# Packaging tools are not needed at runtime: removing pip and setuptools (which vendors
# wheel and jaraco.context) drops their CVEs and leaves no installer inside the container
RUN python -m pip uninstall -y pip setuptools wheel \
 && rm -rf /usr/local/lib/python3.11/ensurepip /usr/local/bin/pip*

COPY --from=builder /opt/venv /opt/venv

# Code stays root-owned so the non-root runtime user can read but not modify it
COPY applications/demo-api/app ./app

# Fixed numeric UID/GID: Kubernetes' runAsNonRoot can only verify a numeric USER, and the
# pod's runAsUser/runAsGroup/fsGroup can match these exact IDs
RUN addgroup -g 10001 appuser \
 && adduser -D -H -g "" -u 10001 -G appuser appuser
USER 10001:10001

EXPOSE 8000

HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://localhost:8000/healthz')" || exit 1

# One worker per container: readiness state is per process, and scaling is done with replicas.
# The access log is off because the app already writes one structured JSON line per request.
# Graceful shutdown finishes below Kubernetes' default 30s termination grace period.
CMD ["uvicorn", "app.main:create_app", "--factory", \
     "--host", "0.0.0.0", "--port", "8000", \
     "--no-access-log", "--no-server-header", \
     "--timeout-graceful-shutdown", "20"]
