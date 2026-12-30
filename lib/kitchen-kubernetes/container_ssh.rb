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

require 'json'
require 'mixlib/shellout'


module KitchenKubernetes
  # SSH to nodes of kind container: sshd runs in the default container of the
  # pod with the instance key from a Secret, so a whole stand can use the
  # ssh transport. Mixed into Kitchen::Driver::Kubernetes.
  #
  # @since 2.0
  # @api private
  module ContainerSsh
    CONTAINER_DEFAULTS = {
      # true, false, or auto: on when the instance keeps the ssh transport.
      'ssh' => false,
      'username' => 'root',
      'sshd_command' => '/usr/sbin/sshd',
      # pod_ip, load_balancer, or auto (pod_ip when running inside a cluster).
      'access' => 'auto',
      # For the load balancer Service, e.g. a MetalLB pool.
      'service_annotations' => {},
    }.freeze
    SSH_MODES = [true, false, 'auto'].freeze
    # Selects one pod for its load balancer Service.
    POD_LABEL = 'kitchen-kubernetes/pod'.freeze
    # A file mounted with subPath: sshd's StrictModes rejects the world
    # writable directory of a whole Secret volume.
    AUTHORIZED_KEYS_PATH = '/etc/kitchen-ssh/authorized_keys'.freeze
    SSHD_CONFIG_PATH = '/etc/ssh/sshd_config.d/kitchen.conf'.freeze
    SSHD_OPTIONS = {
      'AuthorizedKeysFile' => AUTHORIZED_KEYS_PATH,
      'PermitRootLogin' => 'prohibit-password',
      'PasswordAuthentication' => 'no',
    }.freeze

    # Validated container settings: the container block over
    # CONTAINER_DEFAULTS, string keys.
    #
    # @return [Hash{String => Object}]
    def container_settings
      raw = config[:container] || {}
      raise Kitchen::UserError, 'container must be a mapping of container settings' unless raw.is_a?(Hash)
      settings = CONTAINER_DEFAULTS.merge(stringify(raw))
      unknown = settings.keys - CONTAINER_DEFAULTS.keys
      unless unknown.empty?
        raise Kitchen::UserError, "container has unknown settings: #{unknown.join(', ')} " \
                                  "(known: #{CONTAINER_DEFAULTS.keys.join(', ')})"
      end
      unless SSH_MODES.include?(settings['ssh'])
        raise Kitchen::UserError, "container ssh must be true, false or auto, got #{settings['ssh'].inspect}"
      end
      unless Kubevirt::VM_ACCESS.include?(settings['access'])
        raise Kitchen::UserError, "container access must be #{Kubevirt::VM_ACCESS.join(', ')}, got #{settings['access'].inspect}"
      end
      unless settings['username'].is_a?(String) && settings['username'] =~ /\A[a-z_][a-z0-9_.-]*\z/i
        raise Kitchen::UserError, "container username must be a user name, got #{settings['username'].inspect}"
      end
      unless settings['sshd_command'].is_a?(String) && settings['sshd_command'].start_with?('/')
        raise Kitchen::UserError, "container sshd_command must be an absolute path, got #{settings['sshd_command'].inspect}"
      end
      unless settings['service_annotations'].is_a?(Hash)
        raise Kitchen::UserError, 'container service_annotations must be a mapping'
      end
      settings
    end

    # Whether container nodes run sshd. Lenient, as it runs while Kitchen
    # loads the configuration; create validates.
    #
    # @return [Boolean]
    def container_ssh?
      mode = raw_container_setting('ssh')
      return mode == true unless mode.to_s == 'auto'
      ssh_transport_kept?
    end

    private

    def raw_container_setting(key)
      raw = config[:container]
      return CONTAINER_DEFAULTS[key] unless raw.is_a?(Hash)
      raw.fetch(key.to_sym) { raw.fetch(key, CONTAINER_DEFAULTS[key]) }
    end

    # The instance transport is ssh and the driver will not replace it:
    # replace_ssh_transport is off, or the controller is not a container.
    def ssh_transport_kept?
      transport = instance&.transport
      return false unless defined?(Kitchen::Transport::Ssh) && transport.is_a?(Kitchen::Transport::Ssh)
      !config[:replace_ssh_transport] || controller_kind != 'container'
    end

    def ssh_container_user
      user = raw_container_setting('username')
      user.is_a?(String) ? user : CONTAINER_DEFAULTS['username']
    end

    # Secret with the public key and, for systemd, the sshd drop-in.
    def container_ssh_secret(name, key, labels)
      config_lines = SSHD_OPTIONS.map { |option, value| "#{option} #{value}\n" }.join
      vm_secret_manifest(name, {'authorized_keys' => File.read("#{key}.pub").strip + "\n",
                                'kitchen.conf' => config_lines}, labels: labels)
    end

    # Command of the default container without systemd: sshd in the
    # background, then sleep. A missing sshd is reported by the driver
    # (check_sshd!), so the container keeps running without it.
    #
    # @return [Array<String>]
    def default_container_command(ssh)
      script = +"trap 'exit 0' TERM; "
      if ssh
        options = SSHD_OPTIONS.map { |option, value| "-o #{option}=#{value}" }.join(' ')
        script << 'if [ -x "$KITCHEN_SSHD" ]; then ' \
                  "ssh-keygen -A >/dev/null && mkdir -p /run/sshd && \"$KITCHEN_SSHD\" -D -e #{options} & " \
                  'else echo "kitchen-kubernetes: no sshd at $KITCHEN_SSHD" >&2; fi; '
      end
      script << 'sleep 2147483647 & wait'
      ['/bin/sh', '-c', script]
    end

    # Create the Secret, pod and, for a load balancer, the Service of a
    # container node with sshd. Every resource is recorded in state.
    def create_ssh_pod(state, pod_id, namespace, settings, labels:, image: config[:image], **render)
      create_resource(state, namespace, "secrets/#{vm_secret_name(pod_id, 'ssh')}",
                      JSON.generate(container_ssh_secret(vm_secret_name(pod_id, 'ssh'), state[:ssh_key], labels)))
      lb = load_balancer?(settings)
      labels = labels.merge(POD_LABEL => pod_id) if lb
      ssh = settings.merge('secret' => vm_secret_name(pod_id, 'ssh'))
      manifest = render_pod(pod_id, image: image, labels: labels, ssh: ssh, **render)
      debug("Creating pod with YAML:\n#{manifest}\n")
      pod = JSON.parse(create_resource(state, namespace, "pod/#{pod_id}", manifest, output: true))
      return unless lb
      owner = {'apiVersion' => 'v1', 'kind' => 'Pod', 'name' => pod_id, 'uid' => pod.dig('metadata', 'uid')}
      create_resource(state, namespace, "services/#{pod_id}",
                      JSON.generate(ssh_service_manifest(pod_id, owner, {POD_LABEL => pod_id}, settings)))
    end

    # After the pod is Running: check sshd, find the address and wait until
    # SSH accepts the key.
    #
    # @return [String] the address the runner uses for SSH
    def wait_for_container_ssh(pod_id, namespace, settings, key, image)
      check_sshd!(pod_id, namespace, settings, image)
      host = container_ssh_address(pod_id, namespace, settings)
      wait_for_guest({hostname: host, username: settings['username'], ssh_key: key,
                      max_wait_until_ready: config[:pod_ready_timeout]},
                     'wait_for_cloud_init' => false)
      info("Pod #{pod_id} reachable over SSH at #{host}")
      host
    end

    def check_sshd!(pod_id, namespace, settings, image)
      sshd = settings['sshd_command']
      cmd = Mixlib::ShellOut.new(kubectl_command('exec', pod_id, '-c', 'default', '--', 'test', '-x', sshd,
                                                 namespace: namespace))
      cmd.run_command
      return unless cmd.error?
      if cmd.exitstatus == 1
        raise Kitchen::ActionFailed, "image #{image} has no sshd at #{sshd}; set container.ssh: false " \
                                     'or use an image with openssh-server (or set container.sshd_command)'
      end
      raise Kitchen::ActionFailed, "could not check for sshd in pod #{pod_id}: #{cmd.stderr.strip}"
    end

    def container_ssh_address(pod_id, namespace, settings)
      start_time = Time.now
      loop do
        host =
          if load_balancer?(settings)
            vm_service_address(pod_id, namespace)
          else
            (kubectl_json('get', 'pod', pod_id, '--output=json', namespace: namespace) || {}).dig('status', 'podIP')
          end
        return host if host
        if Time.now - start_time >= config[:pod_ready_timeout]
          raise Kitchen::ActionFailed, "pod #{pod_id} has no SSH address after #{config[:pod_ready_timeout]} seconds"
        end
        sleep(1)
      end
    end

    def ssh_endpoint(host, user, key)
      {'endpoint_schema' => 1, 'host' => host, 'port' => 22, 'user' => user, 'key_ref' => key}
    end
  end
end
