#
# Copyright 2017, Noah Kantrowitz
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'yaml'


module KitchenKubernetes
  # KubeVirt VMs as nodes of kind vm: a VirtualMachineInstance booted from a
  # containerDisk, with a fresh SSH key passed through cloud-init and reached
  # with Kitchen's ssh transport. Ported from the kitchen-kubevirt driver by
  # sidb999. Mixed into Kitchen::Driver::Kubernetes.
  #
  # @since 2.0
  # @api private
  module Kubevirt
    VM_DEFAULTS = {
      # pod_ip, load_balancer, or auto (pod_ip when running inside a cluster).
      'access' => 'auto',
      # bridge: the guest owns the pod IP, so VMs have distinct addresses.
      # masquerade: every guest sees itself as 10.0.2.2.
      'interface' => 'bridge',
      # The cluster resolver becomes unreachable once a Kubernetes inside the
      # guest claims the same service range, hence external servers.
      'dns_servers' => %w{1.1.1.1 8.8.8.8},
      # Created by cloud-init with passwordless sudo.
      'username' => 'kitchen',
      # Extra cloud-config keys.
      'cloud_config' => {},
      # For the load balancer Service, e.g. a MetalLB pool.
      'service_annotations' => {},
      'wait_for_cloud_init' => true,
      # How KubeVirt puts the public key (from a Secret) into the guest:
      # no_cloud through cloud-init, for any containerDisk with cloud-init;
      # qemu_guest_agent for images running the agent, with the user existing.
      'ssh_key_propagation' => 'no_cloud',
      # Size of VMs whose topology node sets none.
      'cpus' => 2,
      'memory' => '4Gi',
    }.freeze
    VM_ACCESS = %w{auto pod_ip load_balancer}.freeze
    VM_INTERFACES = %w{bridge masquerade}.freeze
    KEY_PROPAGATIONS = {'no_cloud' => 'noCloud', 'qemu_guest_agent' => 'qemuGuestAgent'}.freeze
    VMI_RESOURCE = 'virtualmachineinstances.kubevirt.io'.freeze
    # Selects the virt-launcher pod of one VM (KubeVirt copies VMI labels).
    VM_LABEL = 'kitchen-kubernetes/vm'.freeze

    # Validated VM settings: the vm block over VM_DEFAULTS, string keys.
    #
    # @return [Hash{String => Object}]
    def vm_settings
      raw = config[:vm] || {}
      raise Kitchen::UserError, 'vm must be a mapping of VM settings' unless raw.is_a?(Hash)
      settings = VM_DEFAULTS.merge(stringify(raw))
      unknown = settings.keys - VM_DEFAULTS.keys
      raise Kitchen::UserError, "vm has unknown settings: #{unknown.join(', ')} (known: #{VM_DEFAULTS.keys.join(', ')})" unless unknown.empty?
      unless VM_INTERFACES.include?(settings['interface'])
        raise Kitchen::UserError, "vm interface must be #{VM_INTERFACES.join(' or ')}, got #{settings['interface'].inspect}"
      end
      unless VM_ACCESS.include?(settings['access'])
        raise Kitchen::UserError, "vm access must be #{VM_ACCESS.join(', ')}, got #{settings['access'].inspect}"
      end
      unless KEY_PROPAGATIONS.key?(settings['ssh_key_propagation'])
        raise Kitchen::UserError, "vm ssh_key_propagation must be #{KEY_PROPAGATIONS.keys.join(' or ')}, " \
                                  "got #{settings['ssh_key_propagation'].inspect}"
      end
      settings
    end

    private

    # Generate the SSH key of the instance's VMs before any resource exists.
    def prepare_vm_access(state, name, _settings)
      state[:ssh_key] ||= generate_ssh_key(name)
    end

    # Create a single VM instance: VMI (plus a load balancer Service), wait
    # for its address, SSH and cloud-init, then publish it.
    def create_vm_instance(state, name, node, namespace, settings)
      key = state[:ssh_key]
      state[:kubernetes_resources] ||= []
      # The VMI refers to both Secrets, so they come first.
      key_secret = vm_secret_name(name, 'ssh')
      cloudinit_secret = vm_secret_name(name, 'cloudinit')
      create_resource(state, namespace, "secrets/#{key_secret}",
                      JSON.generate(vm_secret_manifest(key_secret, {'key' => File.read("#{key}.pub").strip})))
      create_resource(state, namespace, "secrets/#{cloudinit_secret}",
                      JSON.generate(vm_secret_manifest(cloudinit_secret, {'userdata' => vm_user_data(settings)})))
      vmi = JSON.parse(create_resource(state, namespace, "#{VMI_RESOURCE}/#{name}",
                                       JSON.generate(vmi_manifest(name, node, settings)),
                                       output: true))
      if load_balancer?(settings)
        create_resource(state, namespace, "services/#{name}",
                        JSON.generate(vm_service_manifest(name, vmi.dig('metadata', 'uid'), settings)))
      end
      ip, ssh_host = wait_for_vm_address(name, namespace, settings)
      connection_state = {hostname: ssh_host, username: settings['username'], ssh_key: key}
      wait_for_guest(connection_state, settings)
      state[:username] = settings['username']
      state[:namespace] = namespace if namespace
      nodes = {node.name => vm_inventory_node(node, ip, ssh_host, settings, key)}
      Kitchen::Multinode::Inventory.build(instance: instance.name, nodes: nodes).store(state)
      # Set last: a half-created instance must not look finished.
      state[:hostname] = ssh_host
      info("VM #{name} ready at #{ssh_host}")
    end

    def vm_inventory_node(node, ip, ssh_host, settings, key)
      {
        'kind' => 'vm',
        'platform' => node.platform,
        'internal_address' => ip,
        'access' => {
          'ssh' => {'endpoint_schema' => 1, 'host' => ssh_host, 'port' => 22,
                    'user' => settings['username'], 'key_ref' => key},
        },
      }
    end

    # Create the Secrets and VMI for one VM node in a multi-node stand.
    # The VMI gets hostname/subdomain for DNS through the stand's headless
    # service and stand labels so the service selector includes it.
    def create_vm_stand_node(state, name, node, namespace, settings, labels, hostname:, subdomain:)
      key = state[:ssh_key]
      key_secret = vm_secret_name(name, 'ssh')
      cloudinit_secret = vm_secret_name(name, 'cloudinit')
      create_resource(state, namespace, "secrets/#{key_secret}",
                      JSON.generate(vm_secret_manifest(key_secret, {'key' => File.read("#{key}.pub").strip}, labels: labels)))
      create_resource(state, namespace, "secrets/#{cloudinit_secret}",
                      JSON.generate(vm_secret_manifest(cloudinit_secret, {'userdata' => vm_user_data(settings)}, labels: labels)))
      manifest = vmi_manifest(name, node, settings, labels: labels, hostname: hostname, subdomain: subdomain)
      vmi = JSON.parse(create_resource(state, namespace, "#{VMI_RESOURCE}/#{name}",
                                       JSON.generate(manifest), output: true))
      if load_balancer?(settings)
        create_resource(state, namespace, "services/#{name}",
                        JSON.generate(vm_service_manifest(name, vmi.dig('metadata', 'uid'), settings)))
      end
    end

    def vmi_manifest(name, node, settings, labels: nil, hostname: nil, subdomain: nil)
      spec = {
        'terminationGracePeriodSeconds' => 0,
        'domain' => {
          'cpu' => {'cores' => (node.cpus || settings['cpus']).to_i},
          'memory' => {'guest' => (node.memory || settings['memory']).to_s},
          'devices' => {
            'rng' => {},
            'disks' => %w{root cloudinit}.map { |disk| {'name' => disk, 'disk' => {'bus' => 'virtio'}} },
            'interfaces' => [{'name' => 'default', settings['interface'] => {}}],
          },
        },
        'networks' => [{'name' => 'default', 'pod' => {}}],
        'volumes' => [
          {'name' => 'root', 'containerDisk' => container_disk(container_disk_for(node.platform))},
          {'name' => 'cloudinit', 'cloudInitNoCloud' => {'secretRef' => {'name' => vm_secret_name(name, 'cloudinit')}}},
        ],
        'accessCredentials' => [{
          'sshPublicKey' => {
            'source' => {'secret' => {'secretName' => vm_secret_name(name, 'ssh')}},
            'propagationMethod' => key_propagation(settings),
          },
        }],
      }
      spec['hostname'] = hostname if hostname
      spec['subdomain'] = subdomain if subdomain
      servers = Array(settings['dns_servers'])
      unless servers.empty?
        spec['dnsPolicy'] = 'None'
        spec['dnsConfig'] = {'nameservers' => servers}
      end
      {
        'apiVersion' => 'kubevirt.io/v1',
        'kind' => 'VirtualMachineInstance',
        'metadata' => {
          'name' => name,
          'labels' => (labels || resource_labels).merge(VM_LABEL => name),
          'annotations' => resource_annotations(system_annotations),
        },
        'spec' => spec,
      }
    end

    def key_propagation(settings)
      method = KEY_PROPAGATIONS.fetch(settings['ssh_key_propagation'])
      {method => method == 'qemuGuestAgent' ? {'users' => [settings['username']]} : {}}
    end

    # KubeVirt names the launcher pod volume of an access credentials Secret
    # <secret>-access-cred, which must fit a 63 character DNS label.
    MAX_SECRET_NAME = 63 - '-access-cred'.length

    # Name of one of a VM's Secrets: <vm>-<purpose>, or, when that is too
    # long, the start of the VM name plus a hash of all of it, which keeps
    # VMs whose long names share a prefix apart.
    def vm_secret_name(name, purpose)
      plain = "#{name}-#{purpose}"
      return plain if plain.length <= MAX_SECRET_NAME
      digest = Digest::SHA256.hexdigest(name)[0, 8]
      room = MAX_SECRET_NAME - digest.length - purpose.length - 2
      "#{name[0, room].sub(/-+\z/, '')}-#{digest}-#{purpose}"
    end

    def vm_secret_manifest(name, data, labels: nil)
      {
        'apiVersion' => 'v1',
        'kind' => 'Secret',
        'metadata' => {'name' => name, 'labels' => labels || resource_labels, 'annotations' => resource_annotations},
        'type' => 'Opaque',
        'stringData' => data,
      }
    end

    def container_disk(image)
      {
        'image' => image,
        'imagePullPolicy' => config[:image_pull_policy],
        'imagePullSecret' => Array(config[:image_pull_secrets]).first,
      }.compact
    end

    # SSH Service of one VM, owned by its VMI so it goes away with it.
    def vm_service_manifest(name, owner_uid, settings)
      owner = {'apiVersion' => 'kubevirt.io/v1', 'kind' => 'VirtualMachineInstance', 'name' => name, 'uid' => owner_uid}
      ssh_service_manifest(name, owner, {VM_LABEL => name}, settings)
    end

    # Load balancer Service for port 22 of one VM or pod, owned by it.
    def ssh_service_manifest(name, owner, selector, settings)
      {
        'apiVersion' => 'v1',
        'kind' => 'Service',
        'metadata' => {
          'name' => name,
          'labels' => resource_labels,
          'annotations' => resource_annotations(stringify(settings['service_annotations'])),
          'ownerReferences' => [owner],
        },
        'spec' => {
          'type' => 'LoadBalancer',
          'selector' => selector,
          'ports' => [{'name' => 'ssh', 'port' => 22, 'targetPort' => 22}],
        },
      }
    end

    def load_balancer?(settings)
      return settings['access'] == 'load_balancer' unless settings['access'] == 'auto'
      ENV['KUBERNETES_SERVICE_HOST'].to_s.empty?
    end

    def generate_ssh_key(name)
      path = File.join(config[:kitchen_root], '.kitchen', "#{name}.key")
      return path if File.exist?(path)
      FileUtils.mkdir_p(File.dirname(path))
      out, status = Open3.capture2e('ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', name, '-f', path)
      raise Kitchen::ActionFailed, "ssh-keygen failed: #{out}" unless status.success?
      path
    end

    def remove_ssh_key(state)
      key = state.delete(:ssh_key)
      FileUtils.rm_f([key, "#{key}.pub"]) if key
    end

    # cloud-config making the VM user the default user, which KubeVirt's
    # noCloud key propagation gives the keys of the access credentials.
    def vm_user_data(settings)
      default_user = {
        'name' => settings['username'],
        'shell' => '/bin/bash',
        'sudo' => 'ALL=(ALL) NOPASSWD:ALL',
        'lock_passwd' => true,
      }
      data = {'users' => ['default'], 'system_info' => {'default_user' => default_user}}
      "#cloud-config\n#{YAML.dump(data.merge(stringify(settings['cloud_config']))).sub(/\A---\n/, '')}"
    end

    # @return [Array(String, String)] the VM's cluster IP and the address the
    #   runner uses for SSH
    def wait_for_vm_address(name, namespace, settings)
      start_time = Time.now
      loop do
        vmi = kubectl_json('get', VMI_RESOURCE, name, '--output=json', namespace: namespace) || {}
        phase = vmi.dig('status', 'phase')
        if %w{Failed Succeeded}.include?(phase)
          raise Kitchen::ActionFailed, "VM #{name} ended up #{phase}: #{vm_conditions(vmi)}"
        end
        if phase == 'Running'
          ip = vmi.dig('status', 'interfaces', 0, 'ipAddress')
          ssh_host = load_balancer?(settings) ? vm_service_address(name, namespace) : ip
          return [ip, ssh_host] if ip && ssh_host
        end
        if Time.now - start_time >= config[:pod_ready_timeout]
          raise Kitchen::ActionFailed, "VM #{name} has no address after #{config[:pod_ready_timeout]} seconds " \
                                       "(phase #{phase.inspect}): #{vm_conditions(vmi)}"
        end
        sleep(1)
      end
    end

    def vm_service_address(name, namespace)
      service = kubectl_json('get', 'services', name, '--output=json', namespace: namespace) || {}
      ingress = service.dig('status', 'loadBalancer', 'ingress', 0) || {}
      ingress['ip'] || ingress['hostname']
    end

    def vm_conditions(vmi)
      list = vmi.dig('status', 'conditions') || []
      list.reject { |c| c['message'].to_s.empty? }.map { |c| "#{c['type']}: #{c['message']}" }.join('; ')
    end

    # VMs are always reached over SSH, even when the instance transport is
    # Kubernetes (mixed stand with a container controller).
    def wait_for_guest(connection_state, settings)
      vm_ssh_transport.connection(connection_state) do |conn|
        conn.wait_until_ready
        next unless settings['wait_for_cloud_init']
        # Not a readiness gate for errors: only avoids racing apt and users.
        conn.execute('if command -v cloud-init >/dev/null; then ' \
                     'sudo cloud-init status --wait >/dev/null || true; fi')
      end
    end

    def vm_ssh_transport
      transport = instance.transport
      return transport if defined?(Kitchen::Transport::Ssh) && transport.is_a?(Kitchen::Transport::Ssh)
      @vm_ssh_transport ||= Kitchen::Transport::Ssh.new(kitchen_settings)
    end

    # Parsed JSON output of a read-only kubectl command, nil on failure.
    def kubectl_json(*args, namespace:)
      cmd = Mixlib::ShellOut.new(kubectl_command(*args, namespace: namespace))
      cmd.run_command
      return nil if cmd.error? || cmd.stdout.empty?
      JSON.parse(cmd.stdout)
    end

    # Kitchen symbolizes config keys at every level; manifests need strings.
    def stringify(value)
      JSON.parse(JSON.generate(value))
    end
  end
end
