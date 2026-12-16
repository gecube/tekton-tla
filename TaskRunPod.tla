------------------------------ MODULE TaskRunPod ------------------------------
(***************************************************************************)
(* One Tekton TaskRun, the pod of each attempt, and two faults: an API     *)
(* error when the controller stops the sidecars of a finished pod, and a  *)
(* pod deleted while it runs (eviction, node drain, spot interruption).   *)
(*                                                                         *)
(* Code: tektoncd/pipeline 719f08b14, pkg/reconciler/taskrun/taskrun.go.   *)
(*                                                                         *)
(*   401-421   a done TaskRun: stopSidecars, then emitReconcileEvents.     *)
(*             useTektonSidecarMode is true unless enable-kubernetes-      *)
(*             sidecar is on (660-668), so this runs by default.           *)
(*   686-725   stopSidecars: if the pod is Running (sidecars outlive the   *)
(*             steps), patch the sidecar images to nop (pod/entrypoint.go  *)
(*             336-368).  NotFound: permanent error; a concurrent-         *)
(*             modification error: requeue; any other error:               *)
(*             MarkResourceFailed(StopSidecarFailed), the condition of the *)
(*             done TaskRun becomes False.                                 *)
(*   727-737   emitReconcileEvents: condition False, not cancelled,        *)
(*             retries left: retryTaskRun archives the attempt and starts  *)
(*             a new one (1688-1697).                                      *)
(*   961-966   status.podName set and the pod NotFound: "Keep going, this  *)
(*             will result in the Pod being created below", with the same  *)
(*             name, for the same attempt (pkg/pod/pod.go 520-532).        *)
(* One reconcile is one step; the listers are current.                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Retries,       \* spec.retries
    Sidecar,       \* the pod has a sidecar (Task sidecar or an injected one)
    MaxPatchFail,  \* the sidecar stop patch fails (apiserver 5xx, a pod
                   \* UPDATE webhook that is down or says no)
    MaxPodDelete,  \* the pod is deleted while it runs
    FixSticky,     \* a done TaskRun keeps its condition; a failed sidecar
                   \* stop is retried, not turned into a failure
    FixRecreate    \* a pod that vanished ends the attempt (Failed, retried
                   \* within spec.retries) instead of being recreated

Attempts == 0..Retries

VARIABLES
    tr,       \* [attempt, podName (set?), cond]
    pod,      \* the current attempt's pod: [exists, phase]
    runs,     \* [Attempts -> times the steps of that attempt were started]
    stepsOk,  \* attempts whose steps all succeeded
    pfail, pdel

vars == <<tr, pod, runs, stepsOk, pfail, pdel>>

NoPod == [exists |-> FALSE, phase |-> "None"]
NewPod == [exists |-> TRUE, phase |-> "Running"]

Init ==
    /\ tr = [attempt |-> 0, podName |-> FALSE, cond |-> "Unknown"]
    /\ pod = NoPod
    /\ runs = [a \in Attempts |-> 0]
    /\ stepsOk = {}
    /\ pfail = 0 /\ pdel = 0

Retriable(t) == t.attempt < Retries
\* retryTaskRun
Retry(t) == [attempt |-> t.attempt + 1, podName |-> FALSE, cond |-> "Unknown"]
\* emitReconcileEvents after a condition is set
After(t) == IF t.cond = "Failed" /\ Retriable(t) THEN Retry(t) ELSE t

----------------------------------------------------------------------------
(* The pod *)

\* The steps end.  With a sidecar the pod stays Running ("StepsDone").
Steps ==
    /\ pod.exists /\ pod.phase = "Running"
    /\ \/ /\ pod' = [pod EXCEPT !.phase = IF Sidecar THEN "StepsDone" ELSE "Succeeded"]
          /\ stepsOk' = stepsOk \cup {tr.attempt}
       \/ /\ pod' = [pod EXCEPT !.phase = "Failed"]
          /\ UNCHANGED stepsOk
    /\ UNCHANGED <<tr, runs, pfail, pdel>>

Delete ==
    /\ pdel < MaxPodDelete /\ pdel' = pdel + 1
    /\ pod.exists /\ pod.phase = "Running"
    /\ pod' = NoPod
    /\ UNCHANGED <<tr, runs, stepsOk, pfail>>

----------------------------------------------------------------------------
(* The TaskRun reconciler, one reconcile per step *)

ReconcileDone ==
    /\ tr.cond \in {"Succeeded", "Failed"}
    /\ Sidecar /\ pod.exists /\ pod.phase = "StepsDone"
    /\ \/ /\ pod' = [pod EXCEPT !.phase = "Succeeded"]      \* sidecars stopped
          /\ UNCHANGED <<tr, runs, pfail>>
       \/ /\ pfail < MaxPatchFail /\ pfail' = pfail + 1
          /\ IF FixSticky THEN UNCHANGED <<tr, runs, pod>>
             ELSE LET t == After([tr EXCEPT !.cond = "Failed"]) IN
                  \* a retry creates the next pod in a later reconcile
                  /\ tr' = t
                  /\ pod' = IF t.attempt # tr.attempt THEN NoPod ELSE pod
                  /\ UNCHANGED runs
    /\ UNCHANGED <<stepsOk, pdel>>

CreatePod ==
    /\ tr.cond = "Unknown" /\ ~tr.podName
    /\ pod' = NewPod
    /\ tr' = [tr EXCEPT !.podName = TRUE]
    /\ runs' = [runs EXCEPT ![tr.attempt] = @ + 1]
    /\ UNCHANGED <<stepsOk, pfail, pdel>>

PodGone ==
    /\ tr.cond = "Unknown" /\ tr.podName /\ ~pod.exists
    /\ IF FixRecreate
         THEN /\ tr' = After([tr EXCEPT !.cond = "Failed"])
              /\ UNCHANGED <<pod, runs>>
         ELSE /\ pod' = NewPod                                \* same name
              /\ runs' = [runs EXCEPT ![tr.attempt] = @ + 1]
              /\ UNCHANGED tr
    /\ UNCHANGED <<stepsOk, pfail, pdel>>

PodResult ==
    /\ tr.cond = "Unknown" /\ tr.podName /\ pod.exists
    /\ pod.phase # "Running"
    /\ tr' = After([tr EXCEPT !.cond = IF pod.phase = "Failed" THEN "Failed" ELSE "Succeeded"])
    /\ pod' = IF tr'.attempt # tr.attempt THEN NoPod ELSE pod
    /\ UNCHANGED <<runs, stepsOk, pfail, pdel>>

Reconcile == ReconcileDone \/ CreatePod \/ PodGone \/ PodResult

Next == Steps \/ Delete \/ Reconcile

Spec == Init /\ [][Next]_vars /\ WF_vars(Reconcile) /\ WF_vars(Steps)

----------------------------------------------------------------------------
(* Properties *)

TypeOK == tr.cond \in {"Unknown", "Succeeded", "Failed"}

\* A TaskRun that reported Succeeded stays Succeeded.
SucceededSticky == [][tr.cond = "Succeeded" => tr'.cond = "Succeeded"]_vars

\* The steps of an attempt run once.
NoRerun == \A a \in Attempts : runs[a] <= 1

\* An attempt whose steps succeeded is the last one.
NoRetryAfterSuccess == \A a \in stepsOk : tr.attempt = a

\* Every TaskRun ends.
Completes == <>[](tr.cond # "Unknown")

NotRetried == tr.attempt = 0
=============================================================================
