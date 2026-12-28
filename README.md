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
* `context` - Kubectl configuration context to use. *(default: current-context)*
* `image` - Image for the main container of the instance's pod. *(default: from `images`, else based on the platform name and version)*
* `images` - Images by platform name, as `image:tag` or `{oci: image:tag, containerDisk: image:tag}` (`containerDisk` for KubeVirt VMs, falling back to `quay.io/containerdisks/<name>:<version>`); also used for multi-node nodes with their own `platform`. *(default: none)*
* `init_system` - Init system to activate in the default container. See #systemd. *(default: nil)*
* `labels` / `annotations` - Added to every resource the driver creates (namespace, pods, services), see [Labels and annotations](#labels-and-annotations). *(default: none)*
* `kubectl_command` - Path to the `kubectl` command to use. *(default: kubectl)*
* `namespace` - Where the test pods run, see [Namespaces](#namespaces). *(default: the kubeconfig context's namespace)*
* `namespace_per_instance` - Deprecated, use `namespace: {mode: per_instance}`.
* `pod_name` - Name of the generated pod. *(default: auto-generate)*
* `pod_ready_timeout` - Seconds to wait for the pod to reach `Running` before failing. *(default: 600)*
* `pod_template` - Path to the Erb template to create the pod. See [below](#pod). *(default: internal)*
* `replace_ssh_transport` - Replace Kitchen's default `ssh` transport with the Kubernetes transport. Set to `false` to reach pods over SSH. *(default: true)*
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
