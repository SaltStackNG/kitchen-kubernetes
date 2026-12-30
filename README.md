# Kitchen-Kubernetes

[![CI](https://github.com/SaltStackNG/kitchen-kubernetes/actions/workflows/ci.yml/badge.svg)](https://github.com/SaltStackNG/kitchen-kubernetes/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache_2-blue.svg)](https://www.apache.org/licenses/LICENSE-2.0)

A [Test Kitchen](https://kitchen.ci/) driver for testing on top of a Kubernetes
cluster. Every instance is a pod reached with `kubectl exec`; with a topology, an
instance is a [multi-node](#multi-node) stand of several pods. It works with any
provisioner and verifier that use the Kitchen transport (shell, Salt, Chef, ...).

This is the SaltStackNG fork of
[coderanger/kitchen-kubernetes](https://github.com/coderanger/kitchen-kubernetes).
Version 2 is not published on RubyGems: the `kitchen-kubernetes` gem there is the
original 1.x.

## Quick Start

It needs Ruby >= 3.1, Test Kitchen >= 4.3, `kubectl` and `rsync`. Add the driver to
your `Gemfile` from git:

```ruby
gem 'kitchen-kubernetes', git: 'https://github.com/SaltStackNG/kitchen-kubernetes.git'
gem 'kitchen-multinode-core', git: 'https://github.com/SaltStackNG/kitchen-multinode-core.git'
```

Then configure your `.kitchen.yml` to use the driver:

```yaml
driver:
  name: kubernetes
```

No other options should be required for the default case but [see below](#options)
for more information on available configuration options.

## Options

You can customize things by setting additional options in the `driver` section,
for example:

```yaml
driver:
  name: kubernetes
  kubectl_command: ~/bin/kubectl
  chef_version: 13.5.21
```

* `cache_path` - Host path for the Chef installation cache. See [below](#chef-install). *(default: /data/chef/%{chef_version})*
* `cache_volume` - Kubernetes [volume](https://kubernetes.io/docs/api-reference/v1.8/#volume-v1-core) description for the Chef install volume. *(default: auto-generated)*
* `check_permissions` - Check the needed Kubernetes permissions with `kubectl auth can-i` before creating anything, see [Permissions](#permissions). *(default: true)*
* `chef_install` - Add the Chef install init container and volume: `auto` (only for Chef provisioners), `true` or `false`. *(default: auto)*
* `chef_image` - Docker data image to get the Chef installation from. *(default: chef/chef)*
* `chef_version` - Version of the Chef data image to use. *(default: latest)*
* `container` - Settings of container nodes, such as sshd in the pod, see [SSH to container nodes](#ssh-to-container-nodes). *(default: none)*
* `context` - Kubectl configuration context to use. *(default: current-context)*
* `image` - Image for the main container of the instance's pod. *(default: from `images`, else based on the platform name and version)*
* `images` - Images by platform name, as `image:tag` or `{oci: image:tag, containerDisk: image:tag}` (`containerDisk` for KubeVirt VMs, falling back to `quay.io/containerdisks/<name>:<version>`); also used for multi-node nodes with their own `platform`. *(default: none)*
* `init_system` - Init system to activate in the default container. See #systemd. *(default: nil)*
* `labels` / `annotations` - Added to every resource the driver creates (namespace, pods, services), see [Labels and annotations](#labels-and-annotations). *(default: none)*
* `vm` - Settings of KubeVirt VM nodes, see [KubeVirt VMs](#kubevirt-vms). *(default: none)*
* `kubectl_command` - Path to the `kubectl` command to use. *(default: kubectl)*
* `namespace` - Where the test pods run, see [Namespaces](#namespaces). *(default: the kubeconfig context's namespace)*
* `namespace_per_instance` - Deprecated, use `namespace: {mode: per_instance}`.
* `pod_name` - Name of the generated pod. *(default: auto-generate)*
* `pod_ready_timeout` - Seconds to wait for the pod to reach `Running` before failing. *(default: 600)*
* `pod_template` - Path to the Erb template to create the pod. See [below](#pod). *(default: internal)*
* `replace_ssh_transport` - Replace Kitchen's default `ssh` transport with the Kubernetes transport. Set to `false` to keep `ssh`, for example to reach pods over SSH (see [SSH to container nodes](#ssh-to-container-nodes)). Never replaced while `container.ssh` is on. *(default: true)*
* `rsync_command` - Path to the `rsync` command to use. *(default: rsync)*
* `rsync_image` - Docker image to use for the rsync container in the pod. *(default: kitchenkubernetes/rsync)*
* `rsync_rsh` - Remote shell command rsync uses to reach the pod. *(default: auto-generated from `kubectl_command` and `context`)*

## Namespaces

```yaml
driver:
  name: kubernetes
  namespace:
    mode: shared        # shared (default) or per_instance
    name: kitchen-ci    # shared only; omit to use the kubeconfig context's namespace
    prefix: kitchen     # per_instance only (default: kitchen)
    labels: {pod-security.kubernetes.io/enforce: privileged}  # per_instance only
    annotations: {janitor/ttl: 4h}                            # per_instance only
```

* `mode: shared` runs every instance in one existing namespace (`name`). Only the
  pods and services an instance created are deleted on destroy.
* `mode: per_instance` creates a namespace for each instance and deletes it, with
  everything in it, on destroy or when create fails. This needs permission to create
  and delete namespaces. Namespaces are named `<prefix>-<instance>-<random>`, with the
  instance part shortened to fit 63 characters. The prefix must be at most 40
  lowercase letters, digits and `-`, starting with a letter.

`namespace: kitchen-ci` is short for `{mode: shared, name: kitchen-ci}`. Kitchen deep
merges the common, platform and suite `driver` blocks, so settings of the other mode
can be left over (for example a common `name` under a suite's `mode: per_instance`);
they are ignored with a warning. Unknown settings or modes are rejected before anything
is created.

## Permissions

Before creating anything the driver asks `kubectl auth can-i` for the permissions it
needs and reports all missing ones in one error:

| Namespace mode | Permissions |
|---|---|
| `shared` | `create`, `get`, `delete` on `pods` and `create` on `pods/exec` in the namespace; for multi-node stands also `create` and `delete` on `services` |
| `per_instance` | `create` and `delete` on `namespaces` (rights inside the new namespace cannot be checked before it exists) |

Set `check_permissions: false` if `kubectl auth can-i` does not give reliable answers
on your cluster.

## Labels and annotations

```yaml
driver:
  name: kubernetes
  labels:
    team: salt
    kitchen-suite: "%{suite}"
  annotations:
    example.com/ci-job: "<%= ENV['CI_JOB_ID'] %>"
```

`labels` and `annotations` go on every resource the driver creates; `namespace.labels`
and `namespace.annotations` only on a per-instance namespace (for example Pod Security
Admission or service mesh injection settings). Values may use `%{instance}`, `%{suite}`
and `%{platform}`; strings, numbers and booleans are accepted. Keys and label values are
checked against the Kubernetes rules before anything is created.

The driver always sets its own labels, which it uses to find and clean up resources:
`kitchen-kubernetes/managed-by`, `kitchen-kubernetes/instance`, `heritage` and, for
multi-node stands, `kitchen-kubernetes/stand` and `kitchen-kubernetes/node`. Keys in the
`kitchen-kubernetes/` prefix, `heritage` and the `coderanger.net/kitchen-*` annotations
are reserved: setting them is a configuration error.

## Chef Install

This only applies when the pod gets a Chef install, see the `chef_install` option; by
default that is the case only for Chef provisioners.

In a similar fashion to [`kitchen-dokken`](https://github.com/someara/kitchen-dokken/),
this driver uses the `chef/chef` Docker Hub images instead of the normal Chef
installers. Unfortunately Kubernetes doesn't support using Docker images as
volumes directly, so there has to be some copying from the data container in to a
volume shared between the data container and main container.

So as to reduce the disk I/O from launching our test pods (a Chef install is
about 50MB so this is ~100MB of file I/O each time) we use a hostPath volume to
give the cache some persistence between test runs. You can control the location
of this hostPath volume using the `cache_path` configuration option:

```yaml
driver:
  name: kubernetes
  cache_path: /home/k8s/chef_cache/%{chef_version}
```

You can also unset `cache_path` to totally disable the cache and use an
`emptyDir` volume instead:

```yaml
driver:
  name: kubernetes
  cache_path: null
```

If you have another shared storage option available, you can also set
`cache_volume` to a Kuberenetes [Volume object]((https://kubernetes.io/docs/api-reference/v1.8/#volume-v1-core))
(minus the `name` field) and that will be used instead:

```yaml
driver:
  name: kubernetes
  cache_volume:
    persistentVolumeClaim:
      claimName: myclaim
```

## Pod

The default pod created for testing involves three containers and two volumes.

The `chef` volume is [discussed above](#chef-install) and contains the `/opt/chef`
folder of the Chef installation. The `kitchen` volume is an `emptyDir` used for
sending files in to the test container.

The `chef` container is an initContainer (meaning it runs before the other two)
which handles copying the Chef install from the data container to the `chef`
volume (with some caching by default so most of the time it does nothing, as mentioned
above). The `rsync` container runs a small image containing nothing but Rsync,
used [as part of the file upload system](#transport). The `default` container is
where Chef is run, as well as the eventual tests.

If overriding the `pod_template` configuration option, make sure your pod template
also includes containers named `default` and `rsync`.

## Transport

Careful observers will note that their `kitchen list` output shows that not just
the driver is set to `Kubernetes`, but the transport is too:

```bash
$ kitchen list
Instance                    Driver      Provisioner  Verifier  Transport   Last Action    Last Error
default-centos-7            Kubernetes  ChefSolo     Busser    Kubernetes  <Not Created>  <None>
```

This transport plugin is configured automatically by the driver for your convenience:
it replaces Kitchen's default `ssh` transport (see `replace_ssh_transport`), while any
other explicitly chosen transport is left alone. You can also select it explicitly with
`transport: {name: kubernetes}`; settings not given in the `transport` section
(`kubectl_command`, `context`, `namespace`, `rsync_command`, `rsync_rsh`) are taken from
the driver. It uses `kubectl exec` for running commands on the test container. For sending
files, rsync is used. The rsync data is also sent over `kubectl exec` to avoid
needing to configure any additional network login services. This uses the `rsync`
container in the pod and the `kitchen` volume. This does require `rsync` is also
installed on your workstation (or where ever `kitchen` is running from).

The `rsync` container only shares the `kitchen` volume (`/tmp/kitchen`) with the
`default` container. Uploads to other paths (for example the provisioner `uploads`
option) are rsynced into a temporary directory on that volume and copied into place
with `cp -a` inside the `default` container. Downloads work the other way round: each
remote path is copied into a temporary directory on the volume and fetched from there.
Temporary directories are removed afterwards.

## Systemd

If you want to enable systemd inside the container, set `init_system: systemd`.
For example:

```yaml
driver:
  name: kubernetes

platforms:
- name: centos-7
  driver:
    init_system: systemd
- name: ubuntu-16.04
  driver:
    init_system: systemd
```

As a word of warning, the default `debian` Docker images do not include systemd,
so you will need to make your own that have it installed if you want to test on
systemd and Debian.

## SSH to container nodes

Pods are normally reached with `kubectl exec` (the Kubernetes transport). With
`container.ssh` the driver also runs sshd in the `default` container, so a whole
stand can use Kitchen's `ssh` transport: for example a container load balancer next
to VM nodes, where standard provisioners reach the controller over SSH, `verifier:
multinode` checks every node through the core `ssh` adapter, and nodes need no
transport of their own.

```yaml
driver:
  name: kubernetes
  namespace: {mode: per_instance}
  replace_ssh_transport: false
  container:
    ssh: auto
    access: load_balancer
  topology:
    controller: lb-1
    nodes:
      lb-1: {kind: container}
      master-1: {kind: vm}
      worker-1: {kind: vm}

transport:
  name: ssh
```

`kitchen create` then, for every container node:

1. uses the instance key of the VMs, `.kitchen/<pod name>.key` (one key per instance;
   the private key never leaves the runner);
2. creates a Secret `<pod>-ssh` with the public key and an sshd drop-in;
3. creates the pod: without an init system its command generates the host keys
   (`ssh-keygen -A`), creates `/run/sshd` and starts
   `sshd -D -e -o AuthorizedKeysFile=/etc/kitchen-ssh/authorized_keys
   -o PermitRootLogin=prohibit-password -o PasswordAuthentication=no` in the
   background; with `init_system: systemd` the image's ssh service starts sshd, which
   reads `/etc/ssh/sshd_config.d/kitchen.conf` from the Secret. The key file is
   mounted on its own (`subPath`), as sshd rejects the world-writable directory of a
   Secret volume;
4. with `access: load_balancer`, creates a `LoadBalancer` Service for port 22 owned
   by the pod;
5. once the pod runs, checks that the image has sshd (`kubectl exec ... test -x`) and
   waits for SSH, up to `pod_ready_timeout`.

The inventory offers both endpoints for a container node, `kubernetes_exec` and `ssh`
(`internal_address` stays `<node>.kitchen-<id>`); each transport takes the first one it
accepts. When the controller (or single node) is a container, `hostname`, `username`
and `ssh_key` in the Kitchen state point at it, so `kitchen login`, `kitchen exec`
(`KITCHEN_NODE=lb-1`) and standard plugins use SSH. `kitchen destroy` deletes the pod,
its Secret and Service and the key.

| Setting | Default | Meaning |
|---|---|---|
| `ssh` | `false` | `true`: run sshd in every container node. `auto`: only when the instance keeps the `ssh` transport, that is `replace_ssh_transport: false` or a controller that is not a container. `false`: pods are reached with `kubectl exec` only, and a container node behind the `ssh` transport is a configuration error |
| `username` | `root` | user Kitchen logs in as; provisioners and verifiers use `sudo` unless it is `root` |
| `sshd_command` | `/usr/sbin/sshd` | path of sshd in the image |
| `access` | `auto` | `pod_ip`, `load_balancer` or `auto`, as for [VMs](#vm-settings) |
| `service_annotations` | `{}` | annotations of the load balancer Service |

Requirements and caveats:

* The image needs `openssh-server` (sshd at `sshd_command`, `ssh-keygen`) and `test`;
  an image without sshd fails create with a message saying so. With systemd, the
  image must enable its ssh service and its `sshd_config` must include
  `/etc/ssh/sshd_config.d/*.conf` (Debian 11+, Ubuntu 20.04+, RHEL 9+ do).
* sshd runs as root and switches users. The PodSecurity `restricted` level does not
  admit such pods; the namespace needs `baseline` or `privileged`. The driver does not
  change namespace labels; with `mode: per_instance` set them with `namespace.labels`,
  for example `pod-security.kubernetes.io/enforce: baseline`.
* The key Secret is mounted with mode `0644`, as sshd reads it as the login user.
* Permissions: `create` and `delete` on `secrets`, and on `services` with
  `access: load_balancer`.

## Multi-node

The driver implements the [kitchen-multinode-core](https://github.com/SaltStackNG/kitchen-multinode-core)
contract. Without a `topology` it creates one pod as before (published as node
`default`). With a topology, every node is a pod in the same namespace:

```yaml
driver:
  name: kubernetes
  namespace: {mode: per_instance}
  topology:
    controller: control
    nodes:
      control: {}
      node-a: {cpus: 2, memory: 1Gi}
      node-b: {platform: ubuntu-24.04}
```

* A headless service `kitchen-<id>` and pods `<node>-<id>` are created; each pod has
  the node name as hostname and is reachable from the other nodes as
  `<node>.kitchen-<id>` (the node's `internal_address` in the inventory).
* `platform` selects the node image from `images` (or `<name>:<version>`); `cpus` and
  `memory` become container requests and limits. Node `options` are not supported.
* Standard (single-node) provisioners and verifiers reach the controller node, or the
  first node when no controller is set. Native ones reach every node through the
  inventory, whose `kubernetes_exec` endpoints (pod, namespace, context, container) are
  described by `lib/kitchen-kubernetes/schemas/endpoint.kubernetes_exec.v1.json`.
* Nodes are containers: reboot, stop, start, snapshot and restore are not available,
  and the driver does not isolate the network of a stand yet (a NetworkPolicy per stand
  is planned).
* Every resource is recorded in the Kitchen state as soon as it exists; destroy (or a
  failed create) deletes them, or the whole namespace with `mode: per_instance`.

## KubeVirt VMs

A node of kind `vm` runs as a [KubeVirt](https://kubevirt.io/) `VirtualMachineInstance`
booted from a containerDisk instead of a pod. Use it when a test needs a real kernel:
systemd and services, kernel modules, sysctl, firewalls, reboots inside the guest.

### Requirements

* KubeVirt installed in the cluster and nodes with `/dev/kvm` (or KubeVirt's software
  emulation, which is very slow).
* A way for the Kitchen runner to reach the VMs over SSH, see `access` below: either the
  runner runs inside the cluster (pod IPs), or the cluster provides `LoadBalancer`
  services (a cloud load balancer, MetalLB, ...).
* `ssh-keygen` on the runner. `kubectl` and `rsync` as for pods.
* A containerDisk with cloud-init (the `quay.io/containerdisks/*` images have it).

### Example

```yaml
driver:
  name: kubernetes
  namespace: {mode: per_instance}
  images:
    debian-12: {containerDisk: quay.io/containerdisks/debian:12}
  vm:
    access: load_balancer
    cpus: 2
    memory: 2Gi
  topology:
    nodes:
      vm: {kind: vm}

# Keep Kitchen's default ssh transport for VMs (do not set transport: kubernetes).

provisioner:
  name: shell

platforms:
- name: debian-12

suites:
- name: default
```

`kitchen create` then:

1. generates an ed25519 key pair in `.kitchen/<vm name>.key` (the private key never
   leaves the runner);
2. creates two Secrets, `<vm name>-ssh` with the public key and `<vm name>-cloudinit`
   with the cloud-init user data;
3. creates the `VirtualMachineInstance` and, with `access: load_balancer`, a
   `LoadBalancer` Service for SSH owned by it;
4. waits for the VM's address, for SSH and for cloud-init to finish.

Kitchen then connects with its ssh transport as `kitchen`, a user with passwordless
sudo created by cloud-init; provisioners and verifiers keep using `sudo`.
`kitchen login` opens an SSH session. `kitchen destroy` deletes the VM, its Service,
its Secrets and the key (or the whole namespace with `mode: per_instance`).

### VM settings

All settings go into the `vm` block of the driver:

| Setting | Default | Meaning |
|---|---|---|
| `access` | `auto` | `pod_ip`: SSH to the VM's IP, for runners inside the cluster. `load_balancer`: a `LoadBalancer` Service per VM. `auto`: `pod_ip` when running inside a cluster (`KUBERNETES_SERVICE_HOST` is set), else `load_balancer` |
| `service_annotations` | `{}` | annotations of the load balancer Service, for example a MetalLB address pool |
| `interface` | `bridge` | `bridge` gives the guest the pod IP, so every VM has its own address; with `masquerade` every guest sees itself as `10.0.2.2` |
| `dns_servers` | `[1.1.1.1, 8.8.8.8]` | nameservers of the guest; `[]` uses the cluster DNS. External servers keep DNS working when the guest runs a Kubernetes of its own that claims the cluster's service range |
| `username` | `kitchen` | user Kitchen logs in as |
| `ssh_key_propagation` | `no_cloud` | how KubeVirt puts the public key into the guest: `no_cloud` through cloud-init (any containerDisk with cloud-init), `qemu_guest_agent` through the QEMU guest agent (the image must run the agent, and `username` must exist or be created by cloud-init) |
| `cloud_config` | `{}` | extra cloud-config merged into the user data, for example `packages` or `runcmd`. There is no size limit, as the user data is passed in a Secret |
| `wait_for_cloud_init` | `true` | wait for `cloud-init status --wait` before create finishes |
| `cpus`, `memory` | `2`, `4Gi` | VM size when the topology node sets no `cpus` or `memory` |

The disk comes from the platform's `containerDisk` in `images`, falling back to
`quay.io/containerdisks/<name>:<version>` (`debian-12` boots
`quay.io/containerdisks/debian:12`). `image_pull_policy` and the first of
`image_pull_secrets` apply to the containerDisk. Node `cpus` and `memory` in the
topology override the `vm` defaults.

### Permissions

In the namespace: `create`, `get` and `delete` on `virtualmachineinstances.kubevirt.io`
and `secrets`, and on `services` for `access: load_balancer`.

### Current limitations

* A VM can only be the single node of an instance for now; VMs in multi-node stands,
  alone or mixed with pods, are not supported yet.
* The permission preflight does not know about VMs yet: in a shared namespace it checks
  the pod permissions. If the account may create VMs but not pods, set
  `check_permissions: false`.
* Node `options` (such as a node selector) are not supported, and reboot, snapshot and
  restore are not available through the Kitchen multi-node lifecycle API.

### Leftovers

Every resource carries the driver's labels. After an interrupted run:

```console
$ kubectl get vmi,svc,secret -l kitchen-kubernetes/managed-by=kitchen-kubernetes
$ kubectl delete vmi,svc,secret -l kitchen-kubernetes/instance=<kitchen instance>
```

and remove the matching `.kitchen/*.key` files.

## FAQ

### Can I use this for testing things other than Chef?

Yes. Any provisioner and verifier that use the Kitchen transport work, for example
the shell provisioner and verifier or kitchen-salt. The Chef install is only added for
Chef provisioners (see `chef_install`).

### Can I test Kubernetes objects like deployments and services?

Not yet, though it is planned. If you have a specific use case in mind, please
open an issue and let me know.

### Will this work with GKE/AKE/etc?

I think so but haven't tested it myself.

### Will this work with minikube or kind?

Yes, just select their kubectl context (`context` option or current-context). The
functional tests in `test/kind/` run against kind.

## Sponsors

Development sponsored by [SAP](https://www.sap.com/).

## License

Copyright 2017, Noah Kantrowitz

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
