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

require 'erb'
require 'etc'
require 'json'
require 'socket'

require 'kitchen/driver/base'
require 'kitchen/multinode'
require 'kitchen/shell_out'

require 'kitchen/transport/kubernetes'
require 'kitchen-kubernetes/container_ssh'
require 'kitchen-kubernetes/endpoint'
require 'kitchen-kubernetes/helper'
require 'kitchen-kubernetes/kubevirt'


module Kitchen
  module Driver

    # Kubernetes driver for Kitchen.
    #
    # @author Noah Kantrowitz <noah@coderanger>
    # @since 1.0
    # @see Kitchen::Transport::Kubernetes
    class Kubernetes < Kitchen::Driver::Base
      include ShellOut
      include KitchenKubernetes::Helper
      include Kitchen::Multinode::Mixins::Driver
      include KitchenKubernetes::Kubevirt
      include KitchenKubernetes::ContainerSsh

      kitchen_driver_api_version 2
      multinode_api_version 1
      multinode_capabilities_path File.expand_path('kubernetes_capabilities.yml', __dir__)

      default_config :cache_path, '/data/chef/%{chef_version}'
      # auto: only for Chef provisioners; true/false: always/never.
      default_config :chef_install, 'auto'
      default_config :chef_image, 'chef/chef'
      default_config :chef_version, 'latest'
      # Check RBAC permissions with kubectl auth can-i before creating anything.
      default_config :check_permissions, true
      # Settings of container nodes, see KitchenKubernetes::ContainerSsh::CONTAINER_DEFAULTS.
      default_config :container, {}
      default_config :context, nil
      # Platform name => image, as a string (container image) or
      # {oci: container image, containerDisk: KubeVirt containerDisk}.
      default_config :images, {}
      default_config :image_pull_policy, nil
      default_config :image_pull_secrets, nil
      default_config :init_system, nil
      default_config :kubectl_command, 'kubectl'
      # Added to every created resource: namespace, pods and services.
      default_config :labels, {}
      default_config :annotations, {}
      # A namespace name, or {mode: shared|per_instance, name:, prefix:}.
      default_config :namespace, nil
      # Deprecated: use namespace: {mode: per_instance}.
      default_config :namespace_per_instance, false
      default_config :pod_ready_timeout, 600
      default_config :pod_template, File.expand_path('../pod.yaml.erb', __FILE__)
      default_config :replace_ssh_transport, true
      default_config :rsync_command, 'rsync'
      default_config :rsync_image, 'kitchenkubernetes/rsync:3.1.2-r5'
      # Settings of KubeVirt VM nodes, see KitchenKubernetes::Kubevirt::VM_DEFAULTS.
      default_config :vm, {}
      # nil means auto-generate from kubectl_command and context.
      default_config :rsync_rsh, nil

      default_config :cache_volume do |driver|
        if driver[:cache_path]
          path = driver[:cache_path] % {chef_version: driver[:chef_version]}
          {hostPath: {path: path, type: 'DirectoryOrCreate'}}
        else
          {emptyDir: {}}
        end
      end

      default_config :image do |driver|
        driver.image_for(driver.instance.platform.name)
      end

      default_config :pod_name do |driver|
        # Borrowed from kitchen-rackspace. Must be an RFC 1123 label (lowercase
        # alphanumerics and dashes) and fit in 63 characters so it can also be
        # used as the pod hostname.
        clean = ->(str, len) { str.to_s.downcase.gsub(/[^a-z0-9]/, '')[0, len] }
        [
          clean.call(driver.instance.name, 25),
          clean.call(Etc.getlogin || 'nologin', 10),
          clean.call(Socket.gethostname, 15),
          Array.new(8) { rand(36).to_s(36) }.join
        ].reject(&:empty?).join('-')
      end

      # Don't expand path on commands that don't look like a path, otherwise
      # it turns kubectl in to /path/to/cookbook/kubectl.
      expand_path_for :kubectl_command do |driver|
        driver[:kubectl_command] =~ %r{/|\\}
      end
      expand_path_for :pod_template
      expand_path_for :rsync_command do |driver|
        driver[:rsync_command] =~ %r{/|\\}
      end

      # Work out the default primary container image to use for this instance.
      # Can be overridden by subclasses. Must return a string compatible with
      # a Kubernetes container image specification.
      #
      # @return [String]
      # @param platform [String] platform name, defaults to the instance's
      # @return [String]
      def default_image(platform = instance.platform.name)
        if platform =~ /^(.*)-([^-]*)$/
          "#{$1}:#{$2}"
        else
          platform
        end
      end

      # Image for a platform: its entry in images, else <name>:<version>.
      # Lenient, as it can run while Kitchen loads the configuration; create
      # validates images first.
      #
      # @param platform [String]
      # @return [String]
      def image_for(platform)
        image = image_entry(platform, 'oci')
        image.is_a?(String) && !image.empty? ? image : default_image(platform)
      end

      # containerDisk for a platform's VMs: its entry in images, else
      # quay.io/containerdisks/<name>:<version>.
      #
      # @param platform [String]
      # @return [String]
      def container_disk_for(platform)
        disk = image_entry(platform, 'containerDisk')
        disk.is_a?(String) && !disk.empty? ? disk : "quay.io/containerdisks/#{default_image(platform)}"
      end

      # Longest node name that still fits a pod name with the stand suffix.
      MAX_NODE_NAME = 63 - 1 - 8

      # VM nodes are reached over SSH, not kubectl exec.  Tell multinode-core
      # so the preflight endpoint check passes for mixed stands.
      def multinode_node_transports(topology)
        transports = super
        topology.nodes.each do |node|
          if node_kind(node) == 'vm'
            transports[node.name] = ['ssh', transport_capabilities(transport_class('ssh'))]
          end
        end
        transports
      end

      # Container nodes offer ssh only when they run sshd.
      def multinode_capabilities
        return static_capabilities if container_ssh?
        @capabilities_without_ssh ||= begin
          data = JSON.parse(JSON.generate(static_capabilities.data))
          data['access']['container'].delete('ssh')
          Kitchen::Multinode::Capabilities.from_h(data, plugin_type: 'driver', source: 'kubernetes driver capabilities without container.ssh')
        end
      end

      # The shipped capabilities.yml, independent of the configuration.
      def static_capabilities
        @static_capabilities ||= Kitchen::Multinode::Capabilities.load(
          self.class.multinode_capabilities_path, plugin_type: 'driver', plugin: self.class.name
        )
      end

      # (see Kitchen::Multinode::Mixins::Driver#validate_topology)
      def validate_topology(topology)
        ssh = container_ssh?
        default_transport = instance && Kitchen::Util.snake_case(instance.transport.name)
        topology.nodes.flat_map do |node|
          problems = []
          if !ssh && node_kind(node) == 'container' && (node.transport_name || default_transport) == 'ssh'
            problems << "node #{node.name}: a container reached with the ssh transport needs sshd in its pod; " \
                        'set container.ssh: true (or auto), or use the kubernetes transport'
          end
          if topology.multi_node? && node.name.length > MAX_NODE_NAME
            problems << "node #{node.name}: name must have at most #{MAX_NODE_NAME} characters"
          end
          unless node.options.nil? || node.options.empty?
            problems << "node #{node.name}: options are not supported by the kubernetes driver"
          end
          problems
        end
      end

      # Muck with some other plugins to make the UX easier. Haxxxx.
      #
      # @api private
      def finalize_config!(instance)
        super.tap do
          configure_transport(instance)
          # Test containers run as root and usually have no sudo installed;
          # the VM user needs it.
          if controller_kind == 'container' && !(container_ssh? && ssh_container_user != 'root')
            [instance.provisioner, instance.verifier].each do |plugin|
              plugin.send(:config).update(sudo: false) if plugin.send(:config).key?(:sudo)
            end
          end
          # Leave room for the possibility of other provisioners in the future,
          # but force some options we need.
          # Chef and Busser plugins are optional (Test Kitchen 3+ ships them
          # as separate gems), so only touch them if they are loaded.
          if defined?(Kitchen::Provisioner::ChefBase) && instance.provisioner.is_a?(Kitchen::Provisioner::ChefBase)
            instance.provisioner.send(:config).update(
              require_chef_omnibus: false,
              product_name: nil,
              chef_omnibus_root: '/opt/chef',
              sudo: false,
            )
          end
          # Ditto to the above, other verifiers will need their own hacks, but
          # this is a start at least.
          if defined?(Kitchen::Verifier::Busser) && instance.verifier.is_a?(Kitchen::Verifier::Busser)
            instance.verifier.send(:config).update(
              root_path: '/tmp/kitchen/verifier',
              sudo: false,
            )
          elsif defined?(Kitchen::Verifier::Inspec) && instance.verifier.is_a?(Kitchen::Verifier::Inspec)
            # kitchen-inspec dispatches to runner_options_for_<transport name>,
            # so plug in the Kubernetes train transport (a copy of
            # https://github.com/chef/train/pull/205) through that hook.
            require 'kitchen/verifier/train_kubernetes_hack'
            _config = config # Because closure madness.
            shared_namespace = kube_namespace
            instance.verifier.define_singleton_method(:runner_options_for_kubernetes) do |config_data|
              {
                'backend' => 'kubernetes_hack',
                'logger' => logger,
                'pod' => config_data[:pod_id],
                'namespace' => config_data[:namespace] || shared_namespace,
                'container' => 'default',
                'kubectl_path' => _config[:kubectl_command],
                'context' => _config[:context],
              }
            end
          end
        end
      end

      CHEF_INSTALL_VALUES = [true, false, 'auto'].freeze

      # Whether the pod gets the Chef install init container and volume.
      #
      # @return [Boolean]
      def chef_install?
        value = config[:chef_install]
        value = value.to_s if value.is_a?(Symbol)
        unless CHEF_INSTALL_VALUES.include?(value)
          raise UserError, "chef_install must be one of true, false or auto, got #{value.inspect}"
        end
        return value unless value == 'auto'
        !!(defined?(Kitchen::Provisioner::ChefBase) && instance.provisioner.is_a?(Kitchen::Provisioner::ChefBase))
      end

      # Kitchen picks ssh when kitchen.yml has no transport section, and an
      # explicit `name: ssh` looks the same, so ssh is replaced unless
      # replace_ssh_transport is false. Any other explicitly chosen transport
      # is left alone. An explicit Kubernetes transport keeps its own settings
      # and inherits the rest from the driver.
      #
      # @api private
      def configure_transport(instance)
        transport = instance.transport
        if transport.is_a?(Kitchen::Transport::Kubernetes)
          provided = transport.send(:provided_config)
          inherited = transport_settings.reject { |key, _| provided.key?(key) }
          transport.send(:config).update(inherited)
          # kitchen-multinode-core rebuilds a transport per node from the
          # provided configuration, so the inherited settings go there too.
          provided.update(inherited)
        elsif defined?(Kitchen::Transport::Ssh) && transport.is_a?(Kitchen::Transport::Ssh) &&
              config[:replace_ssh_transport] && controller_kind == 'container' && !container_ssh?
          debug('Replacing the ssh transport with kubernetes (set replace_ssh_transport: false to keep ssh)')
          instance.transport = Kitchen::Transport::Kubernetes.new(transport_settings.merge(kitchen_settings))
        end
      end

      # Kind of the node standard plugins reach: the controller, or the first
      # node. Lenient, as it runs while Kitchen loads the configuration.
      #
      # @return [String]
      def controller_kind
        topology = multinode_topology
        node_kind(topology.controller || topology.nodes.first)
      rescue StandardError
        static_capabilities.default_kind
      end

      def node_kind(node)
        node.kind || static_capabilities.default_kind
      end

      # Driver settings the Kubernetes transport shares, with the namespace
      # resolved to a name.
      #
      # @return [Hash{Symbol => Object}]
      def transport_settings
        Kitchen::Transport::Kubernetes::SHARED_SETTINGS.to_h do |key|
          [key, key == :namespace ? kube_namespace : config[key]]
        end
      end

      def kitchen_settings
        %i{kitchen_root test_base_path log_level}.select { |key| config.key?(key) }.to_h { |key| [key, config[key]] }
      end

      DEFAULT_NAMESPACE_PREFIX = 'kitchen'.freeze
      # Leaves room for part of the instance name and the random suffix.
      MAX_NAMESPACE_PREFIX = 40
      NAMESPACE_PREFIX_PATTERN = /\A[a-z]([-a-z0-9]*[a-z0-9])?\z/.freeze
      NAMESPACE_MODES = %w{shared per_instance}.freeze
      NAMESPACE_KEYS = %w{mode name prefix labels annotations}.freeze
      # Settings that only apply to one mode.
      NAMESPACE_MODE_KEYS = {'shared' => %w{name}, 'per_instance' => %w{prefix labels annotations}}.freeze

      # Namespace used by commands that do not name one: the shared namespace
      # name, nil for the kubeconfig default or per_instance. Lenient, as it
      # runs while Kitchen loads the configuration; create validates.
      #
      # @return [String, nil]
      def kube_namespace
        raw = config[:namespace]
        return nil if config[:namespace_per_instance]
        return raw if raw.is_a?(String)
        return nil unless raw.is_a?(Hash)
        settings = raw.to_h { |key, value| [key.to_s, value] }
        name = settings['name']
        settings.fetch('mode', 'shared').to_s == 'shared' && name.is_a?(String) ? name : nil
      end

      # Validated namespace settings with string keys: mode, name, prefix,
      # labels, annotations.
      # Settings of the other mode (left over from Kitchen's deep merge of
      # common, platform and suite configuration) are dropped with a warning.
      #
      # @return [Hash{String => Object}]
      def namespace_settings
        raw = config[:namespace]
        legacy = config[:namespace_per_instance]
        settings =
          case raw
          when nil then {}
          when String
            if legacy
              raise UserError, 'namespace and namespace_per_instance are mutually exclusive: ' \
                               'use namespace: {mode: per_instance} for a namespace per instance'
            end
            {'mode' => 'shared', 'name' => raw}
          when Hash then raw.to_h { |key, value| [key.to_s, value] }
          else
            raise UserError, "namespace must be a namespace name or a mapping with #{NAMESPACE_KEYS.join(', ')}"
          end
        unknown = settings.keys - NAMESPACE_KEYS
        raise UserError, "namespace has unknown settings: #{unknown.join(', ')} (known: #{NAMESPACE_KEYS.join(', ')})" unless unknown.empty?
        if legacy
          warn('namespace_per_instance is deprecated, use namespace: {mode: per_instance}')
          if settings.key?('mode') && settings['mode'].to_s != 'per_instance'
            raise UserError, "namespace_per_instance conflicts with namespace mode #{settings['mode']}"
          end
          settings['mode'] = 'per_instance'
        end
        settings['mode'] = settings.fetch('mode', 'shared').to_s
        unless NAMESPACE_MODES.include?(settings['mode'])
          raise UserError, "namespace mode must be one of #{NAMESPACE_MODES.join(', ')}"
        end
        %w{name prefix}.each do |key|
          next if !settings.key?(key) || settings[key].nil? || settings[key].is_a?(String)
          raise UserError, "namespace #{key} must be a string"
        end
        if settings['mode'] == 'per_instance'
          settings['prefix'] ||= DEFAULT_NAMESPACE_PREFIX
          unless settings['prefix'] =~ NAMESPACE_PREFIX_PATTERN && settings['prefix'].length <= MAX_NAMESPACE_PREFIX
            raise UserError, 'namespace prefix must start with a lowercase letter, contain only lowercase letters, ' \
                             "digits and '-', not end with '-' and have at most #{MAX_NAMESPACE_PREFIX} characters"
          end
        end
        NAMESPACE_MODE_KEYS.each do |mode, keys|
          next if mode == settings['mode']
          keys.each do |key|
            next unless settings.key?(key)
            warn("namespace #{key} is ignored with mode #{settings['mode']} (it only applies to mode #{mode})")
            settings.delete(key)
          end
        end
        settings
      end

      # (see Base#create)
      def create(state)
        # Already created, we're good.
        return if state[:pod_id] || state[:hostname]
        # Reject topologies and transports this driver cannot serve before
        # any resource exists.
        topology = multinode_preflight!
        settings = namespace_settings
        @user_metadata = user_metadata(settings)
        chef_install? # Validate before creating anything.
        validate_images!
        vm = vm_settings if topology.nodes.any? { |node| node_kind(node) == 'vm' }
        container = container_settings
        ssh = container if container_ssh? && topology.nodes.any? { |node| node_kind(node) == 'container' }
        # Lock in our name with randomness and whatever. Kitchen evaluates the
        # pod_name default on every access, so read it once.
        pod_id = config[:pod_name]
        # One key for every VM and container of the instance.
        prepare_vm_access(state, pod_id, vm) if vm || ssh
        check_permissions!(settings, topology, ssh) if config[:check_permissions]
        namespace =
          if settings['mode'] == 'per_instance'
            ensure_instance_namespace(generate_namespace_name(settings['prefix']), state)
          else
            settings['name']
          end
        return create_stand(state, topology, namespace, ssh) if topology.multi_node?
        return create_vm_instance(state, pod_id, topology.nodes.first, namespace, vm) if vm
        return create_ssh_instance(state, pod_id, topology.nodes.first, namespace, ssh) if ssh
        # Render the pod YAML and feed it to kubectl.
        pod_yaml = render_pod(pod_id)
        debug("Creating pod with YAML:\n#{pod_yaml}\n")
        run_command(kubectl_command('create', '--filename', '-', namespace: namespace), input: pod_yaml)
        # Wait until the pod reaches Running status.
        wait_for_pod(pod_id, namespace)
        # Save the pod ID and where it lives, so later actions target the
        # same namespace even if the configuration changes.
        state[:pod_id] = pod_id
        state[:namespace] = namespace if namespace
        publish_inventory(state, topology.nodes.first, pod_id, namespace)
      rescue UserError
        raise
      rescue Exception => ex
        # If something goes wrong, try to clean up.
        cleanup_failed_create(state, pod_id, namespace)
        raise ex
      end

      private

      # Label value and key prefix of the labels this driver manages.
      MANAGED_BY = 'kitchen-kubernetes'.freeze
      LABEL_PREFIX = 'kitchen-kubernetes/'.freeze

      # Labels on every resource the driver creates, used to find and clean
      # them up. heritage is kept for resources created by older versions.
      #
      # @return [Hash{String => String}]
      def system_labels(stand_id: nil, node: nil)
        labels = {
          'heritage' => MANAGED_BY,
          "#{LABEL_PREFIX}managed-by" => MANAGED_BY,
          "#{LABEL_PREFIX}instance" => label_value(instance.name),
        }
        labels["#{LABEL_PREFIX}stand"] = stand_id if stand_id
        labels["#{LABEL_PREFIX}node"] = node if node
        labels
      end

      # What the driver does with kubectl, per namespace mode. Permissions
      # inside a per-instance namespace cannot be checked before it exists.
      #
      # @return [Array<Array(String, String)>] verb and resource pairs
      def required_permissions(settings, topology, ssh = nil)
        if settings['mode'] == 'per_instance'
          [%w{create namespaces}, %w{delete namespaces}]
        else
          checks = [%w{create pods}, %w{get pods}, %w{delete pods}, %w{create pods/exec}]
          checks += [%w{create services}, %w{delete services}] if topology.multi_node? || (ssh && load_balancer?(ssh))
          checks += [%w{create secrets}, %w{delete secrets}] if ssh
          if topology.nodes.any? { |node| node_kind(node) == 'vm' }
            checks += [%w{create secrets}, %w{delete secrets},
                       ['create', KitchenKubernetes::Kubevirt::VMI_RESOURCE],
                       ['get', KitchenKubernetes::Kubevirt::VMI_RESOURCE],
                       ['delete', KitchenKubernetes::Kubevirt::VMI_RESOURCE]]
          end
          checks.uniq
        end
      end

      # Raise one error listing every missing permission.
      def check_permissions!(settings, topology, ssh = nil)
        namespace = settings['mode'] == 'per_instance' ? nil : settings['name']
        missing = required_permissions(settings, topology, ssh).reject do |verb, resource|
          permission?(verb, resource, namespace)
        end
        return if missing.empty?
        where = namespace ? "namespace #{namespace}" : (settings['mode'] == 'per_instance' ? 'the cluster' : 'the default namespace')
        raise UserError, "kitchen-kubernetes lacks Kubernetes permissions in #{where}" \
                         "#{config[:context] ? " (context #{config[:context]})" : ''}:\n" \
                         "#{missing.map { |verb, resource| "  - #{verb} #{resource}" }.join("\n")}\n" \
                         'Grant them, or set check_permissions: false if kubectl auth can-i is not reliable on this cluster.'
      end

      # @return [Boolean] whether kubectl auth can-i allows it
      def permission?(verb, resource, namespace)
        resource, subresource = resource.split('/', 2)
        args = ['auth', 'can-i', verb, resource]
        args << "--subresource=#{subresource}" if subresource
        cmd = Mixlib::ShellOut.new(kubectl_command(*args, namespace: namespace))
        cmd.run_command
        answer = cmd.stdout.strip
        return true if !cmd.error? && answer == 'yes'
        return false if answer == 'no'
        raise UserError, "kubectl auth can-i #{verb} #{resource} failed: #{cmd.stderr.strip}"
      end

      IMAGE_KINDS = %w{oci containerDisk}.freeze

      # One kind of image (oci or containerDisk) from the images entry of a
      # platform; a plain string entry is the oci image.
      def image_entry(platform, kind)
        images = config[:images]
        return nil unless images.is_a?(Hash)
        entry = images.fetch(platform) { images[platform.to_sym] }
        return kind == 'oci' ? entry : nil unless entry.is_a?(Hash)
        entry.to_h { |key, value| [key.to_s, value] }[kind]
      end

      # Each images entry is a non-empty string or a mapping with oci and/or
      # containerDisk set to non-empty strings.
      def validate_images!
        images = config[:images]
        raise UserError, 'images must be a mapping of platform names to images' unless images.is_a?(Hash)
        images.each do |platform, entry|
          next if entry.is_a?(String) && !entry.empty?
          entry = entry.is_a?(Hash) ? entry.to_h { |key, value| [key.to_s, value] } : {}
          next if !entry.empty? && (entry.keys - IMAGE_KINDS).empty? &&
                  entry.values.all? { |image| image.is_a?(String) && !image.empty? }
          raise UserError, "images: the entry for #{platform} must be an image name or a mapping " \
                           'with oci and/or containerDisk image names'
        end
      end

      # Annotations the driver puts on pods.
      #
      # @return [Hash{String => String}]
      def system_annotations
        {
          'coderanger.net/kitchen-instance' => instance.name,
          'coderanger.net/kitchen-platform' => instance.platform.name,
          'coderanger.net/kitchen-created-by' => Etc.getlogin || 'unknown',
          'coderanger.net/kitchen-created-on' => Socket.gethostname,
        }
      end

      # Keys users cannot set because the driver owns them.
      RESERVED_LABELS = %w{heritage}.freeze
      RESERVED_ANNOTATION_PREFIXES = %w{coderanger.net/kitchen-}.freeze
      LABEL_NAME_PATTERN = /\A[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?\z/.freeze
      DNS_SUBDOMAIN_PATTERN = /\A[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*\z/.freeze
      PLACEHOLDER_PATTERN = /%\{([^}]*)\}/.freeze

      # Validated user labels and annotations: the driver-wide ones go on every
      # resource, the namespace ones only on a per-instance namespace.
      #
      # @return [Hash{Symbol => Hash{String => String}}]
      def user_metadata(settings)
        {
          labels: user_map(config[:labels], 'labels', :label),
          annotations: user_map(config[:annotations], 'annotations', :annotation),
          namespace_labels: user_map(settings['labels'], 'namespace labels', :label),
          namespace_annotations: user_map(settings['annotations'], 'namespace annotations', :annotation),
        }
      end

      def user_map(raw, what, type)
        return {} if raw.nil?
        raise UserError, "#{what} must be a mapping of #{type} keys to values" unless raw.is_a?(Hash)
        raw.to_h do |key, value|
          key = key.to_s
          raise UserError, "#{what}: #{key.inspect} is not a valid #{type} key" unless valid_metadata_key?(key)
          if reserved_metadata_key?(key, type)
            raise UserError, "#{what}: #{key} is reserved by kitchen-kubernetes (as are all keys starting with #{LABEL_PREFIX})"
          end
          unless [String, Numeric, TrueClass, FalseClass].any? { |klass| value.is_a?(klass) }
            raise UserError, "#{what}: the value of #{key} must be a string, number or boolean"
          end
          value = fill_placeholders(value.to_s, what, key)
          if type == :label && !(value.empty? || (value.length <= 63 && value =~ LABEL_NAME_PATTERN))
            raise UserError, "#{what}: the value of #{key} is not a valid label value: at most 63 letters, digits, " \
                             "'-', '_' and '.', starting and ending with a letter or digit"
          end
          [key, value]
        end
      end

      # Label and annotation keys: [prefix/]name, prefix a DNS subdomain.
      def valid_metadata_key?(key)
        prefix, name = key.include?('/') ? key.split('/', 2) : [nil, key]
        return false unless name.length <= 63 && name =~ LABEL_NAME_PATTERN
        prefix.nil? || (prefix.length <= 253 && prefix =~ DNS_SUBDOMAIN_PATTERN)
      end

      def reserved_metadata_key?(key, type)
        return true if key.start_with?(LABEL_PREFIX)
        type == :label ? RESERVED_LABELS.include?(key) : RESERVED_ANNOTATION_PREFIXES.any? { |p| key.start_with?(p) }
      end

      def fill_placeholders(value, what, key)
        values = {'instance' => instance.name, 'suite' => instance.suite.name, 'platform' => instance.platform.name}
        value.gsub(PLACEHOLDER_PATTERN) do
          values.fetch(Regexp.last_match(1)) do
            raise UserError, "#{what}: the value of #{key} uses the unknown placeholder %{#{Regexp.last_match(1)}} " \
                             "(known: #{values.keys.map { |name| "%{#{name}}" }.join(', ')})"
          end
        end
      end

      # User labels plus system labels for a created resource.
      def resource_labels(**system)
        user = @user_metadata ? @user_metadata[:labels] : {}
        user.merge(system_labels(**system))
      end

      def resource_annotations(system = {})
        user = @user_metadata ? @user_metadata[:annotations] : {}
        user.merge(system)
      end

      # Make a string a valid label value: at most 63 characters of
      # alphanumerics, '-', '_' and '.', starting and ending alphanumeric.
      def label_value(str)
        str.to_s.gsub(/[^A-Za-z0-9_.-]/, '-')[0, 63].gsub(/\A[^A-Za-z0-9]+|[^A-Za-z0-9]+\z/, '')
      end

      # Render the pod template. Templates can use pod_id, image, labels,
      # annotations, ssh (container settings plus 'secret', nil without sshd)
      # and,
      # for multi-node stands, node (topology node), stand_id, service and
      # resources, besides config and instance.
      #
      # @return [String] pod manifest
      def render_pod(pod_id, image: config[:image], node: nil, stand_id: nil, service: nil, resources: nil,
                     labels: resource_labels, annotations: resource_annotations(system_annotations), ssh: nil)
        tpl = ERB.new(File.read(config[:pod_template]), trim_mode: '-')
        tpl.filename = config[:pod_template]
        tpl.result(binding)
      end

      # Create a multi-node stand: a headless service and one pod per node,
      # each addressable as <node>.<service> inside the namespace. Every
      # resource is recorded in state as soon as it exists so that cleanup
      # finds it.
      #
      # TODO: network isolation of the stand (NetworkPolicy), see
      # kubernetes_capabilities.yml.
      def create_stand(state, topology, namespace, ssh = nil)
        stand_id = (state[:kubernetes_stand_id] ||= Array.new(8) { rand(36).to_s(36) }.join)
        service = "kitchen-#{stand_id}"
        resources = (state[:kubernetes_resources] ||= [])
        vm = vm_settings if topology.nodes.any? { |node| node_kind(node) == 'vm' }
        create_resource(state, namespace, "service/#{service}", stand_service_manifest(service, stand_id).to_json)
        images = {}
        members = topology.nodes.to_h do |node|
          member_id = "#{node.name}-#{stand_id}"
          labels = resource_labels(stand_id: stand_id, node: node.name)
          if node_kind(node) == 'vm'
            create_vm_stand_node(state, member_id, node, namespace, vm, labels,
                                 hostname: node.name, subdomain: service)
          else
            image = images[node.name] = node.platform == instance.platform.name ? config[:image] : image_for(node.platform)
            render = {node: node, stand_id: stand_id, service: service, resources: node_resources(node)}
            if ssh
              create_ssh_pod(state, member_id, namespace, ssh, labels: labels, image: image, **render)
            else
              manifest = render_pod(member_id, image: image, labels: labels, **render)
              debug("Creating pod with YAML:\n#{manifest}\n")
              create_resource(state, namespace, "pod/#{member_id}", manifest)
            end
          end
          [node, member_id]
        end
        # Container pods start in parallel; wait for all of them.
        members.each { |node, id| wait_for_pod(id, namespace) if node_kind(node) == 'container' }
        # Wait for SSH: VM addresses and readiness, sshd in containers.
        ssh_hosts = {}
        vm_ips = {}
        members.each do |node, id|
          if node_kind(node) == 'vm'
            ip, ssh_host = wait_for_vm_address(id, namespace, vm)
            wait_for_guest({hostname: ssh_host, username: vm['username'], ssh_key: state[:ssh_key]}, vm)
            vm_ips[node.name] = ip
            ssh_hosts[node.name] = ssh_host
            info("VM #{id} ready at #{ssh_host}")
          elsif ssh
            ssh_hosts[node.name] = wait_for_container_ssh(id, namespace, ssh, state[:ssh_key], images.fetch(node.name))
          end
        end
        state[:namespace] = namespace if namespace
        nodes = members.to_h do |node, member_id|
          inv =
            if node_kind(node) == 'vm'
              vm_inventory_node(node, vm_ips.fetch(node.name), ssh_hosts.fetch(node.name), vm, state[:ssh_key])
            else
              endpoint = ssh && ssh_endpoint(ssh_hosts.fetch(node.name), ssh['username'], state[:ssh_key])
              inventory_node(node, member_id, namespace, ssh: endpoint)
            end
          [node.name, inv.merge('internal_address' => "#{node.name}.#{service}")]
        end
        Kitchen::Multinode::Inventory.build(instance: instance.name, nodes: nodes).store(state)
        # The single-node keys standard plugins use; hostname last: a
        # half-created instance must not look finished.
        controller = topology.controller || topology.nodes.first
        container = node_kind(controller) == 'container'
        state[:pod_id] = members.fetch(controller) if container
        return unless ssh_hosts.key?(controller.name)
        state[:username] = container ? ssh['username'] : vm['username']
        state[:hostname] = ssh_hosts.fetch(controller.name)
      end

      # Create a single container node with sshd: Secret, pod (plus a load
      # balancer Service), then wait for SSH and publish both endpoints.
      def create_ssh_instance(state, pod_id, node, namespace, settings)
        state[:kubernetes_resources] ||= []
        create_ssh_pod(state, pod_id, namespace, settings, labels: resource_labels)
        wait_for_pod(pod_id, namespace)
        host = wait_for_container_ssh(pod_id, namespace, settings, state[:ssh_key], config[:image])
        state[:namespace] = namespace if namespace
        nodes = {node.name => inventory_node(node, pod_id, namespace,
                                             ssh: ssh_endpoint(host, settings['username'], state[:ssh_key]))}
        Kitchen::Multinode::Inventory.build(instance: instance.name, nodes: nodes).store(state)
        state[:username] = settings['username']
        state[:pod_id] = pod_id
        # Set last: a half-created instance must not look finished.
        state[:hostname] = host
      end

      # Create a resource unless state already records it. With output, the
      # created resource is returned as JSON (fetched again when it already
      # existed).
      def create_resource(state, namespace, ref, manifest, output: false)
        if state[:kubernetes_resources].include?(ref)
          return output ? JSON.generate(kubectl_json('get', ref, '--output=json', namespace: namespace) || {}) : nil
        end
        args = ['create', '--filename', '-']
        args << '--output=json' if output
        # The JSON output is for us, not for the log.
        options = output ? {input: manifest, live_stream: nil} : {input: manifest}
        result = run_command(kubectl_command(*args, namespace: namespace), options)
        state[:kubernetes_resources] << ref
        result
      end

      def stand_service_manifest(service, stand_id)
        {
          apiVersion: 'v1',
          kind: 'Service',
          metadata: {name: service, labels: resource_labels(stand_id: stand_id), annotations: resource_annotations},
          spec: {
            clusterIP: 'None',
            # Nodes must resolve each other while they are still starting.
            publishNotReadyAddresses: true,
            selector: {"#{LABEL_PREFIX}stand" => stand_id},
          },
        }
      end

      # Container resources for a topology node: requests equal limits.
      #
      # @return [Hash, nil]
      def node_resources(node)
        amounts = {'cpu' => node.cpus&.to_s, 'memory' => node.memory_bytes&.to_s}.compact
        amounts.empty? ? nil : {'requests' => amounts, 'limits' => amounts}
      end

      # Phases from which a pod will never become Running.
      TERMINAL_PHASES = %w{Failed Succeeded}.freeze

      # Poll until the pod is Running. Raises if it terminates or does not
      # come up within pod_ready_timeout seconds.
      #
      # @param pod_id [String]
      # @return [void]
      def wait_for_pod(pod_id, namespace)
        start_time = Time.now
        status = nil
        loop do
          sleep(1)
          status = pod_status(pod_id, namespace) || status
          return if status && status[:phase] == 'Running'
          if status && TERMINAL_PHASES.include?(status[:phase])
            raise ActionFailed, "Pod #{pod_id} terminated before becoming ready (#{describe_status(status)})"
          end
          elapsed = Time.now - start_time
          if elapsed >= config[:pod_ready_timeout]
            raise ActionFailed, "Pod #{pod_id} not running after #{config[:pod_ready_timeout]} seconds (#{describe_status(status)})"
          end
          # Give user feedback for slow starts (image pulls, scheduling, etc).
          info("Waiting for pod #{pod_id} to be running, currently #{describe_status(status)}") if elapsed > 20
        end
      end

      # Fetch the pod's phase and any container waiting reasons.
      #
      # @param pod_id [String]
      # @param namespace [String, nil]
      # @return [Hash, nil] nil if the pod could not be fetched
      def pod_status(pod_id, namespace)
        # Can't use run_command here because error! is unwanted and logging is a bit much.
        cmd = Mixlib::ShellOut.new(kubectl_command('get', 'pod', pod_id, '--output=json', namespace: namespace))
        cmd.run_command
        return nil if cmd.error? || cmd.stdout.empty?
        status = JSON.parse(cmd.stdout)['status'] || {}
        containers = (status['initContainerStatuses'] || []) + (status['containerStatuses'] || [])
        reasons = containers.map {|c| c.dig('state', 'waiting', 'reason') || c.dig('state', 'terminated', 'reason') }.compact.uniq
        {phase: status['phase'], reasons: reasons}
      end

      # Record the node in the kitchen-multinode-core inventory in state.
      def publish_inventory(state, node, pod_id, namespace)
        nodes = {node.name => inventory_node(node, pod_id, namespace)}
        Kitchen::Multinode::Inventory.build(instance: instance.name, nodes: nodes).store(state)
      end

      # A container node: kubernetes_exec, plus ssh when the pod runs sshd.
      def inventory_node(node, pod_id, namespace, ssh: nil)
        access = {
          KitchenKubernetes::Endpoint::TYPE =>
            KitchenKubernetes::Endpoint.build(pod: pod_id, namespace: namespace, context: config[:context]),
        }
        access['ssh'] = ssh if ssh
        {'kind' => node_kind(node), 'platform' => node.platform, 'access' => access}
      end

      # Name for a per-instance namespace: <prefix>-<instance>-<random>, with
      # the instance part shortened to fit 63 characters.
      #
      # @return [String]
      def generate_namespace_name(prefix)
        suffix = Array.new(8) { rand(36).to_s(36) }.join
        room = 63 - prefix.length - suffix.length - 2
        part = instance.name.downcase.gsub(/[^a-z0-9]+/, '-')[0, room].gsub(/\A-+|-+\z/, '')
        [prefix, part, suffix].reject(&:empty?).join('-')
      end

      # Create the namespace owned by this instance, or reuse the one left in
      # state by an interrupted create. Recorded in state right away so that
      # destroy can remove it even if pod creation fails later.
      #
      # @param name [String]
      # @param state [Hash]
      # @return [String] namespace name
      def ensure_instance_namespace(name, state)
        return state[:namespace] if state[:namespace_owned]
        manifest = {
          apiVersion: 'v1',
          kind: 'Namespace',
          metadata: {
            name: name,
            labels: @user_metadata[:labels].merge(@user_metadata[:namespace_labels]).merge(system_labels),
            annotations: @user_metadata[:annotations].merge(@user_metadata[:namespace_annotations])
                                                     .merge('coderanger.net/kitchen-instance' => instance.name),
          },
        }
        run_command(kubectl_command('create', '--filename', '-', namespace: nil), input: manifest.to_json)
        state[:namespace] = name
        state[:namespace_owned] = true
        wait_for_service_account(name)
        name
      end

      # Pods are rejected until Kubernetes has created the default service
      # account of a new namespace, so wait for it (up to pod_ready_timeout).
      def wait_for_service_account(namespace)
        start_time = Time.now
        loop do
          cmd = Mixlib::ShellOut.new(kubectl_command('get', 'serviceaccount', 'default', '--output=json', namespace: namespace))
          cmd.run_command
          return unless cmd.error?
          if Time.now - start_time >= config[:pod_ready_timeout]
            raise ActionFailed, "service account default did not appear in namespace #{namespace} " \
                                "within #{config[:pod_ready_timeout]} seconds"
          end
          sleep(1)
        end
      end

      # Best-effort removal of whatever a failed create left behind.
      def cleanup_failed_create(state, pod_id, namespace)
        if state[:namespace_owned]
          debug("Failure during create, trying to clean up namespace #{state[:namespace]}")
          delete_instance_namespace(state)
        elsif state[:kubernetes_resources]
          debug("Failure during create, trying to clean up #{state[:kubernetes_resources].join(', ')}")
          delete_stand_resources(state, namespace)
        elsif pod_id
          debug("Failure during create, trying to clean up pod #{pod_id}")
          run_command(kubectl_command('delete', 'pod', pod_id, '--now', namespace: namespace))
        end
      rescue ShellCommandFailed => cleanup_ex
        # Welp, we tried.
        debug("Cleanup failed, continuing anyway: #{cleanup_ex}")
      end

      def delete_stand_resources(state, namespace)
        unless state[:kubernetes_resources].empty?
          run_command(kubectl_command('delete', *state[:kubernetes_resources], '--ignore-not-found', '--wait=false', namespace: namespace))
        end
        forget_instance(state)
      end

      # Drop what create recorded, including the VM SSH key.
      def forget_instance(state)
        %i{kubernetes_resources kubernetes_stand_id pod_id multinode hostname username}.each { |key| state.delete(key) }
        remove_ssh_key(state)
      end

      def delete_instance_namespace(state)
        run_command(kubectl_command('delete', 'namespace', state[:namespace], '--ignore-not-found', '--wait=false', namespace: nil))
        state.delete(:namespace)
        state.delete(:namespace_owned)
        forget_instance(state)
      end

      def describe_status(status)
        return 'unknown' unless status
        ([status[:phase]] + status[:reasons]).compact.join(', ')
      end

      public

      # (see Base#destroy)
      def destroy(state)
        # Deleting an owned namespace removes the pod and anything else in it.
        return delete_instance_namespace(state) if state[:namespace_owned]
        return delete_stand_resources(state, state[:namespace] || kube_namespace) if state[:kubernetes_resources]
        return unless state[:pod_id]
        run_command(kubectl_command('delete', 'pod', state[:pod_id], '--now', namespace: state[:namespace] || kube_namespace))
        # Explicitly not waiting for the delete to finish, if k8s has problems
        # with deletes in the future, I can add a wait here.
      rescue ShellCommandFailed => ex
        raise unless ex.to_s.include?('(NotFound)')
      end

    end
  end
end
