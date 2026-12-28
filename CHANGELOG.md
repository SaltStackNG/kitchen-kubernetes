# Changelog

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
