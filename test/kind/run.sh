#!/bin/sh
# Run functional tests against a throwaway kind cluster.
#   test/kind/run.sh            # create cluster, test, delete cluster
#   KEEP_CLUSTER=1 test/kind/run.sh
#   test/kind/run.sh multinode   # only matching kitchen instances
set -eu
cd "$(dirname "$0")"
CLUSTER=kitchen-k8s
export KUBECONFIG="$PWD/.kitchen/kind-kubeconfig"
mkdir -p .kitchen
if ! kind get clusters | grep -qx "$CLUSTER"; then
  kind create cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" --wait 120s
fi
kubectl --context "kind-$CLUSTER" create namespace kitchen-functional --dry-run=client -o yaml \
  | kubectl --context "kind-$CLUSTER" apply -f -
cleanup() { [ -n "${KEEP_CLUSTER:-}" ] || kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG"; }
trap cleanup EXIT
# Labels and annotations reach the API server.
if [ -z "$*" ] || echo "$*" | grep -q isolated; then
  KITCHEN_YAML=kitchen.yml bundle exec kitchen create isolated-debian-12 >/dev/null
  ns=$(kubectl --context "kind-$CLUSTER" get ns -l kitchen-kubernetes/instance=isolated-debian-12 -o name)
  test "$(kubectl --context "kind-$CLUSTER" get "$ns" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}/{.metadata.labels.team}/{.metadata.annotations.example\.com/ttl}')" = privileged/salt/1h
  test "$(kubectl --context "kind-$CLUSTER" -n "${ns#namespace/}" get pods -o jsonpath='{.items[0].metadata.labels.kitchen-suite}/{.items[0].metadata.annotations.example\.com/ci-job}')" = isolated/local
  KITCHEN_YAML=kitchen.yml bundle exec kitchen destroy isolated-debian-12 >/dev/null
  echo "metadata ok"
fi
# Live kitchen-multinode-core contract checks of the driver.
KITCHEN_KUBERNETES_CONTEXT="kind-$CLUSTER" bundle exec rspec ../../spec/integration
rm -rf .kitchen/downloads
KITCHEN_YAML=kitchen.yml bundle exec kitchen test --concurrency 3 --destroy always "$@"
# Nothing may be left behind in the shared namespace.
kubectl --context "kind-$CLUSTER" -n kitchen-functional wait --for=delete pod,service \
  -l heritage=kitchen-kubernetes --timeout=120s
test -z "$(kubectl --context "kind-$CLUSTER" -n kitchen-functional get pod,service -l heritage=kitchen-kubernetes -o name)"
echo "cleanup ok"
# The isolated suite downloads a file from its pod.
if [ -z "$*" ] || echo "$*" | grep -q isolated; then
  test "$(cat .kitchen/downloads/testfile)" = "I am a teapot"
  echo "download ok"
fi
