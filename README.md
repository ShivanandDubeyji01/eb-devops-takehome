# Enterprise Bot DevOps take-home: Shiva Nand Dubey

| Part | Where | Status |
|---|---|---|
| 1. Containerised service | `service/` | Done |
| 2. Helm chart | `chart/` | Done |
| 3. One-command setup | `setup.sh` | Done, idempotent (tested twice in a row) |
| 4. Debug lab | `lab/` | 7 causes fixed, `verify` 9/11. Reporter still red, documented in `lab/FINDINGS.md` |
| 5. Written question | `ANSWERS.md` | Done |
| 6. This README | `README.md` | Done |
| Bonus: CI | `.github/workflows/ci.yml` | helm lint + render check, shellcheck, docker build (runs tests), Trivy scan failing on HIGH/CRITICAL |

Tested on: Windows 10 + WSL2 Ubuntu 26.04, Docker Desktop 4.101, kind v0.33.0
(node image `kindest/node:v1.37.0`), kubectl v1.37.3, Helm v3.22.1.

---

## How to run it

```bash
./setup.sh                    # create/reuse kind cluster "demo", install everything
HTTP_PORT=8081 ./setup.sh     # same, if host port 80 is already taken
```

`setup.sh` does, in order:

1. Checks that `docker`, `kind`, `kubectl` and `helm` exist and that Docker is running.
2. Creates kind cluster `demo` (host port 80 → node port 80), or reuses it and
   re-exports its kubeconfig so `kind-demo` is the current context.
3. Installs ingress-nginx (chart pinned to `4.15.1`) with `helm upgrade --install`,
   bound to the node's port 80 via `hostPort`.
4. Builds `demo-service:1.0.0` (the unit tests run inside the build) and loads it
   into the kind node.
5. Installs `./chart` as release `demo` in namespace `demo` with
   `helm upgrade --install --wait` (retried 3 times, because the ingress admission
   webhook can refuse connections for a few seconds after it starts).
6. Smoke-tests `GET /` through the ingress.

**Idempotent:** every step either checks first or uses `upgrade --install` /
`--overwrite`. A second run changes nothing. In my test the Helm releases went
to revision 2 and the pods were *not* restarted (same pod-template hash).

## How to verify it

```bash
# idempotency, exactly like the grader
bash setup.sh && bash setup.sh; echo "exit=$?"            # expect exit=0

# resources exist and pods are Ready
kubectl -n demo get pods,svc,ingress                      # 2 pods 1/1 Running, Ingress host demo.local

# through the ingress (run several times: "pod" alternates between the 2 replicas)
curl -H "Host: demo.local" http://localhost/
#   {"app": "demo-service", "version": "1.0.0", "pod": "demo-demo-service-..."}
curl -i -H "Host: demo.local" http://localhost/healthz    # HTTP 200

# chart follows value overrides (nothing hardcoded)
helm template demo chart --set replicaCount=3 --set config.appName=hello \
  | grep -E 'replicas:|APP_NAME:|host:'

# a ConfigMap patch reaches GET / without a pod restart (takes up to ~1 minute)
kubectl -n demo patch configmap demo-demo-service --type merge -p '{"data":{"APP_NAME":"patched"}}'
curl -H "Host: demo.local" http://localhost/             # "app": "patched" after ~30 s in my test
./setup.sh                                                # puts the chart's value back
```

**CI (bonus):** `.github/workflows/ci.yml` runs on every push and PR:
`helm lint`, a render check with the same kind of `--set` overrides the grader
uses, `shellcheck setup.sh`, `docker build` (so the unit tests run), and a Trivy
scan that fails on HIGH or CRITICAL findings. Two choices to know: Trivy runs from
its official image pinned to `0.70.0` instead of a third-party Action (smaller
supply-chain risk), and `--ignore-unfixed` makes it fail only on findings that
have a fix available, so the pipeline flags things we can act on rather than
staying red over base-image CVEs nobody can patch yet.

Part 4: `cd lab && ./scenario.sh up && ./scenario.sh verify`. Details are in
`lab/FINDINGS.md`, and the recording is `lab/part4-session.log`.

---

## Design decisions worth knowing

**Python standard library, no Flask.** Two endpoints don't need a framework,
and zero third-party packages means nothing extra to patch or scan.

**Config is read on every request, from the mounted ConfigMap first.** The
grader patches the ConfigMap and expects `GET /` to follow. Env vars from a
ConfigMap are copied into the process once, at start, so they never change in a
running pod. So the chart does both:

- mounts the ConfigMap as files at `/etc/demo-service/config` (whole directory,
  **not** `subPath`, because subPath mounts are never refreshed). The kubelet
  updates these files when the ConfigMap changes; I measured about 30 s.
- still sets `APP_NAME` / `VERSION` env vars from the same ConfigMap, so plain
  `docker run -e APP_NAME=...` works too (the app falls back to env when no file
  exists).
- keeps a `checksum/config` pod annotation, so a `helm upgrade` that changes the
  config rolls the pods immediately instead of waiting for the kubelet.

**Dockerfile:** multi-stage; the `test` stage runs the unit tests, and the
runtime stage copies `app.py` *from* that stage, so a failing test means no
image. The base image is pinned by tag **and** digest
(`python:3.13.18-slim-trixie@sha256:168d…`), so a re-pushed tag can't change the
build. It runs as a dedicated **numeric** UID/GID 10001, so Kubernetes'
`runAsNonRoot` can verify it (a name like `nonroot` can't be verified; that
exact problem was defect 2 in the lab). `app.py` is copied with `--chmod=0444`:
building from a Windows/WSL checkout otherwise produces a world-writable 0777 file.
`.dockerignore` is an allow-list.

**Security patching in the image.** The first CI run failed the Trivy gate with
12 fixable HIGH/CRITICAL findings: 7 in Debian packages (e.g. openssl, libzstd)
and 5 in pip's bundled libraries (urllib3, msgpack, setuptools). The pinned base
digest was still the newest `python:3.13-slim-trixie` build, so a newer base
wasn't available. Two changes in the runtime stage: `apt-get upgrade` applies
Debian's fixes at build time, and pip is uninstalled because the app has no
dependencies and never needs it at runtime. Local re-scan: `debian 13.8: 0`
findings, no Python packages left, `trivy exit=0`. The trade-off is that
`apt-get upgrade` makes builds less reproducible (two builds on different days
can differ); in production I'd have Renovate/Dependabot bump the base digest
as soon as upstream rebuilds.

**Pod security:** non-root, read-only root filesystem, all Linux capabilities
dropped, no privilege escalation, `RuntimeDefault` seccomp, and no
service-account token mounted (the app never calls the Kubernetes API).

**Probes:** readiness ("send me traffic?") and liveness ("am I stuck?") both
hit `/healthz`. Liveness is slower and more tolerant (5 s initial delay, every
10 s, 3 failures) than readiness (2 s, every 5 s), because an over-eager liveness
probe restarts healthy pods that are just slow, for example under load.

---

## Resource requests and limits, and why

| | CPU | Memory |
|---|---|---|
| request | 50m | 64Mi |
| limit | 250m | 128Mi |

- **Measured, not guessed:** `docker stats` on the running container showed
  **13.38 MiB** memory and near-zero CPU once started.
- **Memory request 64Mi** is about 5× idle. It leaves room for Python's
  per-request threads and buffers without reserving much of the node.
- **Memory limit 128Mi** is 2× the request. Memory can't be throttled: going
  over the limit gets the container **OOMKilled**. 128Mi is far above normal use,
  so hitting it would mean a leak, and a restart is the right outcome.
- **CPU request 50m** is enough to schedule and serve light traffic.
  **CPU limit 250m** allows short bursts. Going over the CPU limit only
  **throttles** (slows) the process; it doesn't kill it.
- This makes the pods **Burstable** QoS.
- **Risk:** these numbers come from idle measurements, not a load test. Under
  real traffic, the CPU limit could cause throttling and slower probe responses.
  Next step: load test (e.g. JMeter or k6), watch throttling and memory, then adjust.

---

## What I deliberately skipped, and the risk

| Skipped | Risk |
|---|---|
| Load testing | Resource numbers may be wrong under real traffic (throttling, OOMKill). |
| Unique image tags | `setup.sh` always builds `demo-service:1.0.0`. If the code changes but the tag doesn't, the pod spec doesn't change, so a re-run loads the new image but **doesn't restart** the pods. |
| TLS on the Ingress | Plain HTTP only; fine locally, not acceptable in production. |
| PodDisruptionBudget, HPA, anti-affinity | 2 replicas on a single kind node: a node drain takes both down at once, and there's no scaling. |
| NetworkPolicies | Any pod in the cluster can reach the service. |
| A production web server | Python's built-in `ThreadingHTTPServer` (HTTP/1.0, one thread per request) is fine for 2 endpoints, not for real traffic. |
| ingress-nginx is end-of-life | Used because the brief requires it. See `ANSWERS.md` for how I'd move to Gateway API. |
| Lab reporter (Part 4) | Still not Ready. Evidence and next steps are in `lab/FINDINGS.md` → "Open issue". |

## What I'd change for production

- Push images to a registry with **immutable tags** (git SHA), deploy by digest,
  and **sign and scan** them in CI (the Trivy step from the optional bonus).
- **Gateway API** instead of ingress-nginx, with **TLS** from cert-manager.
- **PodDisruptionBudget** (`minAvailable: 1`), **HPA** on CPU/latency, and
  topology spread across nodes/zones.
- Resource values from load tests; add a `startupProbe` if startup gets slower.
- A production WSGI/ASGI server, structured JSON logs, and a `/metrics` endpoint
  for Prometheus/Grafana dashboards and alerts.
- **NetworkPolicies** (default deny, allow only the ingress controller).
- Deploy from Git (GitOps) instead of a local script, so every change is reviewed
  and can be rolled back.

---

## How I used AI

**Tool:** Claude (Anthropic), in the claude.ai app.

- **Parts 1–3 (service, chart, setup.sh):** Claude wrote the first drafts. I
  built, ran and tested everything on my own machine, and every command output
  in this README comes from my runs. Things that were corrected during review
  and testing:
  - The first version only read env vars, which **don't change** when the
    ConfigMap is patched, so it would have failed the grader's ConfigMap check.
    Changed to read the mounted ConfigMap files (found when Claude reviewed the
    code against the brief's grading list; I confirmed it with the patch test
    above).
  - `app.py` was world-writable (0777) in the image when built from WSL. Fixed
    with `COPY --chmod=0444`; I verified it with `ls -l /app`.
  - `setup.sh`: replaced `grep -q` (can break under `pipefail`), re-export the
    kubeconfig when the cluster is reused, and pinned the ingress chart to the
    latest version (4.15.1) after checking `helm search repo`.
  - The values.yaml comment claimed "15–20 MiB" memory without a measurement.
    I measured 13.38 MiB with `docker stats` and corrected it.
  - Small mistakes in the suggested commands that I hit and fixed while running
    them (e.g. Docker rejects 1-character container names).
- **CI (bonus):** Claude wrote the workflow. Its first run failed the Trivy
  scan with 12 fixable findings; I read the report, confirmed there was no newer
  base image (`docker pull` returned the same digest), and we fixed it (apt
  upgrade + removing pip). I verified it locally with the same Trivy command
  (`exit=0`) before pushing.
- **Part 4 (lab):** I ran every command myself; it's all in the recording.
  Claude acted as a coach: it explained error messages and suggested what to
  inspect next. Several of its hypotheses about the reporter were **wrong**
  (stale process, missing cache directory, CPU limit), and I disproved each one
  with a test before moving on; those dead ends are in the recording and in
  FINDINGS. Claude drafted the FINDINGS write-up from my pasted outputs; I
  reviewed and edited it.
- **Part 5 (`ANSWERS.md`):** Claude drafted it from points we discussed; I
  reviewed it and checked that I can explain each step and risk myself.
- **This README:** drafted with Claude from my notes and measurements, reviewed by me.

**Time spent:** more than the suggested 3 hours, roughly 8 hours across Friday
evening and Saturday morning, most of it on Part 4.
