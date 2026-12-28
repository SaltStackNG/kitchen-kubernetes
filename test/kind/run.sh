#!/bin/sh
# Run functional tests against a throwaway kind cluster.
#   test/kind/run.sh            # create cluster, test, delete cluster
#   KEEP_CLUSTER=1 test/kind/run.sh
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
rm -rf .kitchen/downloads
KITCHEN_YAML=kitchen.yml bundle exec kitchen test --concurrency 3 --destroy always "$@"
# The isolated suite downloads a file from its pod.
if [ -z "$*" ] || echo "$*" | grep -q isolated; then
  test "$(cat .kitchen/downloads/testfile)" = "I am a teapot"
  echo "download ok"
fi
