#!/bin/zsh
# Every bug config must still find its bug, every fix config must pass, every
# Reach* config must reach its situation.
set -u
cd ${0:A:h}
./configs.zsh
mkdir -p logs
fail=0
check() {
  local out
  out=$(MODULE=$MODULE ./run.zsh $1 2>&1)
  print -r -- "$out" > logs/$1.log
  if print -r -- "$out" | grep -q "$2" && ! print -r -- "$out" | grep -q 'changed while it is specified as UNCHANGED'; then
    printf 'ok    %-22s %s\n' $1 "$(print -r -- $out | grep -Eo '[0-9,]+ distinct states found' | tail -1)"
  else
    printf 'FAIL  %-22s expected: %s\n' $1 "$2"
    print -r -- "$out" | grep -E 'Error|violated|exception' | head -5
    fail=1
  fi
}
OK()    { check $1 'No error has been found'; }
BUG()   { check $1 "Invariant $2 is violated"; }
LIVE()  { check $1 'Temporal properties were violated'; }
REACH() { check $1 "Invariant $2 is violated"; }

MODULE=PipelineRunMatrix
OK    Base
OK    StatusFail
BUG   CreateFail SucceededMeansAllRan
BUG   CrashFanOut SucceededMeansAllRan
OK    CreateFailFix
LIVE  Cancel
LIVE  CancelStatusFail
LIVE  CancelCrash
OK    CancelFix
OK    AllFix
OK    AllFixComplete
REACH ReachSucceeded NotSucceeded
REACH ReachFixCancelled NotCancelled

MODULE=TaskRunPod
ACT()   { check $1 "Action property $2 is violated"; }
OK    TrBase
ACT   TrSidecarFail SucceededSticky
BUG   TrSidecarFailRetry NoRetryAfterSuccess
OK    TrSidecarFix
BUG   TrPodDeleted NoRerun
OK    TrPodDeletedFix
OK    TrAllFix
REACH ReachTrRetried NotRetried
exit $fail
