#!/bin/zsh
# Scenarios on the kind stand (./up.zsh up first).  ./scenarios.zsh NAME
set -eu
cd ${0:A:h}
export KUBECONFIG=$PWD/kubeconfig
IMG=${IMG:-busybox:1.37}

freshns() {
  kubectl delete ns $1 --ignore-not-found --wait=true >/dev/null
  kubectl create ns $1 >/dev/null
}
waitdone() {  # kind name ns timeout
  local i
  for i in {1..$4}; do
    local st=$(kubectl -n $3 get $1 $2 -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' 2>/dev/null)
    [[ $st == True || $st == False ]] && return 0
    sleep 1
  done
  return 1
}
cond() {  # kind name ns
  kubectl -n $3 get $1 $2 -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status} {.status.conditions[?(@.type=="Succeeded")].reason}: {.status.conditions[?(@.type=="Succeeded")].message}'
}

task() {  # ns: a Task that echoes its param and sleeps
  kubectl -n $1 apply -f - >/dev/null <<YAML
apiVersion: tekton.dev/v1
kind: Task
metadata: {name: echo}
spec:
  params: [{name: x, default: "-"}, {name: secs, default: "5"}]
  steps:
  - name: echo
    image: $IMG
    script: |
      echo "combination \$(params.x)"; sleep \$(params.secs)
YAML
}

matrixpr() {  # ns name n secs
  local i items=()
  for i in {1..$3}; do items+=("\"c$i\""); done
  kubectl -n $1 create -f - >/dev/null <<YAML
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata: {name: $2}
spec:
  pipelineSpec:
    tasks:
    - name: fan
      taskRef: {name: echo}
      params: [{name: secs, value: "$4"}]
      matrix:
        params: [{name: x, value: [${(j:, :)items}]}]
YAML
}

case ${1:?scenario} in

# A ResourceQuota on the TaskRun count lets 2 of 3 combinations be created.
matrix-quota)
  ns=tla-mq; freshns $ns; task $ns
  kubectl -n $ns create quota taskruns --hard=count/taskruns.tekton.dev=2 >/dev/null
  matrixpr $ns mq 3 5
  waitdone pipelinerun mq $ns 180 || print "not done after 180 s"
  print "PipelineRun: $(cond pipelinerun mq $ns)"
  print "childReferences: $(kubectl -n $ns get pr mq -o jsonpath='{.status.childReferences[*].name}')"
  print "TaskRuns:"; kubectl -n $ns get taskruns --no-headers -o 'custom-columns=NAME:.metadata.name,OK:.status.conditions[0].status,REASON:.status.conditions[0].reason'
  print "quota events:"; kubectl -n $ns get events --field-selector involvedObject.name=mq -o jsonpath='{range .items[*]}{.reason}: {.message}{"\n"}{end}' | grep -i -m3 quota || true
  ;;

# Cancel a PipelineRun at a random moment while it creates N TaskRuns.
# RUNS=10 N=20 MAXMS=600 ./scenarios.zsh matrix-cancel
matrix-cancel)
  ns=tla-mc; freshns $ns; task $ns
  runs=${RUNS:-10} n=${N:-20} maxms=${MAXMS:-600}
  orphans=0 hit=0
  for r in {1..$runs}; do
    name=mc$r
    ms=$(( RANDOM % maxms ))
    matrixpr $ns $name $n 60
    sleep $(( ms / 1000.0 ))
    kubectl -n $ns patch pr $name --type merge -p '{"spec":{"status":"Cancelled"}}' >/dev/null
    waitdone pipelinerun $name $ns 60 || true
    sleep 3
    refs=$(kubectl -n $ns get pr $name -o jsonpath='{.status.childReferences[*].name}' | wc -w | tr -d ' ')
    trs=$(kubectl -n $ns get taskruns -l tekton.dev/pipelineRun=$name -o jsonpath='{range .items[*]}{.metadata.name} {.spec.status} {.status.conditions[0].reason}{"\n"}{end}')
    total=$(print -r -- $trs | grep -c . || true)
    running=$(print -r -- $trs | awk '$2 != "TaskRunCancelled" && $3 != "Succeeded" && $3 != "Failed" && $3 != "TaskRunCancelled"' | grep -c . || true)
    print "run $r: cancel after ${ms} ms, PipelineRun $(cond pipelinerun $name $ns | cut -c1-40), childRefs $refs, TaskRuns $total, not cancelled and still running $running"
    (( running > 0 )) && { orphans=$(( orphans + running )); hit=$(( hit + 1 )); }
    kubectl -n $ns delete pr $name --wait=false >/dev/null
  done
  print "runs with orphaned TaskRuns: $hit of $runs, orphans: $orphans"
  ;;

# A done TaskRun whose sidecar cannot be stopped: the pod UPDATE is refused.
# A ValidatingAdmissionPolicy stands in for any pod UPDATE failure (a webhook
# that is down, apiserver 5xx).  RETRIES=0|1
sidecar-stop)
  ns=tla-sc; freshns $ns
  kubectl label ns $ns tla-sidecar=deny >/dev/null
  kubectl apply -f - >/dev/null <<YAML
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: tla-no-image-change}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
    - {apiGroups: [""], apiVersions: ["v1"], operations: ["UPDATE"], resources: ["pods"]}
  validations:
  - expression: "object.spec.containers.map(c, c.image) == oldObject.spec.containers.map(c, c.image)"
    message: "tla: pod UPDATE refused"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: tla-no-image-change}
spec:
  policyName: tla-no-image-change
  validationActions: [Deny]
  matchResources:
    namespaceSelector: {matchLabels: {tla-sidecar: deny}}
YAML
  sleep 2
  kubectl -n $ns create -f - >/dev/null <<YAML
apiVersion: tekton.dev/v1
kind: TaskRun
metadata: {name: sc}
spec:
  retries: ${RETRIES:-1}
  taskSpec:
    sidecars: [{name: side, image: $IMG, script: "sleep 3600"}]
    steps: [{name: work, image: $IMG, script: "echo work done; sleep 5"}]
YAML
  for i in {1..90}; do
    print "$(date +%T) $(cond taskrun sc $ns | cut -c1-90) retries=$(kubectl -n $ns get tr sc -o jsonpath='{.status.retriesStatus[*].conditions[0].reason}')"
    st=$(kubectl -n $ns get tr sc -o jsonpath='{.status.conditions[0].status}')
    [[ $st == False ]] && break
    sleep 2
  done | uniq -f1
  print "pods:"; kubectl -n $ns get pods --no-headers
  print "pod logs of step work:"; for p in $(kubectl -n $ns get pods -o name); do print "  $p: $(kubectl -n $ns logs $p -c step-work 2>/dev/null)"; done
  ;;

# A running TaskRun pod is deleted (FORCE=1: grace 0, like pod GC after a
# lost node; FORCE=0: graceful, like an eviction).
pod-delete)
  ns=tla-pd; freshns $ns
  kubectl -n $ns create -f - >/dev/null <<YAML
apiVersion: tekton.dev/v1
kind: TaskRun
metadata: {name: pd}
spec:
  retries: 0
  taskSpec:
    steps: [{name: work, image: $IMG, script: "echo started at \$(date +%T); sleep 20; echo finished"}]
YAML
  for i in {1..60}; do [[ $(kubectl -n $ns get pod pd-pod -o jsonpath='{.status.phase}' 2>/dev/null) == Running ]] && break; sleep 1; done
  sleep 5
  uid1=$(kubectl -n $ns get pod pd-pod -o jsonpath='{.metadata.uid}')
  if [[ ${FORCE:-1} == 1 ]]; then kubectl -n $ns delete pod pd-pod --grace-period=0 --force >/dev/null 2>&1
  else kubectl -n $ns delete pod pd-pod --wait=false >/dev/null; fi
  waitdone taskrun pd $ns 90 || print "not done after 90 s"
  uid2=$(kubectl -n $ns get pod pd-pod -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
  print "TaskRun: $(cond taskrun pd $ns)"
  print "retriesStatus: $(kubectl -n $ns get tr pd -o jsonpath='{.status.retriesStatus}')"
  print "pod uid before delete $uid1, after ${uid2:-none}"
  print "step log of the pod now: $(kubectl -n $ns logs pd-pod -c step-work 2>/dev/null | tr '\n' ' ')"
  ;;

*) print "unknown scenario $1"; exit 2 ;;
esac
