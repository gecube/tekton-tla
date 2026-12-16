# tekton-tla

An experiment in finding defects in the Tekton Pipelines controllers with
TLA+, the same way as [gecube/flux-tla](https://github.com/gecube/flux-tla),
[gecube/ack-tla](https://github.com/gecube/ack-tla) and [gecube/kargo-tla](https://github.com/gecube/kargo-tla): model the
code, let TLC look for the interleavings that break it, then check each
finding on a kind cluster running the released controller.

Pinned revision: tektoncd/pipeline `719f08b14` (main, v1.19.0-19,
2026-12-16). The kind stand runs the v1.19.0 release. The header of each
module maps its steps to lines of the code. Shipwright, which runs on top of
Tekton, is in [../shipwright-tla](../shipwright-tla); both use the stand in
`kind/`.

Reported in [tektoncd/pipeline#11158](https://github.com/tektoncd/pipeline/issues/11158) (overview) and, one per finding below, [#11155](https://github.com/tektoncd/pipeline/issues/11155), [#11156](https://github.com/tektoncd/pipeline/issues/11156), [#11157](https://github.com/tektoncd/pipeline/issues/11157).

| # | Finding | Model (cfg) | kind |
|---|---|---|---|
| 1 | A matrix fan-out that fails in the middle is never completed: the PipelineRun ends `Succeeded` with combinations that never ran | `PipelineRunMatrix`: `CreateFail`, `CrashFanOut` | `matrix-quota`, 3 of 3 |
| 2 | A cancel that arrives while the PipelineRun creates TaskRuns ends the PipelineRun `Cancelled` and leaves those TaskRuns running | `PipelineRunMatrix`: `Cancel`, `CancelStatusFail`, `CancelCrash` | `matrix-cancel`, 2 of 12 runs, 20 of 20 TaskRuns each |
| 3 | A TaskRun that `Succeeded` turns `Failed` when its sidecars cannot be stopped; with `retries` the successful steps run again | `TaskRunPod`: `TrSidecarFail`, `TrSidecarFailRetry` | `sidecar-stop`, retries 1: 3 of 3, retries 0: 1 of 1 |
| - | Known and intended (#758): a pod deleted without grace is recreated with the same name and the attempt runs again, outside `retries` | `TaskRunPod`: `TrPodDeleted` | `pod-delete` |

The models are hand-written and bounded. A passing configuration means TLC
found no counterexample within its bounds; it is not a proof about the Go code.

## Models

`PipelineRunMatrix.tla`: one PipelineRun with one matrixed pipeline task of N
combinations (N = 2 in the checks), the TaskRuns it creates, and a user
cancel. The PipelineRun lister and the TaskRun lister lag independently; the
TaskRun lister applies one ordered watch stream. One reconcile at a time, one
TaskRun Create per step, the generated reconciler's status write (skipped when
unchanged; on a conflict the latest object is read and its whole status is
replaced). Faults: a TaskRun Create that fails with a retryable error, a failed
status write, a controller restart. Builds are slow compared with a reconcile
(a TaskRun moves only while the controller is idle). Properties:
`SucceededMeansAllRan`, `CancelReaches` (a cancelled PipelineRun leaves no
TaskRun running), `NoChildAfterDone`, `Completes`. Fixes: `FixNames` (always
resolve all N names, create the missing ones, AlreadyExists counts as
created), `FixCancel` (the cancel path patches every name the PipelineRun can
have created, NotFound ignored).

`TaskRunPod.tla`: one TaskRun, the pod of each attempt, an API error when the
controller stops the sidecars of a finished pod, and a pod deleted while it
runs. Properties: `SucceededSticky`, `NoRerun`, `NoRetryAfterSuccess`,
`Completes`. Fixes: `FixSticky` (a failed sidecar stop is retried and does not
change the condition of a done TaskRun), `FixRecreate` (a vanished pod ends the
attempt as failed, within `retries`).

For a violated config TLC stops at the first counterexample (for a temporal
property, after the whole graph), and with several workers the count differs
a little from run to run.

| Config | Result | Distinct states |
|---|---|---:|
| Base | no faults: all properties hold | 9668 |
| StatusFail | a lost status write alone is harmless | 23039 |
| CreateFail | `SucceededMeansAllRan` violated | 4860 |
| CrashFanOut | `SucceededMeansAllRan` violated, restart during the fan-out | 3046 |
| CreateFailFix | all faults, holds with `FixNames` | 23780 |
| Cancel | `CancelReaches` violated without any fault | 49846 |
| CancelStatusFail, CancelCrash | `CancelReaches` violated | 50906, 41246 |
| CancelFix | holds with `FixCancel` | 1575549 |
| AllFix, AllFixComplete | all faults, both fixes: all properties hold | 519715 |
| TrBase | holds | 13 |
| TrSidecarFail | `SucceededSticky` violated | 8 |
| TrSidecarFailRetry | `NoRetryAfterSuccess` violated | 16 |
| TrSidecarFix | holds with `FixSticky` | 21 |
| TrPodDeleted | `NoRerun` violated | 8 |
| TrPodDeletedFix, TrAllFix | hold | 25, 37 |
| ReachSucceeded, ReachFixCancelled, ReachTrRetried | the passing configs are not vacuous | 4476, 256, 7 |

## Findings

### 1. A matrix fan-out that fails in the middle ends Succeeded

`createTaskRuns` creates the TaskRuns of a matrixed task in order and stops at
the first error (`pipelinerun.go` 1374-1384); an error that is not
Invalid/BadRequest is retried (1495-1506). The next reconcile adds the
TaskRuns it finds in the lister to `status.childReferences` (2149-2210). From
then on the TaskRun names of that task are the names in `childReferences`
(`resources/pipelinerunresolution.go` 923-927), so the combinations that were
not created are no longer part of the task. The task is not scheduled again
because some of its TaskRuns exist (`pipelinerunstate.go` 406-415), and it
succeeds when the TaskRuns it has succeeded (`pipelinerunresolution.go`
270-279).

**How you get there in operation:** any retryable error after the first
Create of a fan-out: a ResourceQuota on `count/taskruns.tekton.dev`, API
Priority and Fairness throttling (429) under load, an admission webhook
(Tekton's own, Kyverno, Gatekeeper) timing out on one of many Creates, an
apiserver restart. A controller restart during the creation loop does the
same (`CrashFanOut`). The same code builds CustomRuns and child PipelineRuns;
not tested.

**Impact:** the PipelineRun reports `Succeeded` although some combinations
never ran; their results are missing. Nothing retries them later, also after
the quota frees up.

**Evidence:** TLC `CreateFail`, `CrashFanOut`; kind `matrix-quota` (quota of 2
TaskRuns, matrix of 3), 3 of 3 runs:

```
PipelineRun: True Succeeded: Tasks Completed: 1 (Failed: 0, Cancelled 0), Skipped: 0
childReferences: mq-fan-0 mq-fan-1
TaskRuns: mq-fan-0 True Succeeded, mq-fan-1 True Succeeded
TaskRunsCreationFailed: Failed to create TaskRuns ["mq-fan-0" "mq-fan-1" "mq-fan-2"]: taskruns.tekton.dev "mq-fan-2" is forbidden: exceeded quota: taskruns, ...
```

**Fix:** resolve all N names of a matrixed task (the generated names, merged
with `childReferences`), create the missing ones, treat AlreadyExists as
created, and count the task successful only when all N succeeded (`FixNames`).

### 2. Cancel during TaskRun creation leaves the new TaskRuns running

A cancelled PipelineRun is handled before the informer sync
(`pipelinerun.go` 306-309 run before 312): `cancelPipelineRun` patches only the
children in `status.childReferences` of the PipelineRun it read from the
lister (`cancel.go` 150-206), then marks the PipelineRun Cancelled and done. If
the reconcile that created the TaskRuns has written its status, but the
lister does not show that write yet, the cancel reconcile sees no children. On
the write conflict the generated reconciler replaces the whole status with the
desired one (`pipelinerun/reconciler.go` 324-352), so `childReferences` goes
back to empty as well. The PipelineRun is done; later reconciles return early
(265).

**How you get there in operation:** a cancel that lands while a reconcile
creates TaskRuns: when the PipelineRun starts, and at every DAG stage that
starts new tasks. Pipelines-as-Code `cancel-in-progress` with two quick
pushes, a Shipwright BuildRun canceled right after it was created, scripts
that start and cancel. A lost status write or a controller restart between
creating TaskRuns and recording them gives the same result (`CancelStatusFail`,
`CancelCrash`).

**Impact:** the PipelineRun shows Cancelled; its TaskRuns run to the end with
all their effects (push, deploy) and hold nodes and quota. Nothing cancels them
later.

**Evidence:** TLC `Cancel` finds it with no fault at all; kind `matrix-cancel`
(matrix of 20, cancel at a random 0-800 ms after create, 12 runs): 2 runs
ended with the PipelineRun `Cancelled`, `childReferences` empty and all 20
TaskRuns neither cancelled nor finished (cancel after 498 ms and after 10 ms).

**Fix:** in the cancel path, sync `childReferences` from the lister first and
patch every name the PipelineRun can have created, ignoring NotFound
(`FixCancel`). The pipeline timeout path (`timeoutPipelineRun`, 251 and 973)
uses the same references; not tested.

### 3. A Succeeded TaskRun turns Failed when its sidecars cannot be stopped

Unless `enable-kubernetes-sidecar` is on, every reconcile of a done TaskRun
calls `stopSidecars` (`taskrun.go` 401-421, 660-668). While the pod is still
Running because a sidecar outlives the steps, that patches the sidecar images
to the nop image (`pkg/pod/entrypoint.go` 336-368). NotFound is permanent, a
concurrent modification is retried (#7452, #7467); any other error marks the
done TaskRun `Failed/TaskRunStopSidecarFailed` (686-725). Then
`emitReconcileEvents` sees a failed TaskRun with retries left and starts a new
attempt (727-737).

**How you get there in operation:** the pod patch fails in the seconds between
the steps finishing and the pod stopping: an apiserver 5xx or connection
reset during a control plane update, a pod UPDATE webhook with
`failurePolicy: Fail` that is down or slow, a policy that refuses image changes
on pods. It applies to Task sidecars and to injected ones (an Istio proxy is
stopped the same way).

**Impact:** a TaskRun whose steps all succeeded is reported Failed, and so is
its PipelineRun. With `retries` the successful steps run again (a second push
or deploy). The pods keep their sidecars running.

**Evidence:** TLC `TrSidecarFail`, `TrSidecarFailRetry`; kind `sidecar-stop`
(a ValidatingAdmissionPolicy that refuses pod image changes stands in for the
failing patch). `retries: 0`:

```
2026-12-16T16:08:51Z Succeeded: All Steps have completed executing
2026-12-16T16:08:51Z Failed: error stopping sidecars of Pod "sc-pod": pods "sc-pod" is forbidden: ValidatingAdmissionPolicy ...
```

`retries: 1`: the step wrote `work done` in `sc-pod` and again in
`sc-pod-retry1`; the TaskRun ended `False TaskRunStopSidecarFailed`, with the
first, successful attempt recorded in `retriesStatus` as
`TaskRunStopSidecarFailed`; both pods stayed `1/2 NotReady`.

**Fix:** do not change the condition of a done TaskRun; retry the sidecar stop
with backoff (`FixSticky`). At the very least, do not retry an attempt whose
steps succeeded.

### Known: a deleted pod runs the attempt again

When `status.podName` is set and the pod is NotFound, the reconcile creates it
again under the same name (`taskrun.go` 961-966). That is intended (#758) and
related to #6558. On kind (`pod-delete`), a pod deleted with grace 0 came back
with a new UID, the step started again and the TaskRun ended `Succeeded` with
empty `retriesStatus` and `retries: 0`. A graceful delete (an eviction) ended
`StepFailed` instead. In operation the grace-0 delete is what pod GC does
after a node disappears (spot termination without a drain, a lost server whose
Node object is removed). Listed for completeness, not as a finding.

## Not checked

From reading the code, not modelled: a status write of an old leader after a
bucket handover overwriting a newer TaskRun status; TaskRuns created in the
window between the timeout skip check and `HasTimedOut` (`pipelinerun.go`
973); a finished upstream TaskRun deleted while the PipelineRun runs;
`finallyStartTime` reset from a stale lister.

## Run

```sh
./check.zsh                  # all configs, ~3 min; bug configs must still find their bug
./run.zsh CreateFail         # one config (MODULE=TaskRunPod for the TaskRun model)
./trace.py logs/CreateFail.log
kind/up.zsh up               # kind (kindest/node v1.37.0): Tekton v1.19.0, Shipwright v0.22.2
kind/scenarios.zsh matrix-quota
RUNS=12 N=20 MAXMS=800 kind/scenarios.zsh matrix-cancel
RETRIES=1 kind/scenarios.zsh sidecar-stop
FORCE=1 kind/scenarios.zsh pod-delete
kind/up.zsh down
```

TLC is `tla2tools.jar` from `~/.cache/tla-tools`, run in the
`eclipse-temurin:21-jre` image.
