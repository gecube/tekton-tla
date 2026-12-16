--------------------------- MODULE PipelineRunMatrix ---------------------------
(***************************************************************************)
(* One Tekton PipelineRun with one matrixed pipeline task of N            *)
(* combinations: the PipelineRun reconciler, the TaskRuns it creates, a   *)
(* user cancel.                                                            *)
(*                                                                         *)
(* Code: tektoncd/pipeline 719f08b14 (v1.19.0-19), pkg/reconciler/pipelinerun.*)
(*                                                                         *)
(*   GEN = pkg/client/injection/reconciler/pipeline/v1/pipelinerun/        *)
(*         reconciler.go: the PipelineRun comes from the lister (188);     *)
(*         the status is written after ReconcileKind, also when it         *)
(*         returned an error, unless it is unchanged (276); on a conflict  *)
(*         the latest object is read and its whole status replaced with    *)
(*         the desired one (324-352).                                      *)
(*   pipelinerun.go 265      done: nothing to do.                          *)
(*   pipelinerun.go 306-309  cancelled: cancelPipelineRun patches the      *)
(*                           children listed in status.childReferences     *)
(*                           (cancel.go 111-131), marks the PipelineRun    *)
(*                           Cancelled.  This runs before 312.             *)
(*   pipelinerun.go 312      updatePipelineRunStatusFromInformer: TaskRuns *)
(*                           in the lister that are missing from           *)
(*                           childReferences are added (2149-2210).        *)
(*   resolution.go 772,923   the TaskRun names of a pipeline task are the  *)
(*                           names in childReferences if there are any,    *)
(*                           else <pr>-<pt>-0 .. <pr>-<pt>-(N-1).          *)
(*   state.go 406-415        a pipeline task is scheduled only if none of  *)
(*                           its TaskRuns is in the lister.                *)
(*   pipelinerun.go 1347-1388 createTaskRuns creates the names in order    *)
(*                           and stops at the first error; an error that   *)
(*                           is not Invalid/BadRequest is retried (1495).  *)
(*   resolution.go 244-279   a task succeeded if it has TaskRuns and all   *)
(*                           of them succeeded; 284 failed if one failed   *)
(*                           and all are done.                             *)
(*   pipelinerun.go 979,992  condition; childReferences = the TaskRuns the *)
(*                           reconcile found or created.                   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

SetToSeq(S) == CHOOSE f \in [1..Cardinality(S) -> S] : \A i, j \in DOMAIN f : i # j => f[i] # f[j]

CONSTANTS
    N,              \* matrix combinations
    MaxCreateFail,  \* TaskRun Creates that fail with a retryable error
                    \* (quota, throttling, webhook timeout, apiserver 5xx)
    MaxStatusFail,  \* failed PipelineRun status writes
    MaxCrash,       \* controller restarts
    UserCancel,     \* the user may cancel the PipelineRun
    FairFinish,     \* TaskRuns finish eventually
    FixNames,       \* always resolve all N names; create the missing ones,
                    \* AlreadyExists counts as created
    FixCancel       \* the cancel path patches every name the PipelineRun
                    \* can have created, not only childReferences

Combos == 1..N
Done == {"Succeeded", "Failed", "Cancelled"}
Null == [null |-> TRUE]

VARIABLES
    prLog, prSeen,   \* PipelineRun versions and how many the lister has
    trLog,           \* [Combos -> TaskRun versions]
    trStream,        \* every TaskRun write in order: one watch, one stream
    trPos,           \* how much of the stream the lister has applied
    trSeen,          \* [Combos -> versions of that TaskRun in the lister]
    queued,          \* the PipelineRun key is in the workqueue
    pc,
    lpr,             \* the PipelineRun the reconcile read (lister)
    refs,            \* childReferences in memory
    names,           \* TaskRun names resolved for the matrixed task
    found,           \* of those, the ones the lister has
    made,            \* created in this reconcile
    todo,            \* still to create in this reconcile
    desired,         \* status the reconcile will write
    failed,          \* the reconcile returns an error (requeue)
    cfail, sfail, crashes

vars == <<prLog, prSeen, trLog, trStream, trPos, trSeen, queued, pc, lpr, refs, names, found,
          made, todo, desired, failed, cfail, sfail, crashes>>

cur == prLog[Len(prLog)]
prCache == IF prSeen = 0 THEN Null ELSE prLog[prSeen]
Exists(i) == Len(trLog[i]) > 0
tr(i) == trLog[i][Len(trLog[i])]
trCache(i) == IF trSeen[i] = 0 THEN Null ELSE trLog[i][trSeen[i]]
InLister == {i \in Combos : trCache(i) # Null}
Min(S) == CHOOSE x \in S : \A y \in S : x <= y

St(refs_, cond, done) == [refs |-> refs_, cond |-> cond, done |-> done]
Status(p) == St(p.refs, p.cond, p.done)

PrWrite(p) == IF p = cur THEN UNCHANGED prLog
              ELSE prLog' = Append(prLog, [p EXCEPT !.rv = Len(prLog) + 1])
TrWrite(i, t) == IF Exists(i) /\ t = tr(i) THEN UNCHANGED <<trLog, trStream>>
                 ELSE /\ trLog' = [trLog EXCEPT ![i] = Append(@, t)]
                      /\ trStream' = Append(trStream, i)

Init ==
    /\ prLog = << [rv |-> 1, canceled |-> FALSE, refs |-> {}, cond |-> "Unknown", done |-> FALSE] >>
    /\ prSeen = 0
    /\ trLog = [i \in Combos |-> << >>]
    /\ trStream = << >> /\ trPos = 0
    /\ trSeen = [i \in Combos |-> 0]
    /\ queued = FALSE
    /\ pc = "idle" /\ lpr = Null /\ refs = {} /\ names = {} /\ found = {}
    /\ made = {} /\ todo = {} /\ desired = Null /\ failed = FALSE
    /\ cfail = 0 /\ sfail = 0 /\ crashes = 0

Locals == <<lpr, refs, names, found, made, todo, desired, failed>>
Idle == /\ pc' = "idle" /\ lpr' = Null /\ refs' = {} /\ names' = {}
        /\ found' = {} /\ made' = {} /\ todo' = {} /\ desired' = Null
        /\ failed' = FALSE

----------------------------------------------------------------------------
(* Informers: every PipelineRun update and every TaskRun event enqueue the *)
(* PipelineRun.                                                            *)

SyncPr ==
    /\ prSeen < Len(prLog)
    /\ prSeen' = prSeen + 1 /\ queued' = TRUE
    /\ UNCHANGED <<prLog, trLog, trStream, trPos, trSeen, pc, Locals, cfail, sfail, crashes>>

SyncTr ==
    /\ trPos < Len(trStream)
    /\ trPos' = trPos + 1
    /\ trSeen' = [trSeen EXCEPT ![trStream[trPos + 1]] = @ + 1] /\ queued' = TRUE
    /\ UNCHANGED <<prLog, prSeen, trLog, trStream, pc, Locals, cfail, sfail, crashes>>

----------------------------------------------------------------------------
(* User and the TaskRun controller *)

\* The webhook refuses spec changes once the PipelineRun is done.
Cancel ==
    /\ UserCancel /\ ~cur.canceled /\ ~cur.done
    /\ PrWrite([cur EXCEPT !.canceled = TRUE])
    /\ UNCHANGED <<prSeen, trLog, trStream, trPos, trSeen, queued, pc, Locals, cfail, sfail, crashes>>

\* A build takes longer than a reconcile, and a cancel request reaches the
\* TaskRun controller before the build can finish.
Quiet(i) == trSeen[i] = Len(trLog[i]) /\ ~queued /\ pc = "idle" /\ ~tr(i).cancelReq

TStart(i) ==
    /\ Exists(i) /\ tr(i).st = "Pending" /\ Quiet(i)
    /\ TrWrite(i, [tr(i) EXCEPT !.st = "Running"])
    /\ UNCHANGED <<prLog, prSeen, trPos, trSeen, queued, pc, Locals, cfail, sfail, crashes>>

TFinish(i) ==
    /\ Exists(i) /\ tr(i).st = "Running" /\ Quiet(i)
    /\ \E s \in {"Succeeded", "Failed"} : TrWrite(i, [tr(i) EXCEPT !.st = s])
    /\ UNCHANGED <<prLog, prSeen, trPos, trSeen, queued, pc, Locals, cfail, sfail, crashes>>

TCancel(i) ==
    /\ Exists(i) /\ tr(i).cancelReq /\ tr(i).st \in {"Pending", "Running"}
    /\ TrWrite(i, [tr(i) EXCEPT !.st = "Cancelled"])
    /\ UNCHANGED <<prLog, prSeen, trPos, trSeen, queued, pc, Locals, cfail, sfail, crashes>>

----------------------------------------------------------------------------
(* The PipelineRun reconciler *)

Dequeue ==
    /\ pc = "idle" /\ queued /\ prSeen > 0
    /\ queued' = FALSE
    /\ lpr' = prCache
    /\ pc' = "start"
    /\ UNCHANGED <<prLog, prSeen, trLog, trStream, trPos, trSeen, refs, names, found, made, todo,
                   desired, failed, cfail, sfail, crashes>>

\* pipelinerun.go 265, 306-312, resolution.go 772, state.go 406
Start ==
    /\ pc = "start"
    /\ IF lpr.done
         THEN Idle
       ELSE IF lpr.canceled
         THEN /\ refs' = IF FixCancel THEN Combos ELSE lpr.refs
              /\ pc' = "cancel"
              /\ UNCHANGED <<lpr, names, found, made, todo, desired, failed>>
       ELSE LET r  == lpr.refs \cup InLister
                nm == IF FixNames \/ r = {} THEN Combos ELSE r
                f  == nm \cap InLister
            IN /\ refs' = r /\ names' = nm /\ found' = f
               /\ todo' = IF FixNames THEN nm \ f
                          ELSE IF f = {} THEN nm ELSE {}
               /\ pc' = "create"
               /\ UNCHANGED <<lpr, made, desired, failed>>
    /\ UNCHANGED <<prLog, prSeen, trLog, trStream, trPos, trSeen, queued, cfail, sfail, crashes>>

\* cancel.go 44-131: patch spec.status=Cancelled.  NotFound and the
\* immutable-spec error of a finished TaskRun are ignored.
CancelPath ==
    /\ pc = "cancel"
    /\ LET hit == {i \in refs : Exists(i) /\ tr(i).st \notin Done /\ ~tr(i).cancelReq}
       IN /\ trLog' = [i \in Combos |->
                         IF i \in hit THEN Append(trLog[i], [tr(i) EXCEPT !.cancelReq = TRUE])
                         ELSE trLog[i]]
          /\ trStream' = trStream \o SetToSeq(hit)
    /\ desired' = St(lpr.refs, "Cancelled", TRUE)
    /\ pc' = "write"
    /\ UNCHANGED <<prLog, prSeen, trPos, trSeen, queued, lpr, refs, names, found, made,
                   todo, failed, cfail, sfail, crashes>>

\* pipelinerun.go 1347-1388, one Create per step, in order.
Create ==
    /\ pc = "create" /\ todo # {}
    /\ LET i == Min(todo) IN
       IF Exists(i)
         THEN IF FixNames
                THEN todo' = todo \ {i} /\ made' = made \cup {i}
                     /\ UNCHANGED <<trLog, trStream, pc, desired, failed, cfail>>
                ELSE \* AlreadyExists: an ordinary error, stop creating
                     /\ desired' = Status([lpr EXCEPT !.refs = refs])
                     /\ failed' = TRUE /\ pc' = "write"
                     /\ UNCHANGED <<trLog, trStream, todo, made, cfail>>
       ELSE \/ /\ TrWrite(i, [st |-> "Pending", cancelReq |-> FALSE])
               /\ todo' = todo \ {i} /\ made' = made \cup {i}
               /\ UNCHANGED <<pc, desired, failed, cfail>>
            \/ /\ cfail < MaxCreateFail /\ cfail' = cfail + 1
               /\ desired' = Status([lpr EXCEPT !.refs = refs])
               /\ failed' = TRUE /\ pc' = "write"
               /\ UNCHANGED <<trLog, trStream, todo, made>>
    /\ UNCHANGED <<prLog, prSeen, trPos, trSeen, queued, lpr, refs, names, found, sfail, crashes>>

\* pipelinerun.go 979-992 with resolution.go 244-300.  The TaskRuns created
\* in this reconcile count as just started.
TaskSt(i) == IF i \in made THEN "Pending" ELSE trCache(i).st
CondPath ==
    /\ pc = "create" /\ todo = {}
    /\ LET present == found \cup made
           succ == present # {} /\ \A i \in present : TaskSt(i) = "Succeeded"
           fail == (\E i \in present : TaskSt(i) \in {"Failed", "Cancelled"})
                   /\ \A i \in present : TaskSt(i) \in Done
           cond == IF succ THEN "Succeeded" ELSE IF fail THEN "Failed" ELSE "Unknown"
       IN desired' = St(present, cond, cond # "Unknown")
    /\ pc' = "write"
    /\ UNCHANGED <<prLog, prSeen, trLog, trStream, trPos, trSeen, queued, lpr, refs,
                   names, found, made, todo, failed, cfail, sfail, crashes>>

\* GEN 276, 324-352: skip if unchanged; else write, on a conflict re-read and
\* replace the whole status.  The spec (cancel) of the latest object stays.
WriteStatus ==
    /\ pc = "write"
    /\ IF desired = Status(lpr)
         THEN UNCHANGED <<prLog, sfail>> /\ queued' = (queued \/ failed)
       ELSE \/ /\ PrWrite([cur EXCEPT !.refs = desired.refs, !.cond = desired.cond,
                                      !.done = desired.done])
               /\ queued' = (queued \/ failed) /\ UNCHANGED sfail
            \/ /\ sfail < MaxStatusFail /\ sfail' = sfail + 1
               /\ queued' = TRUE /\ UNCHANGED prLog
    /\ Idle
    /\ UNCHANGED <<prSeen, trLog, trStream, trPos, trSeen, cfail, crashes>>

Crash ==
    /\ crashes < MaxCrash /\ crashes' = crashes + 1
    /\ prSeen' = Len(prLog) /\ trSeen' = [i \in Combos |-> Len(trLog[i])]
    /\ trPos' = Len(trStream)
    /\ queued' = TRUE
    /\ Idle
    /\ UNCHANGED <<prLog, trLog, trStream, cfail, sfail>>

Worker == Dequeue \/ Start \/ CancelPath \/ Create \/ CondPath \/ WriteStatus

Next ==
    \/ Worker \/ SyncPr \/ Cancel \/ Crash
    \/ SyncTr
    \/ \E i \in Combos : TStart(i) \/ TFinish(i) \/ TCancel(i)

Fairness ==
    /\ WF_vars(Worker) /\ WF_vars(SyncPr) /\ WF_vars(SyncTr)
    /\ \A i \in Combos : WF_vars(TStart(i)) /\ WF_vars(TCancel(i))
    /\ FairFinish => \A i \in Combos : WF_vars(TFinish(i))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------
(* Properties *)

TypeOK == pc \in {"idle", "start", "cancel", "create", "write"}

\* A PipelineRun that reports Succeeded ran every combination.
SucceededMeansAllRan ==
    cur.cond = "Succeeded" => \A i \in Combos : Exists(i) /\ tr(i).st = "Succeeded"

\* A cancelled PipelineRun leaves no TaskRun running.
CancelReaches ==
    \A i \in Combos :
        (cur.cond = "Cancelled" /\ Exists(i) /\ tr(i).st \in {"Pending", "Running"})
          ~> (Exists(i) /\ (tr(i).cancelReq \/ tr(i).st \in Done))

\* No TaskRun is created for a PipelineRun that is already done.
NoChildAfterDone ==
    [][\A i \in Combos : (~Exists(i) /\ Exists(i)' ) => ~cur.done]_vars

Completes == <>[](cur.done)

NotSucceeded == cur.cond # "Succeeded"
NotCancelled == cur.cond # "Cancelled"
=============================================================================
