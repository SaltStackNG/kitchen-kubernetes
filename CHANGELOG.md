# Changelog

## Unreleased

### Features

* KubeVirt VMs: topology nodes of kind `vm` run as `VirtualMachineInstance`s booted from
  a containerDisk (`images` entries take `containerDisk`), reached over SSH through the
  pod IP or a load balancer Service; settings in the `vm` block. Based on the
  kitchen-kubevirt driver by sidb999.
* Mixed multi-node stands: VM and container nodes in the same topology. VMIs get
  `hostname`/`subdomain` for DNS resolution through the stand's headless service,
  container nodes use `kubernetes_exec`, VM nodes use SSH. Permission preflight
  checks VMI and Secret RBAC when the topology has VM nodes.
* The VM public key and cloud-init user data are passed through Secrets
  (`vm.ssh_key_propagation`: `no_cloud` or `qemu_guest_agent`), without KubeVirt's
  2048 byte limit on inline user data.
* SSH to container nodes: with `container.ssh` (`true`, or `auto` when the instance
  keeps the `ssh` transport) the default container runs sshd with the instance key
  from a Secret, reached through the pod IP or a load balancer Service. Container
  nodes then publish an `ssh` endpoint next to `kubernetes_exec`, the controller's
  `hostname`/`username`/`ssh_key` go into the state, and the `ssh` transport is not
  replaced, so stands of containers and VMs work with one transport. An image without
  sshd fails create with a clear message.
* Preflight rejects container nodes behind the `ssh` transport without
  `container.ssh`, and checks Secret (and, with a load balancer, Service) permissions
  for it.

## 2.0.0

First release of the SaltStackNG fork. Not published on RubyGems; install it from git.

### Breaking changes

* Requires Ruby >= 3.1 and Test Kitchen >= 4.3 (and `kitchen-multinode-core`).
* The driver no longer replaces an explicitly chosen transport, only Kitchen's
  default `ssh` (`replace_ssh_transport: false` keeps it).
* The Chef install init container is only added for Chef provisioners
  (`chef_install`, default `auto`).
* `namespace_per_instance` is deprecated in favour of `namespace: {mode: per_instance}`;
  per-instance namespaces are named `<prefix>-<instance>-<random>`.
* Pod names no longer contain characters invalid in Kubernetes names.

### Features

* Multi-node stands through `kitchen-multinode-core`: a topology becomes a headless
  service and one pod per node, addressable as `<node>.<service>`; Native transport
  with the `kubernetes_exec` v1 endpoint.
* Namespaces: `namespace` block with `mode` (`shared` or `per_instance`), `name`,
  `prefix`, `labels` and `annotations`.
* `labels` and `annotations` on every created resource, with `%{instance}`, `%{suite}`
  and `%{platform}` placeholders; system labels on every resource.
* Permission preflight with `kubectl auth can-i` (`check_permissions`).
* `download` in the transport; `pod_ready_timeout`.

### Fixes

* Loads without the Chef provisioners or Busser (Test Kitchen 3+).
* `context` and `namespace` apply to exec, login, rsync and InSpec.
* Commands run through a shell, so pipes, `&&` and redirects work.
* Uploads to paths outside `/tmp/kitchen` reach the test container.
* Waiting for a pod fails on terminal phases and after a timeout instead of forever.
* No `sudo` in test containers, which run as root.
* systemd runtime volume, ERB deprecation and other pod template fixes.

## 1.0.0

Original release by Noah Kantrowitz, see
[coderanger/kitchen-kubernetes](https://github.com/coderanger/kitchen-kubernetes).
