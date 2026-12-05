# Findings — Part 4 debug lab

All output below is pasted from my own terminal and is also in
`part4-session.log` (recorded with `script -q`, resumed with `script -q -a`
after my laptop slept overnight).

**Result:** `./scenario.sh verify` goes from **1/11 to 9/11 passing**. I
found and fixed **seven separate causes** (the brief says six; I may be
splitting something the authors count as one, so I list everything I
actually changed). The last two checks (reporter Ready, reporter `/report`)
are still red. My investigation of that is in **"Open issue"** at the end.

Order below = the order the cluster revealed them. Several defects masked
others: nothing could start until defect 2 was fixed, and the reporter's
403 (defect 7) was hiding the open issue.

---

## Defect 1: migrate Job has an invalid `restartPolicy`

**Symptom:**

```
$ ./scenario.sh up
...
Error: 1 error occurred:
        * Job.batch "migrate" is invalid: spec.template.spec.restartPolicy: Required value: valid values: "OnFailure", "Never"
...
$ ./scenario.sh verify
  FAIL  migrate Job has not completed (does it exist? did the chart even install cleanly?)
```

**Cause:** `templates/migrate-job.yaml` hardcodes `restartPolicy: Always`.
A Job's pod must be `Never` or `OnFailure`, because a Job is meant to finish,
so the API server rejected the Job and Helm marked the whole release failed.

```
$ grep -n -i -B2 -A2 restart broken-chart/templates/migrate-job.yaml broken-chart/values.yaml
broken-chart/templates/migrate-job.yaml:16:      restartPolicy: Always
```

**Fix:** `restartPolicy: Never`. I picked `Never` over `OnFailure` because
each failed attempt then stays as its own pod with its logs, which is what
I'd want for a database migration. `backoffLimit: 2` (from values) still
caps the retries.

**How I found it:** read the Helm error during `up` (it names the field),
then grepped the template to see whether the value came from values.yaml
(it didn't, it was hardcoded). Confirmed after the fix:

```
job.batch/migrate   Complete   1/1           7s         25s
  PASS  migrate Job completed
```

---

## Defect 2: every container refused to start (`runAsNonRoot` with a non-numeric user)

**Symptom:**

```
$ kubectl -n debug-lab get pods,jobs
pod/backend-7948fd6b4b-x7mvp    0/1     CreateContainerConfigError   0          39s
pod/gateway-5cbdcd4bf8-7l49p    0/1     CreateContainerConfigError   0          38s
pod/metrics-547dccf75-2pbcc     0/1     CreateContainerConfigError   0          39s
pod/reporter-6f8bff6b8d-bvsvz   0/1     CreateContainerConfigError   0          39s
pod/worker-5fcd6b9b6b-drzg7     0/1     CreateContainerConfigError   0          38s

$ kubectl -n debug-lab describe pod backend-7948fd6b4b-x7mvp | tail -25
  Warning  Failed     4s (x15 over 2m53s)  kubelet  spec.containers{backend}: Error: container has runAsNonRoot and image has non-numeric user (nonroot), cannot verify user is non-root (...)
```

**Cause:** every container sets `runAsNonRoot: true`, but the image's
`USER` is the *name* `nonroot`. The kubelet does not look names up inside
the image, so it cannot prove the UID isn't 0 and refuses to create the
container.

**Fix:** kept `runAsNonRoot: true` and added the numeric UID/GID
(`runAsUser: 65532`, `runAsGroup: 65532`) to all six container
securityContexts, including the migrate Job. Removing `runAsNonRoot` would
also "work", but it silences a security control instead of satisfying it.

**How I found it:** `describe` Events gave the exact reason. I didn't guess
the UID; I read it from the image (no shell needed):

```
$ docker inspect --format '{{.Config.User}}' docker.io/ebinterview/eb-debug-app:1.0.1
nonroot
$ cid=$(docker create docker.io/ebinterview/eb-debug-app:1.0.1); docker cp $cid:/etc/passwd - | tar -xO; docker rm $cid
root:x:0:0:root:/root:/sbin/nologin
nobody:x:65534:65534:nobody:/nonexistent:/sbin/nologin
nonroot:x:65532:65532:nonroot:/home/nonroot:/sbin/nologin
```

`grep -rn -A5 -i securitycontext broken-chart/` showed the block is copied
into six templates (no shared value), including `migrate-job.yaml`. I fixed
the Job in the same pass, otherwise it would have hit this right after
defect 1.

---

## Defect 3: metrics pod forbidden by the namespace LimitRange

**Symptom:** after defect 2, every Deployment got a new pod except metrics:

```
$ kubectl -n debug-lab get rs
metrics-749f5448c9    1         0         0       2m47s

$ kubectl -n debug-lab get events --sort-by=.lastTimestamp | grep -iE 'metrics|forbidden|exceed'
Warning   FailedCreate   replicaset/metrics-749f5448c9    Error creating: pods "metrics-749f5448c9-cz2hv" is forbidden: maximum cpu usage per Container is 1, but limit is 4

$ kubectl -n debug-lab describe limitrange debug-lab-guardrails
Type        Resource  Min  Max    Default Request  Default Limit  Max Limit/Request Ratio
Container   cpu       -    1      50m              200m           -
Container   memory    -    512Mi  64Mi             128Mi          -
```

**Cause:** `values.yaml` gives metrics `requests.cpu: "2"`, `limits.cpu:
"4"`. The LimitRange (part of `cluster-state/`, which I must not change)
allows at most 1 CPU per container, so admission rejects the pod and the
ReplicaSet sits at DESIRED 1 / CURRENT 0.

**Fix:** metrics `50m` request / `200m` limit. Metrics runs the same image
in `api` mode like backend, so I gave it backend's sizing; it also fits the
guardrails with room to spare.

**How I found it:** no new metrics pod existed, so there were no pod events
to read. When a ReplicaSet can't create a pod, the reason is an event on
the ReplicaSet. Side note: the very first `up` printed
`Error from server (NotFound): error when creating "cluster-state/limits.yaml": namespaces "debug-lab" not found`
(the namespace and LimitRange were applied in the same command), so the
LimitRange only appeared on my second `up`, which is when this defect
surfaced.

---

## Defect 4: the app never received the port the chart assumes

**Symptom:** backend, gateway and reporter were `Running` but `0/1` Ready:

```
$ kubectl -n debug-lab logs backend-6865788b54-kcsm8
eb-debug-app 2.0.0 starting: mode=api pod=backend-6865788b54-kcsm8 listening on :8081 (image default is 8081; set PORT to override)

$ kubectl -n debug-lab describe pod backend-6865788b54-kcsm8 | grep -A15 -E 'Readiness|Events:'
    Readiness:  http-get http://:8080/healthz delay=3s timeout=3s period=5s successThreshold=1 failureThreshold=3
  Warning  Unhealthy  37s (x25 over 2m37s)  kubelet  spec.containers{backend}: Readiness probe failed: Get "http://10.244.0.22:8080/healthz": dial tcp 10.244.0.22:8080: connect: connection refused
```

Gateway and reporter logged the same `listening on :8081`.

**Cause:** `values.yaml` has `common.port: 8080` ("Every workload serves
plain HTTP on this port") and the templates use it for `containerPort`,
both probes and the Service `targetPort`, but **no template sets the `PORT`
env var**, so the process falls back to its built-in 8081. The YAML is
internally consistent; the setting just never reaches the app.

**Fix:** added `PORT` from `{{ .Values.common.port | quote }}` to the env of
the five serving workloads (not the migrate Job, which serves nothing).
The alternative, moving probes and Services to 8081, would contradict the
chart's own intent and `verify`'s `http://backend:8080/healthz` check. With
`PORT` fed from `common.port`, there is one source of truth.

**How I found it:** compared the port in the app's startup log with the
probe target in `describe`, then
`grep -n -iE 'PORT|containerPort|port:|env:' broken-chart/templates/...`
showed `common.port` used everywhere except an env var. Checked the render
before applying (`helm template x broken-chart | grep -c 'name: PORT'` → `5`).
After: `listening on :8080`, `PASS backend answers on http://backend:8080/healthz`.

---

## Defect 5: worker crashes, it needs a writable cache directory

**Symptom:**

```
pod/worker-644f6d84cd-vh7mm     0/1     CrashLoopBackOff             2 (8s ago)   25s

$ kubectl -n debug-lab logs worker-644f6d84cd-vh7mm --previous
FATAL: worker could not initialise its cache: mkdir /var/cache/app: read-only file system — the process needs a writable directory at /var/cache/app (mount a volume there, or set CACHE_DIR)
```

**Cause:** the worker has `readOnlyRootFilesystem: true` (correct) but no
volume, so it can't create its cache directory.

**Fix:** an `emptyDir` volume mounted at `/var/cache/app` in the worker,
keeping `readOnlyRootFilesystem: true`, so only that one path is writable.
A cache is disposable, so pod-lifetime storage is enough. (In production I'd
add a `sizeLimit` once I knew the cache size.)

**How I found it:** `logs --previous` on the crashing container. A mistake
of mine is in the recording: my first attempt to append the volume (a
heredoc) never landed, and I only noticed because
`helm template x broken-chart -s templates/worker.yaml | tail` still ended
at `resources:`. I re-added it with `printf >>` and checked the file before
applying. After: `deployment.apps/worker condition met`, `PASS deployment worker: 1/1 ready`.

---

## Defect 6: gateway points at backend in the wrong namespace

**Symptom:**

```
$ kubectl -n debug-lab logs gateway-55d6bff944-b885f
readiness failed: backend not reachable: GET http://backend.default.svc:8080/healthz: Get "http://backend.default.svc:8080/healthz": dial tcp: lookup backend.default.svc on 10.96.0.10:53: no such host
GET /healthz -> 503 (from 10.244.0.1:35972)

$ kubectl -n debug-lab describe pod gateway-55d6bff944-b885f | grep -A10 Events:
  Warning  Unhealthy  42s (x248 over 20m)  kubelet  spec.containers{gateway}: Readiness probe failed: HTTP probe failed with statuscode: 503
```

**Cause:** `values.yaml` sets `BACKEND_URL: "http://backend.default.svc:8080"`.
Backend lives in `debug-lab`, so that DNS name doesn't exist. The gateway's
readiness depends on reaching backend, so it never becomes Ready.

**Fix:** `BACKEND_URL: "http://backend:8080"`. The short name resolves
inside whatever namespace the chart is installed into; writing
`backend.debug-lab.svc` would hardcode the namespace and break the same way
on any other install.

**How I found it:** noticed the namespace in values.yaml, then proved it
from inside the cluster before changing anything:

```
$ kubectl -n debug-lab run dnstest --rm -i --restart=Never --image=busybox:1.36 -- sh -c 'nslookup backend.default.svc; echo ---; nslookup backend; wget -qO- http://backend:8080/healthz'
** server can't find backend.default.svc: NXDOMAIN
---
Name:   backend.debug-lab.svc.cluster.local
Address: 10.96.199.24
{"status":"ok"}
```

After:
`{"app":"gateway","backend":"ok","backend_url":"http://backend:8080",...,"self":"ok","version":"2.0.0"}`
and `PASS gateway /status reports backend=ok`.

---

## Defect 7: reporter's RoleBinding grants the wrong ServiceAccount

**Symptom:**

```
  FAIL  ServiceAccount debug-lab/reporter cannot list pods

$ kubectl -n debug-lab logs reporter-66cfdd58b6-n66mz
pod list failed: kubernetes API returned HTTP 403: {... "message":"pods is forbidden: User \"system:serviceaccount:debug-lab:reporter\" cannot list resource \"pods\" in API group \"\" in the namespace \"debug-lab\"" ...}

$ kubectl auth can-i list pods -n debug-lab --as=system:serviceaccount:debug-lab:reporter
no
$ kubectl -n debug-lab get role,rolebinding -o wide
rolebinding.rbac.authorization.k8s.io/reporter-read   Role/reporter-read   39m                    debug-lab/default
```

**Cause:** the Role (`pods`: `get`, `list`) is correct, but the RoleBinding's
subject is ServiceAccount `default`, while the reporter runs as `reporter`.
Besides breaking the reporter, it handed pod-list rights to every pod in the
namespace that uses the default ServiceAccount: the opposite of least
privilege.

**Fix:** subject name `{{ .Values.reporter.serviceAccountName }}`, the same
value the reporter Deployment uses, so the two can't drift apart again.

**How I found it:** the 403 names the exact identity; `get rolebinding -o
wide` shows who the binding actually covers. After:
`kubectl auth can-i ...` → `yes`, `PASS ServiceAccount debug-lab/reporter can list pods`.
(`helm template` renders `namespace: default` in the subject because it runs
offline; the real install uses `debug-lab`.)

---

## Open issue: reporter still not Ready (`parse pod list: unexpected end of JSON input`)

**Status:** not fixed. `verify` = 9/11; failing: `deployment reporter: 0/1 ready`
and `reporter /report does not return a pod count`.

**Symptom** (appeared the moment the 403 went away, i.e. defect 7 was masking it):

```
$ kubectl -n debug-lab logs reporter-66cfdd58b6-n66mz --since=15m | grep -v healthz | cut -c21- | sort | uniq -c
     41 pod list failed: kubernetes API returned HTTP 403: {...}
     53 pod list failed: parse pod list: unexpected end of JSON input
```

In Go, `unexpected end of JSON input` means it parsed an empty or cut-off
body after getting HTTP 200 (a non-200 is logged differently, as the 403
lines show).

**What I ruled out, and how:**

| Hypothesis | Test | Result |
|---|---|---|
| Stale process from the 403 period | `kubectl rollout restart deploy/reporter`; also a full node restart this morning | Fresh pods: same error |
| RBAC / token / network | Throwaway curl pod running **as SA `reporter`**, in-cluster, same URL incl. `?limit=100` | `status=200 bytes=146727`, valid `{"kind":"PodList",...}` |
| Needs writable `/var/cache/app` (like the worker) | Added an emptyDir to the reporter | Same error. **Reverted**: no evidence for it |
| CPU throttling (200m) | Copy of the reporter with `limits.cpu: 1` | Same error |
| Writes elsewhere on the read-only rootfs | Copy with `readOnlyRootFilesystem: false` | Same error |
| Readiness probe / `VERSION` env | Neither copy had them | Same error |
| Wrong request | `grep -a` on the binary: it calls `/api/v1/namespaces/%s/pods?limit=100` and reads `NAMESPACE` (it has an explicit "cannot determine namespace" message it never prints) | Request matches the curl test that works |

Lesson in the recording: the test copies first looked healthy only because
nothing called them (no probe, so no pod-list attempt). Calling `/report`
directly returned `503` and the same error. No error in the logs isn't
proof of success.

**Leading hypothesis (not proven):** this API server (kind node
`v1.37.0`) streams every pod list with **no `Content-Length`**, even for one
pod:

```
== limit=1
HTTP/1.1 200 OK
Transfer-Encoding: chunked
== limit=100
HTTP/1.1 200 OK
Transfer-Encoding: chunked
```

A client that sizes its read from `Content-Length` would read 0 bytes and
fail with exactly this error, at any CPU, with any filesystem, after any
restart, while curl (which handles chunked bodies) works. If that's right,
the fault is in the image or in its compatibility with this Kubernetes
version, not in the chart, and nothing in `broken-chart/` can fix it.

**What I'd do next:**
1. Ask which Kubernetes/kind version the lab is graded on, and re-run the
   lab on that node image (`kind create cluster --image kindest/node:<version>`)
   to see if the reporter works there.
2. If it still fails on the intended version, the cause is something I
   haven't found in the chart. I'd diff the reporter's rendered manifest
   field by field against a working workload and check the lab's own expectations.
3. I did not touch the image or the reporter workload to make this go
   away; it's documented instead.
