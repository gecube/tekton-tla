#!/bin/zsh
# kind cluster with Tekton Pipelines and Shipwright Build, own kubeconfig in
# this folder.  ./up.zsh up | executor TaskRun|PipelineRun | down
set -eu
cd ${0:A:h}
export KUBECONFIG=$PWD/kubeconfig
CLUSTER=${CLUSTER:-tla-tekton}
TEKTON=${TEKTON:-v1.19.0}
SHP=${SHP:-v0.22.2}
mkdir -p cache
case ${1:-up} in
up)
  kind get clusters | grep -qx $CLUSTER || \
    kind create cluster --name $CLUSTER --image kindest/node:v1.37.0 --kubeconfig $KUBECONFIG
  [[ -s cache/tekton-$TEKTON.yaml ]] || \
    curl -fsSL -o cache/tekton-$TEKTON.yaml https://github.com/tektoncd/pipeline/releases/download/$TEKTON/release.yaml
  [[ -s cache/shp-$SHP.yaml ]] || \
    curl -fsSL -o cache/shp-$SHP.yaml https://github.com/shipwright-io/build/releases/download/$SHP/release.yaml
  kubectl apply --server-side -f cache/tekton-$TEKTON.yaml >/dev/null
  kubectl -n tekton-pipelines rollout status deploy/tekton-pipelines-controller --timeout=300s
  kubectl -n tekton-pipelines rollout status deploy/tekton-pipelines-webhook --timeout=300s
  kubectl apply --server-side -f cache/shp-$SHP.yaml >/dev/null
  kubectl -n shipwright-build rollout status deploy/shipwright-build-controller --timeout=300s
  kubectl get ns tla >/dev/null 2>&1 || kubectl create ns tla
  ;;
executor)
  kubectl -n shipwright-build set env deploy/shipwright-build-controller BUILDRUN_EXECUTOR=${2:?TaskRun or PipelineRun}
  kubectl -n shipwright-build rollout status deploy/shipwright-build-controller --timeout=300s
  ;;
down)
  kind delete cluster --name $CLUSTER
  ;;
esac
