# syntax=docker/dockerfile:1

# Base image pinned to an exact version AND digest (never :latest), set once
# for both stages. The digest makes the build reproducible even if the tag is
# re-pushed upstream.
ARG PYTHON_IMAGE=python:3.13.18-slim-trixie@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7

# ---- Stage 1: test ---------------------------------------------------------
# Runs the unit tests. The runtime stage copies app.py FROM this stage, so
# BuildKit cannot skip it: if a test fails, the image is never built.
FROM ${PYTHON_IMAGE} AS test
WORKDIR /src
COPY app.py test_app.py ./
RUN python -m unittest -v

# ---- Stage 2: runtime ------------------------------------------------------
# Only app.py ends up here: no tests, no build tooling.
FROM ${PYTHON_IMAGE} AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8080

# 1. Apply Debian security updates. The pinned base digest was still the
#    newest python:3.13-slim-trixie build on 5 Dec 2026, but Trivy found fixed
#    HIGH/CRITICAL CVEs in it (openssl, libzstd, ...). Trade-off: the build is
#    no longer bit-for-bit reproducible; in production a bot would bump the
#    base digest as soon as upstream rebuilds.
# 2. Dedicated unprivileged user with a fixed numeric UID, so Kubernetes
#    runAsNonRoot can verify it without looking up a user name.
# 3. Remove pip: the app has no dependencies, and pip's bundled libraries
#    (urllib3, msgpack, ...) were the Python findings in the same scan.
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid app --no-create-home \
            --shell /usr/sbin/nologin app \
 && python -m pip uninstall --yes pip

WORKDIR /app
# Owned by root with mode 0444 (read-only for everyone): the process cannot
# modify its own code. --chmod matters when building from a Windows/WSL
# checkout, where files otherwise arrive as 0777 (world-writable).
COPY --from=test --chmod=0444 /src/app.py ./app.py

USER 10001:10001
EXPOSE 8080
CMD ["python", "app.py"]
