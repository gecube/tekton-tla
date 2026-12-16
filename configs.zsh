#!/bin/zsh
# Writes cfg/*.cfg for PipelineRunMatrix.tla.
# cfg NAME CFAIL SFAIL CRASH CANCEL FINISH FIXNAMES FIXCANCEL CHECKS...
set -eu
cd ${0:A:h}
mkdir -p cfg
cfg() {
  local name=$1 cf=$2 sf=$3 cr=$4 cancel=$5 finish=$6 fn=$7 fc=$8
  shift 8
  {
    print "SPECIFICATION Spec"
    print "CONSTANTS"
    print "  N = ${N:-2}  MaxCreateFail = $cf  MaxStatusFail = $sf  MaxCrash = $cr"
    print "  UserCancel = $cancel  FairFinish = $finish  FixNames = $fn  FixCancel = $fc"
    print "INVARIANT TypeOK"
    local c
    for c in $@; do
      case $c in
        CancelReaches|Completes|NoChildAfterDone) print "PROPERTY $c" ;;
        *) print "INVARIANT $c" ;;
      esac
    done
  } > cfg/$name.cfg
}
SAFE=(SucceededMeansAllRan NoChildAfterDone)
#    name               cf sf cr cancel finish fixN  fixC
cfg Base                0  0  0  FALSE  TRUE   FALSE FALSE $SAFE Completes
cfg StatusFail          0  1  0  FALSE  TRUE   FALSE FALSE $SAFE Completes
cfg CreateFail          1  0  0  FALSE  TRUE   FALSE FALSE SucceededMeansAllRan
cfg CrashFanOut         0  0  1  FALSE  TRUE   FALSE FALSE SucceededMeansAllRan
cfg CreateFailFix       1  1  1  FALSE  TRUE   TRUE  FALSE $SAFE Completes
cfg Cancel              0  0  0  TRUE   FALSE  FALSE FALSE $SAFE CancelReaches
cfg CancelStatusFail    0  1  0  TRUE   FALSE  FALSE FALSE CancelReaches
cfg CancelCrash         0  0  1  TRUE   FALSE  FALSE FALSE CancelReaches
cfg CancelFix           0  1  1  TRUE   FALSE  FALSE TRUE  NoChildAfterDone CancelReaches
cfg AllFix              1  1  1  TRUE   FALSE  TRUE  TRUE  $SAFE CancelReaches
cfg AllFixComplete      1  1  1  TRUE   TRUE   TRUE  TRUE  Completes
cfg ReachSucceeded      0  0  0  FALSE  TRUE   FALSE FALSE NotSucceeded
cfg ReachFixCancelled   1  1  1  TRUE   FALSE  TRUE  TRUE  NotCancelled

# TaskRunPod.tla: pcfg NAME RETRIES SIDECAR PATCHFAIL PODDELETE FIXSTICKY FIXRECREATE CHECKS...
pcfg() {
  local name=$1 r=$2 sc=$3 pf=$4 pd=$5 fs=$6 fr=$7
  shift 7
  {
    print "SPECIFICATION Spec"
    print "CONSTANTS"
    print "  Retries = $r  Sidecar = $sc  MaxPatchFail = $pf  MaxPodDelete = $pd"
    print "  FixSticky = $fs  FixRecreate = $fr"
    print "INVARIANT TypeOK"
    local c
    for c in $@; do
      case $c in
        SucceededSticky|Completes) print "PROPERTY $c" ;;
        *) print "INVARIANT $c" ;;
      esac
    done
  } > cfg/$name.cfg
}
TSAFE=(SucceededSticky NoRerun NoRetryAfterSuccess Completes)
#     name                 retries sidecar pf pd fixS  fixR
pcfg TrBase               1       TRUE    0  0  FALSE FALSE $TSAFE
pcfg TrSidecarFail        0       TRUE    1  0  FALSE FALSE SucceededSticky
pcfg TrSidecarFailRetry   1       TRUE    1  0  FALSE FALSE NoRetryAfterSuccess
pcfg TrSidecarFix         1       TRUE    2  0  TRUE  FALSE $TSAFE
pcfg TrPodDeleted         0       FALSE   0  1  FALSE FALSE NoRerun
pcfg TrPodDeletedFix      1       TRUE    0  2  FALSE TRUE  $TSAFE
pcfg TrAllFix             1       TRUE    2  2  TRUE  TRUE  $TSAFE
pcfg ReachTrRetried       1       TRUE    0  0  FALSE FALSE NotRetried
