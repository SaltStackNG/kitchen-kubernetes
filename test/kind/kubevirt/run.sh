#!/bin/sh
# Run KubeVirt functional tests against a throwaway kind cluster.
#   test/kind/kubevirt/run.sh
#   KEEP_CLUSTER=1 test/kind/kubevirt/run.sh
#   test/kind/kubevirt/run.sh mixed   # only matching kitchen instances
#   test/kind/kubevirt/run.sh ssh     # only the SSH to container node tests
#
# Needs: kind, kubectl, docker, ssh-keygen, /dev/kvm on the host.
set -eu
cd "$(dirname "$0")"
CLUSTER=kitchen-k8s
export KUBECONFIG="$PWD/.kitchen/kind-kubeconfig"
mkdir -p .kitchen

# --- cluster -----------------------------------------------------------
if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  # Pass /dev/kvm into the node so KubeVirt can use hardware virtualisation.
  cat <<'YAML' | kind create cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" --config /dev/stdin --wait 120s
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
  extraMounts:
  - hostPath: /dev/kvm
    containerPath: /dev/kvm
YAML
fi
CTX="kind-$CLUSTER"
k() { kubectl --context "$CTX" "$@"; }
cleanup() { [ -n "${KEEP_CLUSTER:-}" ] || kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG"; }
trap cleanup EXIT

# --- KubeVirt -----------------------------------------------------------
KUBEVIRT_VERSION=$(curl -sL https://storage.googleapis.com/kubevirt-prow/release/kubevirt/kubevirt/stable.txt)
if ! k get namespace kubevirt >/dev/null 2>&1; then
  echo "Installing KubeVirt $KUBEVIRT_VERSION ..."
  k apply --server-side -f "https://github.com/kubevirt/kubevirt/releases/download/$KUBEVIRT_VERSION/kubevirt-operator.yaml"
  k apply --server-side -f "https://github.com/kubevirt/kubevirt/releases/download/$KUBEVIRT_VERSION/kubevirt-cr.yaml"
  # Enable software emulation fallback (kind nodes may lack nested virt).
  k -n kubevirt patch kubevirt kubevirt --type merge \
    -p '{"spec":{"configuration":{"developerConfiguration":{"useEmulation":true}}}}'
  echo "Waiting for KubeVirt to become ready ..."
  k -n kubevirt wait kubevirt kubevirt --for condition=Available --timeout=300s
fi

# --- MetalLB (for load_balancer access) ---------------------------------
if ! k get namespace metallb-system >/dev/null 2>&1; then
  echo "Installing MetalLB ..."
  k apply -f https://raw.githubusercontent.com/metallb/metallb/v0.14.9/config/manifests/metallb-native.yaml
  k -n metallb-system wait deploy controller --for condition=Available --timeout=120s
  # Give MetalLB a pool from the kind docker network (IPv4 only).
  subnet=$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' | tr ' ' '\n' | grep -v : | head -1)
  prefix=$(echo "$subnet" | cut -d. -f1-2)
  cat <<YAML | k apply -f -
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: kind-pool
  namespace: metallb-system
spec:
  addresses:
  - $prefix.255.200-$prefix.255.250
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: kind-l2
  namespace: metallb-system
YAML
fi

# --- run tests ----------------------------------------------------------
# Filters naming only SSH to container node tests skip the VM suites.
ssh_only() { [ -n "$*" ] && echo "$*" | grep -qxE 'ssh|container|stand|no-sshd'; }
if ! ssh_only "$@"; then
  echo "Running KubeVirt kitchen tests ..."
  KITCHEN_YAML=kitchen.yml bundle exec kitchen test --concurrency 2 --destroy always "$@"
  echo "kubevirt tests ok"
fi

# --- SSH to container nodes ----------------------------------------------
SSH_IMAGE=kitchen-kubernetes/sshd-test:debian-12
if [ -z "$*" ] || ssh_only "$@"; then
  docker build -q -t "$SSH_IMAGE" ../ssh >/dev/null
  kind load docker-image "$SSH_IMAGE" --name "$CLUSTER" >/dev/null
  KUBECONFIG="$KUBECONFIG" KITCHEN_KUBERNETES_CONTEXT="$CTX" KITCHEN_KUBERNETES_SSH_IMAGE="$SSH_IMAGE" \
    bundle exec rspec ../../../spec/integration -e 'container.ssh'
  cd ../ssh
  export KITCHEN_YAML=kitchen.yml
  # An image without sshd fails create with a clear message.
  bundle exec kitchen create no-sshd >/dev/null 2>&1 && { echo "no-sshd: create succeeded" >&2; exit 1; }
  grep -q 'has no sshd at /usr/sbin/sshd' .kitchen/logs/no-sshd-debian-12.log
  bundle exec kitchen destroy no-sshd >/dev/null
  echo "no-sshd ok"
  bundle exec kitchen test container --destroy always
  bundle exec kitchen create stand
  # kitchen exec and login reach every node over SSH.
  test "$(KITCHEN_NODE=lb-1 bundle exec kitchen exec stand -c 'echo "x $(hostname) $(whoami)"' | grep '^ *x ' | tr -s ' ')" = " x lb-1 root"
  printf 'echo LOGIN $(hostname) $(whoami)\nexit\n' | KITCHEN_NODE=lb-1 bundle exec kitchen login stand 2>&1 | grep -aq 'LOGIN lb-1 root'
  printf 'echo LOGIN $(hostname) $(whoami)\nexit\n' | KITCHEN_NODE=master-1 bundle exec kitchen login stand 2>&1 | grep -aq 'LOGIN master-1 kitchen'
  bundle exec kitchen test stand --destroy always
  test -z "$(ls .kitchen/*.key 2>/dev/null)"
  echo "container ssh tests ok"
fi