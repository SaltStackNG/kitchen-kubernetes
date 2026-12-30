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

require 'kitchen/driver/kubernetes'
require 'kitchen/provisioner/shell'
require 'kitchen/verifier/shell'
require 'kitchen/transport/exec'
require 'kitchen/transport/ssh'
require 'tmpdir'
require 'yaml'
require 'kitchen/multinode/contract_testing/rspec'

RSpec.describe Kitchen::Driver::Kubernetes do
  after { FileUtils.remove_entry(kitchen_root) }
  # Permission checks have their own examples; elsewhere everything is allowed.
  before { allow_any_instance_of(described_class).to receive(:permission?).and_return(true) }

  let(:logged_output) { StringIO.new }
  let(:logger) { Logger.new(logged_output) }
  let(:kitchen_root) { Dir.mktmpdir }
  let(:common_config) { {kitchen_root: kitchen_root, test_base_path: kitchen_root} }
  let(:driver_config) { {} }
  let(:driver) { described_class.new(common_config.merge(driver_config)) }
  let(:provisioner) { Kitchen::Provisioner::Shell.new(common_config) }
  let(:verifier) { Kitchen::Verifier::Shell.new(common_config) }
  # Kitchen's default when kitchen.yml has no transport section.
  let(:transport) { Kitchen::Transport::Ssh.new(common_config) }
  let(:platform) { Kitchen::Platform.new(name: 'centos-7') }
  let(:suite) { Kitchen::Suite.new(name: 'default') }
  let(:instance) do
    Kitchen::Instance.new(
      driver: driver,
      transport: transport,
      provisioner: provisioner,
      verifier: verifier,
      lifecycle_hooks: Kitchen::LifecycleHooks.new({}, state_file: nil),
      logger: logger,
      platform: platform,
      suite: suite,
      state_file: Kitchen::StateFile.new('/nonexistent', 'default-centos-7')
    )
  end

  describe '#finalize_config!' do
    it 'works with non-Chef provisioners and verifiers' do
      instance
      expect(instance.transport).to be_a(Kitchen::Transport::Kubernetes)
    end

    context 'with the default ssh transport' do
      let(:driver_config) { {kubectl_command: '/opt/bin/kubectl', context: 'my-ctx', namespace: 'ns'} }

      it 'replaces it with a Kubernetes transport configured from the driver' do
        expect(instance.transport).to be_a(Kitchen::Transport::Kubernetes)
        expect(kubernetes_settings(instance.transport)).to eq(kubectl_command: '/opt/bin/kubectl', context: 'my-ctx', namespace: 'ns')
      end

      it 'keeps it when replace_ssh_transport is false' do
        driver_config[:replace_ssh_transport] = false
        expect(instance.transport).to be(transport)
      end
    end

    context 'with an explicit Kubernetes transport' do
      let(:driver_config) { {kubectl_command: '/opt/bin/kubectl', context: 'driver-ctx', namespace: 'ns'} }
      let(:transport) { Kitchen::Transport::Kubernetes.new(common_config.merge(context: 'transport-ctx')) }

      it 'keeps the same transport object' do
        expect(instance.transport).to be(transport)
      end

      it 'prefers its own settings and fills the rest from the driver' do
        expect(kubernetes_settings(instance.transport)).to eq(kubectl_command: '/opt/bin/kubectl', context: 'transport-ctx', namespace: 'ns')
      end
    end

    context 'with an explicit Kubernetes transport rebuilt per node' do
      let(:driver_config) { {kubectl_command: '/opt/bin/kubectl', rsync_command: '/opt/bin/rsync'} }
      let(:transport) { Kitchen::Transport::Kubernetes.new(common_config.dup) }

      # kitchen-multinode-core builds one transport per node from the
      # provided configuration of the instance transport.
      it 'passes the inherited settings on to per-node transports' do
        provided = instance.transport.instance_variable_get(:@provided_config)
        per_node = Kitchen::Plugin.load(Kitchen::Transport, 'kubernetes', provided.dup)
        expect(per_node[:kubectl_command]).to eq '/opt/bin/kubectl'
        expect(per_node[:rsync_command]).to eq '/opt/bin/rsync'
      end
    end

    context 'with another explicitly chosen transport' do
      let(:transport) { Kitchen::Transport::Exec.new(common_config) }

      it 'does not replace it' do
        expect(instance.transport).to be(transport)
      end
    end

    it 'disables sudo for any provisioner and verifier (containers run as root)' do
      instance
      expect(provisioner[:sudo]).to be false
      expect(verifier[:sudo]).to be false
    end
  end

  def kubernetes_settings(plugin)
    %i{kubectl_command context namespace}.to_h { |key| [key, plugin[key]] }
  end

  describe 'InSpec integration' do
    let(:driver_config) { {kubectl_command: '/opt/bin/kubectl', context: 'my-ctx'} }
    let(:verifier) do
      require 'kitchen/verifier/inspec'
      Kitchen::Verifier::Inspec.new(common_config.merge(reporter: ['cli']))
    end
    subject(:runner_options) do
      instance.verifier.send(:runner_options, instance.transport, {pod_id: 'mypod'}, 'centos-7', 'default')
    end

    it 'uses the kubernetes train backend for the pod' do
      expect(runner_options).to include('backend' => 'kubernetes_hack', 'pod' => 'mypod', 'container' => 'default')
    end

    it 'passes the configured kubectl and context' do
      expect(runner_options).to include('kubectl_path' => '/opt/bin/kubectl', 'context' => 'my-ctx')
    end

    it 'passes the namespace' do
      driver_config[:namespace] = 'kitchen-ns'
      expect(runner_options).to include('namespace' => 'kitchen-ns')
    end

    it 'prefers the namespace recorded in state' do
      driver_config[:namespace] = 'kitchen-ns'
      opts = instance.verifier.send(:runner_options, instance.transport, {pod_id: 'mypod', namespace: 'from-state'}, 'centos-7', 'default')
      expect(opts).to include('namespace' => 'from-state')
    end

    it 'keeps the common kitchen-inspec options' do
      expect(runner_options).to include(:backend_cache, 'reporter' => ['cli'])
    end
  end

  describe '#create' do
    let(:state) { {} }
    let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 600} }
    let(:statuses) { [] }

    def pod_json(phase, waiting_reason = nil)
      status = {phase: phase}
      status[:containerStatuses] = [{name: 'default', state: {waiting: {reason: waiting_reason}}}] if waiting_reason
      {status: status}.to_json
    end

    before do
      instance
      allow(driver).to receive(:sleep)
      allow(driver).to receive(:run_command)
      allow(Mixlib::ShellOut).to receive(:new) do |cmd|
        # Service account polls of new namespaces do not consume pod statuses.
        stdout = cmd.include?('serviceaccount') ? '{}' : statuses.shift || statuses_fallback
        double('shellout', run_command: nil, error?: false, stdout: stdout)
      end
    end
    let(:statuses_fallback) { pod_json('Pending') }

    it 'records the pod once it is Running' do
      statuses.push(pod_json('Pending'), pod_json('Running'))
      driver.create(state)
      expect(state[:pod_id]).to eq 'mypod'
    end

    it 'fails fast and cleans up if the pod terminates' do
      statuses.push(pod_json('Failed'))
      expect(driver).to receive(:run_command).with(array_including('delete', 'pod', 'mypod'))
      expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed, /Failed/)
      expect(state[:pod_id]).to be_nil
    end

    context 'with a namespace' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 600, namespace: 'kitchen-ns'} }

      it 'uses it for every kubectl call and records it in state' do
        statuses.push(pod_json('Running'))
        expect(driver).to receive(:run_command).with(array_including('--namespace', 'kitchen-ns', 'create'), anything)
        expect(Mixlib::ShellOut).to receive(:new).with(array_including('--namespace', 'kitchen-ns', 'get'))
        driver.create(state)
        expect(state[:namespace]).to eq 'kitchen-ns'
      end

      it 'deletes the pod from the namespace recorded in state' do
        expect(driver).to receive(:run_command).with(array_including('--namespace', 'from-state', 'delete', 'pod', 'mypod'))
        driver.destroy(pod_id: 'mypod', namespace: 'from-state')
      end
    end

    context 'with namespace_per_instance' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace_per_instance: true} }
      let(:calls) { [] }

      before do
        allow(driver).to receive(:run_command) { |*args| calls << [args[0], (args[1] || {})[:input]] }
      end

      it 'creates a labeled namespace first and the pod inside it' do
        statuses.push(pod_json('Running'))
        driver.create(state)
        ns_cmd, ns_yaml = calls[0]
        expect(ns_cmd).to include('create', '--filename', '-')
        namespace = YAML.safe_load(ns_yaml)
        name = namespace['metadata']['name']
        expect(namespace).to include('kind' => 'Namespace', 'metadata' => include('labels' => include('heritage' => 'kitchen-kubernetes')))
        expect(calls[1][0]).to include('--namespace', name, 'create')
        expect(state).to include(pod_id: 'mypod', namespace: name, namespace_owned: true)
      end

      describe 'waiting for the default service account' do
        let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 600, namespace_per_instance: true} }
        let(:events) { [] }
        let(:missing_polls) { 2 }

        before do
          polls = 0
          allow(driver).to receive(:run_command) do |*args|
            calls << [args[0], (args[1] || {})[:input]]
            events << (args[0].include?('namespace') && args[0].include?('delete') ? :delete_namespace : :create)
          end
          allow(Mixlib::ShellOut).to receive(:new) do |cmd|
            if cmd.include?('serviceaccount')
              polls += 1
              events << :service_account_poll
              found = polls > missing_polls
              double('shellout', run_command: nil, error?: !found, stdout: found ? '{}' : '', stderr: '')
            else
              double('shellout', run_command: nil, error?: false, stdout: {status: {phase: 'Running'}}.to_json)
            end
          end
          allow(driver).to receive(:sleep)
        end

        it 'creates the pod only once the service account exists' do
          driver.create(state)
          expect(events).to eq %i{create service_account_poll service_account_poll service_account_poll create}
        end

        context 'when it never appears' do
          let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace_per_instance: true} }
          let(:missing_polls) { Float::INFINITY }

          it 'fails, names the service account and deletes the namespace' do
            expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed, /service account default/)
            expect(events.last).to eq :delete_namespace
          end
        end
      end

      it 'deletes the whole namespace when create fails' do
        statuses.push(pod_json('Failed'))
        expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed)
        name = YAML.safe_load(calls.first[1])['metadata']['name']
        expect(calls.last[0]).to include('delete', 'namespace', name)
        expect(calls.map(&:first)).not_to include(include('pod'))
      end

      context 'together with a namespace option' do
        let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace_per_instance: true, namespace: 'other'} }

        it 'is refused before anything is created' do
          expect { driver.create(state) }.to raise_error(Kitchen::UserError, /namespace_per_instance/)
          expect(calls).to be_empty
        end
      end

      it 'deletes the owned namespace on destroy, even without a pod' do
        driver.destroy(namespace: 'mypod', namespace_owned: true)
        expect(calls.map(&:first)).to match [array_including('delete', 'namespace', 'mypod', '--ignore-not-found')]
        expect(calls.first[0]).not_to include('--namespace')
      end
    end

    context 'when the pod never becomes ready' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0} }
      let(:statuses_fallback) { pod_json('Pending', 'ImagePullBackOff') }

      it 'times out, reports the reason and cleans up' do
        expect(driver).to receive(:run_command).with(array_including('delete', 'pod', 'mypod'))
        expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed, /ImagePullBackOff/)
      end
    end
  end

  describe 'multi-node contract' do
    let(:plugin_config) { common_config }

    it_behaves_like 'a kitchen-multinode plugin'

    context 'when creating a single node' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: 'ns', context: 'ctx'} }
      let(:state) { {} }

      before do
        instance
        allow(driver).to receive(:sleep)
        allow(Mixlib::ShellOut).to receive(:new) { double('shellout', run_command: nil, error?: false, stdout: {status: {phase: 'Running'}}.to_json) }
      end

      it 'publishes the pod as node default in the inventory' do
        allow(driver).to receive(:run_command)
        driver.create(state)
        inventory = Kitchen::Multinode::Inventory.from_state(state)
        expect(inventory.node_names).to eq ['default']
        node = inventory.node('default')
        expect(node.kind).to eq 'container'
        expect(node.platform).to eq 'centos-7'
        expect(node.endpoint('kubernetes_exec')).to eq(
          'endpoint_schema' => 1, 'pod' => 'mypod', 'namespace' => 'ns', 'context' => 'ctx', 'container' => 'default'
        )
      end

      it 'keeps the single-node state keys for standard plugins' do
        allow(driver).to receive(:run_command)
        driver.create(state)
        expect(state).to include(pod_id: 'mypod', namespace: 'ns')
      end
    end

    context 'with a multi-node topology' do
      let(:topology) do
        {
          controller: 'control',
          nodes: {
            'control' => {},
            'node-a' => {cpus: 2, memory: '1Gi'},
            'node-b' => {platform: 'ubuntu-24.04'},
          },
        }
      end
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: 'ns', context: 'ctx', topology: topology} }
      let(:state) { {} }
      let(:calls) { [] }
      let(:phase) { 'Running' }
      let(:manifests) { calls.filter_map { |_cmd, input| input && YAML.safe_load(input) } }
      let(:service) { manifests.find { |m| m['kind'] == 'Service' } }
      let(:pods) { manifests.select { |m| m['kind'] == 'Pod' }.to_h { |m| [m['metadata']['labels']['kitchen-kubernetes/node'], m] } }

      before do
        instance
        allow(driver).to receive(:sleep)
        allow(driver).to receive(:run_command) { |*args| calls << [args[0], (args[1] || {})[:input]] }
        allow(Mixlib::ShellOut).to receive(:new) { double('shellout', run_command: nil, error?: false, stdout: {status: {phase: phase}}.to_json) }
      end

      it 'creates a headless service selecting the stand pods' do
        driver.create(state)
        expect(service['spec']).to include('clusterIP' => 'None', 'publishNotReadyAddresses' => true,
                                           'selector' => {'kitchen-kubernetes/stand' => state[:kubernetes_stand_id]})
        expect(service['metadata']['name']).to eq "kitchen-#{state[:kubernetes_stand_id]}"
      end

      it 'creates one pod per node, addressable by node name' do
        driver.create(state)
        expect(pods.keys).to contain_exactly('control', 'node-a', 'node-b')
        pods.each do |node, pod|
          expect(pod['metadata']['name']).to eq "#{node}-#{state[:kubernetes_stand_id]}"
          expect(pod['spec']).to include('hostname' => node, 'subdomain' => service['metadata']['name'])
        end
      end

      it 'uses the image of each node platform' do
        driver.create(state)
        images = pods.transform_values { |pod| pod['spec']['containers'].find { |c| c['name'] == 'default' }['image'] }
        expect(images).to eq('control' => 'centos:7', 'node-a' => 'centos:7', 'node-b' => 'ubuntu:24.04')
      end

      it 'turns cpus and memory into container resources' do
        driver.create(state)
        resources = pods['node-a']['spec']['containers'].find { |c| c['name'] == 'default' }['resources']
        expect(resources).to eq('requests' => {'cpu' => '2', 'memory' => '1073741824'}, 'limits' => {'cpu' => '2', 'memory' => '1073741824'})
        expect(pods['control']['spec']['containers'].first).not_to have_key('resources')
      end

      it 'publishes every node with its internal address' do
        driver.create(state)
        inventory = Kitchen::Multinode::Inventory.from_state(state)
        stand = state[:kubernetes_stand_id]
        expect(inventory.node_names).to contain_exactly('control', 'node-a', 'node-b')
        node = inventory.node('node-a')
        expect(node.internal_address).to eq "node-a.kitchen-#{stand}"
        expect(node.endpoint('kubernetes_exec')).to include('pod' => "node-a-#{stand}", 'namespace' => 'ns', 'context' => 'ctx')
        expect(inventory.node('node-b').platform).to eq 'ubuntu-24.04'
      end

      it 'points the single-node state keys at the controller' do
        driver.create(state)
        expect(state).to include(pod_id: "control-#{state[:kubernetes_stand_id]}", namespace: 'ns')
      end

      context 'when a pod fails' do
        let(:phase) { 'Failed' }

        it 'removes every resource it created and forgets them' do
          expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed)
          delete = calls.map(&:first).find { |cmd| cmd.include?('delete') }
          stand = delete.grep(/^pod\//).first[/-(\w+)\z/, 1]
          expect(delete).to include('--namespace', 'ns', "service/kitchen-#{stand}", "pod/control-#{stand}",
                                    "pod/node-a-#{stand}", "pod/node-b-#{stand}", '--ignore-not-found')
          expect(state).not_to include(:kubernetes_resources, :pod_id, :multinode)
        end
      end

      it 'deletes the recorded resources on destroy' do
        driver.destroy(kubernetes_resources: ['service/kitchen-x', 'pod/control-x'], namespace: 'ns', pod_id: 'control-x')
        expect(calls.map(&:first)).to match [array_including('--namespace', 'ns', 'delete', 'service/kitchen-x', 'pod/control-x', '--ignore-not-found')]
      end
    end

    context 'with a mixed multi-node topology (container + VM)' do
      let(:topology) do
        {
          controller: 'lb-1',
          nodes: {
            'lb-1' => {kind: 'container'},
            'master-1' => {kind: 'vm', cpus: 2, memory: '4Gi'},
            'worker-1' => {kind: 'vm'},
          },
        }
      end
      let(:driver_config) do
        {pod_name: 'mypod', pod_ready_timeout: 0, namespace: 'ns', context: 'ctx',
         topology: topology, vm: {access: 'pod_ip'}}
      end
      let(:state) { {} }
      let(:calls) { [] }
      let(:created) { [] }
      let(:connection) { double('ssh connection', wait_until_ready: nil, execute: nil) }
      let(:manifests) { created }
      let(:service) { created.find { |m| m['kind'] == 'Service' && m['spec']&.key?('clusterIP') } }
      let(:pods) { created.select { |m| m['kind'] == 'Pod' }.to_h { |m| [m['metadata']['labels']['kitchen-kubernetes/node'], m] } }
      let(:vmis) { created.select { |m| m['kind'] == 'VirtualMachineInstance' }.to_h { |m| [m['metadata']['labels']['kitchen-kubernetes/node'], m] } }
      let(:secrets) { created.select { |m| m['kind'] == 'Secret' } }

      before do
        instance
        allow(driver).to receive(:sleep)
        allow(driver).to receive(:run_command) do |*args|
          cmd = args[0]
          input = (args[1] || {})[:input]
          if cmd.include?('delete')
            calls << [cmd, nil]
            ''
          else
            manifest = input.is_a?(String) ? (JSON.parse(input) rescue YAML.safe_load(input)) : nil
            created << manifest if manifest
            calls << [cmd, input]
            JSON.generate((manifest || {}).merge('metadata' => (manifest || {}).fetch('metadata', {}).merge('uid' => 'uid-1')))
          end
        end
        allow(Mixlib::ShellOut).to receive(:new) do |cmd|
          stdout =
            if cmd.include?(KitchenKubernetes::Kubevirt::VMI_RESOURCE)
              {status: {phase: 'Running', interfaces: [{ipAddress: '10.244.0.5'}], conditions: []}}
            else
              {status: {phase: 'Running'}}
            end
          double('shellout', run_command: nil, error?: false, stdout: JSON.generate(stdout), stderr: '')
        end
        allow(instance.transport).to receive(:connection).and_yield(connection)
        # VM nodes use an SSH transport for wait_for_guest, not the instance
        # transport (which is Kubernetes when the controller is a container).
        ssh_transport = double('ssh transport')
        allow(ssh_transport).to receive(:connection).and_yield(connection)
        allow(driver).to receive(:vm_ssh_transport).and_return(ssh_transport)
      end

      it 'creates a headless service, pods for containers and VMIs for VMs' do
        driver.create(state)
        expect(service['spec']).to include('clusterIP' => 'None')
        expect(pods.keys).to eq ['lb-1']
        expect(vmis.keys).to contain_exactly('master-1', 'worker-1')
      end

      it 'gives VMIs hostname and subdomain for DNS resolution through the headless service' do
        driver.create(state)
        stand = state[:kubernetes_stand_id]
        vmis.each do |node_name, vmi|
          expect(vmi['spec']).to include('hostname' => node_name, 'subdomain' => "kitchen-#{stand}")
          expect(vmi['metadata']['labels']).to include('kitchen-kubernetes/stand' => stand)
        end
      end

      it 'creates Secrets for each VM with stand labels' do
        driver.create(state)
        stand = state[:kubernetes_stand_id]
        vm_names = vmis.values.map { |v| v['metadata']['name'] }
        vm_names.each do |name|
          ssh_secret = secrets.find { |s| s['metadata']['name'] == "#{name}-ssh" }
          cloudinit_secret = secrets.find { |s| s['metadata']['name'] == "#{name}-cloudinit" }
          expect(ssh_secret).not_to be_nil
          expect(cloudinit_secret).not_to be_nil
          expect(ssh_secret['metadata']['labels']).to include('kitchen-kubernetes/stand' => stand)
        end
      end

      it 'uses VM cpus and memory from the topology node, falling back to vm defaults' do
        driver.create(state)
        master = vmis['master-1']
        worker = vmis['worker-1']
        expect(master['spec']['domain']).to include('cpu' => {'cores' => 2}, 'memory' => {'guest' => '4Gi'})
        # worker-1 has no size, so uses vm defaults
        expect(worker['spec']['domain']).to include('cpu' => {'cores' => 2}, 'memory' => {'guest' => '4Gi'})
      end

      it 'points the single-node state keys at the container controller' do
        driver.create(state)
        stand = state[:kubernetes_stand_id]
        expect(state[:pod_id]).to eq "lb-1-#{stand}"
        expect(state[:namespace]).to eq 'ns'
        expect(state).not_to have_key(:hostname)
      end

      it 'publishes container nodes with kubernetes_exec and VM nodes with ssh endpoints' do
        driver.create(state)
        inventory = Kitchen::Multinode::Inventory.from_state(state)
        stand = state[:kubernetes_stand_id]
        expect(inventory.node_names).to contain_exactly('lb-1', 'master-1', 'worker-1')
        # Container node
        lb = inventory.node('lb-1')
        expect(lb.kind).to eq 'container'
        expect(lb.endpoint('kubernetes_exec')).to include('pod' => "lb-1-#{stand}")
        expect(lb.internal_address).to eq "lb-1.kitchen-#{stand}"
        # VM node
        master = inventory.node('master-1')
        expect(master.kind).to eq 'vm'
        expect(master.endpoint('ssh')).to include('host' => '10.244.0.5', 'user' => 'kitchen')
        expect(master.internal_address).to eq "master-1.kitchen-#{stand}"
      end

      it 'cleans up everything on failure' do
        allow(Mixlib::ShellOut).to receive(:new) do |cmd|
          if cmd.include?(KitchenKubernetes::Kubevirt::VMI_RESOURCE)
            double('shellout', run_command: nil, error?: false,
                   stdout: JSON.generate(status: {phase: 'Failed', conditions: [{type: 'Ready', message: 'no kvm'}]}), stderr: '')
          else
            double('shellout', run_command: nil, error?: false,
                   stdout: JSON.generate(status: {phase: 'Running'}), stderr: '')
          end
        end
        expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed)
        delete_cmd = calls.map(&:first).find { |cmd| cmd.include?('delete') }
        expect(delete_cmd).to include('--ignore-not-found')
        expect(state).not_to include(:pod_id, :kubernetes_resources)
      end
    end

    describe '#validate_topology' do
      def problems(nodes)
        instance
        driver.validate_topology(Kitchen::Multinode::Topology.normalize({nodes: nodes}, platform: 'centos-7'))
      end

      it 'accepts plain nodes' do
        expect(problems('a' => {}, 'b' => {cpus: 1, memory: '512Mi'})).to eq []
      end

      it 'rejects node names too long for a pod name with the stand suffix' do
        expect(problems('a' * 60 => {}, 'b' => {})).to include(match(/at most 54/))
      end

      it 'accepts VM nodes in multi-node stands' do
        expect(problems('a' => {kind: 'vm'}, 'b' => {})).to eq []
      end

    it 'rejects backend options it does not understand' do
        expect(problems('a' => {options: {gpu: true}}, 'b' => {})).to include(match(/options/))
      end
    end

    context 'with a topology the driver cannot provide' do
      let(:driver_config) { {pod_name: 'mypod', topology: {nodes: {'a' => {kind: 'system_container'}}}} }

      it 'is rejected before anything is created' do
        instance
        expect(driver).not_to receive(:run_command)
        expect { driver.create({}) }.to raise_error(Kitchen::UserError, /system_container/)
      end
    end

    context 'when the ssh transport is kept' do
      let(:driver_config) { {pod_name: 'mypod', replace_ssh_transport: false} }

      it 'is rejected before anything is created because ssh cannot reach pods without sshd' do
        instance
        expect(driver).not_to receive(:run_command)
        expect { driver.create({}) }.to raise_error(Kitchen::UserError, /container.ssh/)
      end
    end
  end

  describe 'namespace settings' do
    let(:calls) { [] }
    let(:state) { {} }
    let(:warnings) { logged_output.string.lines.grep(/WARN/).join }

    before do
      instance
      allow(driver).to receive(:sleep)
      allow(driver).to receive(:run_command) { |*args| calls << [args[0], (args[1] || {})[:input]] }
      allow(Mixlib::ShellOut).to receive(:new) { double('shellout', run_command: nil, error?: false, stdout: {status: {phase: 'Running'}}.to_json) }
    end

    def created_kinds
      calls.filter_map { |_cmd, input| input && YAML.safe_load(input)['kind'] }
    end

    context 'with mode shared and a name' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: {mode: 'shared', name: 'ci'}} }

      it 'creates the pod in that namespace' do
        driver.create(state)
        expect(calls.first[0]).to include('--namespace', 'ci', 'create')
        expect(created_kinds).to eq ['Pod']
        expect(state[:namespace]).to eq 'ci'
      end

      it 'gives the transport the namespace name' do
        expect(instance.transport[:namespace]).to eq 'ci'
      end
    end

    context 'with mode shared and no name' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: {mode: 'shared'}} }

      it 'uses the kubeconfig default namespace' do
        driver.create(state)
        expect(calls.first[0]).not_to include('--namespace')
      end
    end

    context 'with mode per_instance' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: {mode: 'per_instance'}} }

      it 'creates and owns a namespace for the instance' do
        driver.create(state)
        expect(created_kinds).to eq %w{Namespace Pod}
        expect(state).to include(namespace_owned: true)
      end
    end

    describe 'generated namespace names' do
      let(:mode) { {mode: 'per_instance'} }
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: mode} }
      let(:name) do
        driver.create(state)
        YAML.safe_load(calls.first[1])['metadata']['name']
      end

      it 'are <prefix>-<instance>-<random> with prefix kitchen by default' do
        expect(name).to match(/\Akitchen-default-centos-7-[a-z0-9]{8}\z/)
      end

      it 'do not include the login or host name of the runner' do
        allow(Etc).to receive(:getlogin).and_return('someone')
        allow(Socket).to receive(:gethostname).and_return('somehost')
        expect(name).not_to include('someone')
        expect(name).not_to include('somehost')
      end

      context 'with a prefix' do
        let(:mode) { {mode: 'per_instance', prefix: 'team-salt'} }

        it 'start with it' do
          expect(name).to match(/\Ateam-salt-default-centos-7-[a-z0-9]{8}\z/)
        end
      end

      context 'with a long instance name' do
        let(:suite) { Kitchen::Suite.new(name: 'Very_Long.' + 'x' * 60) }

        it 'are shortened to a valid namespace name that keeps the random suffix' do
          expect(name.length).to be <= 63
          expect(name).to match(/\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\z/)
          expect(name).to match(/\Akitchen-very-longx+-[a-z0-9]{8}\z/)
        end
      end

      ['Team', '-team', 'team-', 'team_salt', 'x' * 41, 42].each do |prefix|
        context "with the invalid prefix #{prefix.inspect}" do
          let(:mode) { {mode: 'per_instance', prefix: prefix} }

          it 'is rejected before anything is created' do
            expect { driver.create(state) }.to raise_error(Kitchen::UserError, /prefix/)
            expect(calls).to be_empty
          end
        end
      end
    end

    context 'with the legacy namespace_per_instance option' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace_per_instance: true} }

      it 'still works and warns about the new form' do
        driver.create(state)
        expect(created_kinds).to eq %w{Namespace Pod}
        expect(warnings).to include('namespace_per_instance', 'mode: per_instance')
      end
    end

    context 'with settings of the other mode left over from merged configuration' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: {mode: 'shared', name: 'ci', prefix: 'team'}} }

      it 'ignores them with a warning' do
        driver.create(state)
        expect(state[:namespace]).to eq 'ci'
        expect(warnings).to include('prefix', 'ignored')
      end
    end

    context 'with mode per_instance and a leftover name' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: {mode: 'per_instance', name: 'ci'}} }

      it 'ignores the name with a warning' do
        driver.create(state)
        expect(state).to include(namespace_owned: true)
        expect(state[:namespace]).not_to eq 'ci'
        expect(warnings).to include('name', 'ignored')
      end
    end

    {
      'an unknown mode' => {mode: 'sometimes'},
      'an unknown key' => {mode: 'shared', nmae: 'ci'},
      'a non-string name' => {mode: 'shared', name: 42},
      'a list' => ['ci'],
    }.each do |what, value|
      context "with #{what}" do
        let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: value} }

        it 'is rejected before anything is created' do
          expect { driver.create(state) }.to raise_error(Kitchen::UserError, /namespace/)
          expect(calls).to be_empty
        end
      end
    end
  end

  describe 'permission preflight' do
    let(:calls) { [] }
    let(:checks) { [] }
    let(:denied) { [] }
    let(:can_i_error) { nil }
    let(:state) { {} }

    before do
      allow_any_instance_of(described_class).to receive(:permission?).and_call_original
      instance
      allow(driver).to receive(:sleep)
      allow(driver).to receive(:run_command) { |*args| calls << args[0] }
      allow(Mixlib::ShellOut).to receive(:new) do |cmd|
        if cmd.include?('can-i')
          verb, resource = cmd[(cmd.index('can-i') + 1), 2]
          subresource = cmd.find { |arg| arg.start_with?('--subresource=') }&.split('=', 2)&.last
          check = [verb, [resource, subresource].compact.join('/')]
          checks << [check.join(' '), cmd.include?('--namespace') ? cmd[cmd.index('--namespace') + 1] : nil]
          if can_i_error
            double('shellout', run_command: nil, error?: true, stdout: '', stderr: can_i_error, exitstatus: 1)
          else
            no = denied.include?(check.join(' '))
            double('shellout', run_command: nil, error?: no, stdout: no ? "no\n" : "yes\n", stderr: '', exitstatus: no ? 1 : 0)
          end
        else
          double('shellout', run_command: nil, error?: false, stdout: {status: {phase: 'Running'}}.to_json)
        end
      end
    end

    context 'in a shared namespace' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, context: 'ctx', namespace: 'ci'} }

      it 'checks the pod permissions in that namespace before creating' do
        driver.create(state)
        expect(checks).to contain_exactly(['create pods', 'ci'], ['get pods', 'ci'], ['delete pods', 'ci'], ['create pods/exec', 'ci'])
        expect(calls).not_to be_empty
      end
    end

    context 'for a multi-node stand' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: 'ci', topology: {nodes: {'a' => {}, 'b' => {}}}} }

      it 'also checks the service permissions' do
        driver.create(state)
        expect(checks.map(&:first)).to include('create services', 'delete services')
      end
    end

    context 'with a namespace per instance' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: {mode: 'per_instance'}} }

      it 'checks the namespace permissions cluster-wide' do
        driver.create(state)
        expect(checks).to contain_exactly(['create namespaces', nil], ['delete namespaces', nil])
      end
    end

    context 'when permissions are missing' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace: 'ci'} }
      let(:denied) { ['create pods/exec', 'delete pods'] }

      it 'lists all of them in one error before anything is created' do
        expect { driver.create(state) }.to raise_error(Kitchen::UserError) { |error|
          expect(error.message).to include('create pods/exec', 'delete pods', 'ci')
          expect(error.message).not_to include('get pods')
        }
        expect(calls).to be_empty
      end
    end

    context 'when kubectl auth can-i fails' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0} }
      let(:can_i_error) { 'Unable to connect to the server' }

      it 'reports it before anything is created' do
        expect { driver.create(state) }.to raise_error(Kitchen::UserError, /Unable to connect/)
        expect(calls).to be_empty
      end
    end

    context 'with check_permissions disabled' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, check_permissions: false} }

      it 'does not ask' do
        driver.create(state)
        expect(checks).to be_empty
      end
    end
  end

  describe 'system labels' do
    let(:calls) { [] }
    let(:manifests) do
      instance
      allow(driver).to receive(:sleep)
      allow(driver).to receive(:run_command) { |*args| calls << (args[1] || {})[:input] }
      allow(Mixlib::ShellOut).to receive(:new) { double('shellout', run_command: nil, error?: false, stdout: {status: {phase: 'Running'}}.to_json) }
      state = {}
      driver.create(state)
      calls.compact.map { |input| YAML.safe_load(input) }.group_by { |m| m['kind'] }.merge('state' => state)
    end
    let(:base_labels) do
      {
        'heritage' => 'kitchen-kubernetes',
        'kitchen-kubernetes/managed-by' => 'kitchen-kubernetes',
        'kitchen-kubernetes/instance' => 'default-centos-7',
      }
    end

    def labels(manifest)
      manifest['metadata']['labels']
    end

    context 'for a single pod in its own namespace' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, namespace_per_instance: true} }

      it 'marks the namespace and the pod' do
        expect(labels(manifests['Namespace'].first)).to eq base_labels
        expect(labels(manifests['Pod'].first)).to eq base_labels
      end
    end

    context 'for a multi-node stand' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, topology: {nodes: {'a' => {}, 'b' => {}}}} }

      it 'marks the service and every pod with the stand, and pods with their node' do
        stand = manifests['state'][:kubernetes_stand_id]
        expect(labels(manifests['Service'].first)).to eq base_labels.merge('kitchen-kubernetes/stand' => stand)
        expect(manifests['Pod'].map { |pod| labels(pod) }).to contain_exactly(
          base_labels.merge('kitchen-kubernetes/stand' => stand, 'kitchen-kubernetes/node' => 'a'),
          base_labels.merge('kitchen-kubernetes/stand' => stand, 'kitchen-kubernetes/node' => 'b')
        )
      end
    end

    context 'with an instance name that is not a valid label value' do
      let(:suite) { Kitchen::Suite.new(name: 'x' * 70) }
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0} }

      it 'stores a valid, shortened label value' do
        value = labels(manifests['Pod'].first)['kitchen-kubernetes/instance']
        expect(value.length).to be <= 63
        expect(value).to match(/\A[a-z0-9]([-a-z0-9_.]*[a-z0-9])?\z/i)
      end
    end
  end

  describe 'user labels and annotations' do
    let(:calls) { [] }
    let(:state) { {} }
    let(:namespace) { {mode: 'per_instance', labels: {'pod-security.kubernetes.io/enforce' => 'privileged'}, annotations: {'janitor/ttl' => '4h'}} }
    let(:extra) { {} }
    let(:driver_config) do
      {pod_name: 'mypod', pod_ready_timeout: 0, namespace: namespace, topology: {nodes: {'a' => {}, 'b' => {}}},
       labels: {'team' => 'salt', 'suite' => '%{suite}', 'enabled' => true},
       annotations: {'ci/job' => 'job-%{instance}'}}.merge(extra)
    end
    let(:manifests) do
      driver.create(state)
      calls.filter_map { |_cmd, input| input && YAML.safe_load(input) }.group_by { |m| m['kind'] }
    end
    let(:warnings) { logged_output.string.lines.grep(/WARN/).join }

    before do
      instance
      allow(driver).to receive(:sleep)
      allow(driver).to receive(:run_command) { |*args| calls << [args[0], (args[1] || {})[:input]] }
      allow(Mixlib::ShellOut).to receive(:new) { double('shellout', run_command: nil, error?: false, stdout: {status: {phase: 'Running'}}.to_json) }
    end

    def metadata(manifest, key)
      manifest['metadata'][key] || {}
    end

    it 'puts the driver labels and annotations on every resource, with placeholders filled in' do
      resources = manifests.values_at('Namespace', 'Service', 'Pod').flatten
      expect(resources.size).to eq 4
      resources.each do |resource|
        expect(metadata(resource, 'labels')).to include('team' => 'salt', 'suite' => 'default', 'enabled' => 'true',
                                                        'kitchen-kubernetes/managed-by' => 'kitchen-kubernetes')
        expect(metadata(resource, 'annotations')).to include('ci/job' => 'job-default-centos-7')
      end
    end

    it 'puts the namespace labels and annotations only on the namespace' do
      expect(metadata(manifests['Namespace'].first, 'labels')).to include('pod-security.kubernetes.io/enforce' => 'privileged')
      expect(metadata(manifests['Namespace'].first, 'annotations')).to include('janitor/ttl' => '4h')
      (manifests['Pod'] + manifests['Service']).each do |resource|
        expect(metadata(resource, 'labels')).not_to have_key('pod-security.kubernetes.io/enforce')
        expect(metadata(resource, 'annotations')).not_to have_key('janitor/ttl')
      end
    end

    it 'keeps the annotations the driver sets on pods' do
      expect(metadata(manifests['Pod'].first, 'annotations')).to include('coderanger.net/kitchen-instance' => 'default-centos-7')
    end

    context 'with namespace labels in shared mode' do
      let(:namespace) { {mode: 'shared', name: 'ci', labels: {'a' => 'b'}} }

      it 'ignores them with a warning, as there is no namespace to label' do
        expect(manifests).not_to have_key('Namespace')
        expect(warnings).to include('namespace labels is ignored')
      end
    end

    {
      'the reserved label heritage' => {labels: {'heritage' => 'mine'}},
      'a label in the reserved prefix' => {labels: {'kitchen-kubernetes/stand' => 'x'}},
      'an annotation in the reserved prefix' => {annotations: {'kitchen-kubernetes/note' => 'x'}},
      'an annotation the driver sets' => {annotations: {'coderanger.net/kitchen-instance' => 'x'}},
    }.each do |what, settings|
      context "with #{what}" do
        let(:extra) { settings }

        it 'is rejected before anything is created' do
          expect { driver.create(state) }.to raise_error(Kitchen::UserError, /reserved/)
          expect(calls).to be_empty
        end
      end
    end

    {
      'an invalid label key' => {labels: {'bad key' => 'x'}},
      'an invalid label value' => {labels: {'team' => 'not valid!'}},
      'a label value too long after substitution' => {labels: {'team' => "#{'x' * 60}-%{instance}"}},
      'an unknown placeholder' => {labels: {'team' => '%{owner}'}},
      'a non-scalar value' => {annotations: {'note' => {'a' => 1}}},
      'labels that are not a mapping' => {labels: ['team']},
    }.each do |what, settings|
      context "with #{what}" do
        let(:extra) { settings }

        it 'is rejected before anything is created' do
          expect { driver.create(state) }.to raise_error(Kitchen::UserError, /label|annotation/)
          expect(calls).to be_empty
        end
      end
    end
  end

  describe 'images' do
    let(:calls) { [] }
    let(:images) do
      instance
      allow(driver).to receive(:sleep)
      allow(driver).to receive(:run_command) { |*args| calls << (args[1] || {})[:input] }
      allow(Mixlib::ShellOut).to receive(:new) { double('shellout', run_command: nil, error?: false, stdout: {status: {phase: 'Running'}}.to_json) }
      driver.create({})
      calls.compact.map { |input| YAML.safe_load(input) }.select { |m| m['kind'] == 'Pod' }.to_h do |pod|
        [pod['metadata']['labels']['kitchen-kubernetes/node'] || 'default',
         pod['spec']['containers'].find { |c| c['name'] == 'default' }['image']]
      end
    end

    context 'with an image for the platform' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, images: {'centos-7' => 'registry.example.org/centos-salt:7'}} }

      it 'uses it' do
        expect(images).to eq('default' => 'registry.example.org/centos-salt:7')
      end
    end

    context 'with the oci form' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, images: {'centos-7' => {'oci' => 'registry.example.org/centos-salt:7'}}} }

      it 'uses it' do
        expect(images).to eq('default' => 'registry.example.org/centos-salt:7')
      end
    end

    context 'with only a containerDisk for the platform' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, images: {'centos-7' => {'containerDisk' => 'registry.example.org/centos-disk:7'}}} }

      it 'still guesses the container image for pods' do
        expect(images).to eq('default' => 'centos:7')
      end
    end

    describe '#container_disk_for' do
      let(:driver_config) do
        {images: {'debian-13' => {'oci' => 'debian:13', 'containerDisk' => 'registry.example.org/debian-disk:13'},
                  'ubuntu-24.04' => 'ubuntu:24.04'}}
      end

      it 'uses the containerDisk of the platform' do
        instance
        expect(driver.container_disk_for('debian-13')).to eq 'registry.example.org/debian-disk:13'
      end

      it 'falls back to quay.io/containerdisks/<name>:<version>' do
        instance
        expect(driver.container_disk_for('ubuntu-24.04')).to eq 'quay.io/containerdisks/ubuntu:24.04'
        expect(driver.container_disk_for('fedora-41')).to eq 'quay.io/containerdisks/fedora:41'
      end
    end

    context 'with an explicit image' do
      let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, image: 'mine:1', images: {'centos-7' => 'other:7'}} }

      it 'prefers the image option' do
        expect(images).to eq('default' => 'mine:1')
      end
    end

    context 'for a multi-node stand' do
      let(:driver_config) do
        {pod_name: 'mypod', pod_ready_timeout: 0,
         images: {'centos-7' => 'registry.example.org/centos-salt:7', 'ubuntu-24.04' => {oci: 'registry.example.org/ubuntu-salt:24.04'}},
         topology: {nodes: {'a' => {}, 'b' => {platform: 'ubuntu-24.04'}, 'c' => {platform: 'debian-12'}}}}
      end

      it 'resolves each node platform, falling back to <name>:<version>' do
        expect(images).to eq('a' => 'registry.example.org/centos-salt:7',
                             'b' => 'registry.example.org/ubuntu-salt:24.04',
                             'c' => 'debian:12')
      end
    end

    {
      'a list' => ['centos:7'],
      'an empty image' => {'centos-7' => ''},
      'an unknown form' => {'centos-7' => {'disk' => 'x'}},
      'an empty containerDisk' => {'centos-7' => {'containerDisk' => ''}},
      'an empty mapping' => {'centos-7' => {}},
      'extra keys' => {'centos-7' => {'oci' => 'x', 'pull' => 'always'}},
    }.each do |what, value|
      context "with #{what}" do
        let(:driver_config) { {pod_name: 'mypod', pod_ready_timeout: 0, images: value} }

        it 'is rejected before anything is created' do
          instance
          expect(driver).not_to receive(:run_command)
          expect { driver.create({}) }.to raise_error(Kitchen::UserError, /images/)
        end
      end
    end
  end

  describe 'pod template' do
    let(:driver_config) { {pod_name: 'mypod', init_system: 'systemd', image_pull_policy: 'Always', image_pull_secrets: 'regcred'} }
    let(:pod) do
      yaml = nil
      instance
      allow(driver).to receive(:wait_for_pod)
      allow(driver).to receive(:run_command) {|_cmd, opts| yaml = opts[:input] }
      expect { driver.create({}) }.not_to output.to_stderr
      YAML.safe_load(yaml)
    end
    let(:default_container) { pod['spec']['containers'].find {|c| c['name'] == 'default' } }
    let(:volumes) { pod['spec']['volumes'].map {|v| [v['name'], v] }.to_h }

    it 'renders the default container' do
      expect(default_container).to include('image' => 'centos:7', 'imagePullPolicy' => 'Always', 'command' => ['/sbin/init'])
    end

    it 'uses tmpfs for all systemd runtime volumes' do
      %w{systemd-tmp systemd-run systemd-lock}.each do |name|
        expect(volumes[name]).to eq('name' => name, 'emptyDir' => {'medium' => 'Memory'})
      end
    end

    it 'renders image pull secrets' do
      expect(pod['spec']['imagePullSecrets']).to eq [{'name' => 'regcred'}]
    end

    describe 'Chef install' do
      let(:chef_parts) do
        {
          init: pod['spec'].key?('initContainers'),
          volume: volumes.key?('chef'),
          mount: default_container['volumeMounts'].any? { |m| m['mountPath'] == '/opt/chef' },
        }
      end

      it 'is skipped for non-Chef provisioners by default' do
        expect(chef_parts).to eq(init: false, volume: false, mount: false)
      end

      context 'with a Chef provisioner' do
        let(:provisioner) do
          stub_const('Kitchen::Provisioner::ChefBase', Class.new(Kitchen::Provisioner::Base))
          Kitchen::Provisioner::ChefBase.new(common_config)
        end

        it 'is added by default' do
          expect(chef_parts).to eq(init: true, volume: true, mount: true)
        end

        it 'can be disabled' do
          driver_config[:chef_install] = false
          expect(chef_parts).to eq(init: false, volume: false, mount: false)
        end
      end

      it 'can be forced on' do
        driver_config[:chef_install] = true
        expect(chef_parts).to eq(init: true, volume: true, mount: true)
      end

      it 'rejects unknown values before creating anything' do
        driver_config[:chef_install] = 'sometimes'
        instance
        expect(driver).not_to receive(:run_command)
        expect { driver.create({}) }.to raise_error(Kitchen::UserError, /chef_install/)
      end
    end
  end

  describe 'pod_name' do
    it 'is a valid RFC 1123 name even with underscores and caps in login/host' do
      allow(Etc).to receive(:getlogin).and_return('Test_User')
      allow(Socket).to receive(:gethostname).and_return('My_Host.example.com')
      expect(instance.driver[:pod_name]).to match(/\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\z/)
      expect(instance.driver[:pod_name].length).to be <= 63
    end
  end

  describe '#default_image' do
    it 'maps platform name to image:tag' do
      expect(instance.driver.default_image).to eq 'centos:7'
    end
  end
end
