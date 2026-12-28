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
require 'kitchen/transport/ssh'
require 'kitchen/verifier/shell'
require 'tmpdir'
require 'yaml'

# Scenarios ported from the kitchen-kubevirt driver by sidb999.
RSpec.describe Kitchen::Driver::Kubernetes, 'KubeVirt VM nodes' do
  after { FileUtils.remove_entry(kitchen_root) }
  before { allow_any_instance_of(described_class).to receive(:permission?).and_return(true) }

  let(:logged_output) { StringIO.new }
  let(:kitchen_root) { Dir.mktmpdir }
  let(:common_config) { {kitchen_root: kitchen_root, test_base_path: kitchen_root} }
  let(:vm) { {access: 'pod_ip'} }
  let(:node) { {kind: 'vm', cpus: 1, memory: '1Gi'} }
  let(:extra) { {} }
  let(:driver_config) do
    {pod_name: 'myvm', pod_ready_timeout: 0, namespace: 'ns', topology: {nodes: {'vm' => node}}, vm: vm}.merge(extra)
  end
  let(:driver) { described_class.new(common_config.merge(driver_config)) }
  let(:provisioner) { Kitchen::Provisioner::Shell.new(common_config) }
  let(:verifier) { Kitchen::Verifier::Shell.new(common_config) }
  let(:transport) { Kitchen::Transport::Ssh.new(common_config) }
  let(:instance) do
    Kitchen::Instance.new(
      driver: driver, transport: transport, provisioner: provisioner, verifier: verifier,
      lifecycle_hooks: Kitchen::LifecycleHooks.new({}, state_file: nil),
      logger: Logger.new(logged_output),
      platform: Kitchen::Platform.new(name: 'centos-7'), suite: Kitchen::Suite.new(name: 'default'),
      state_file: Kitchen::StateFile.new('/nonexistent', 'default-centos-7')
    )
  end

  let(:state) { {} }
  let(:created) { [] }
  let(:deleted) { [] }
  let(:phase) { 'Running' }
  let(:connection) { double('ssh connection', wait_until_ready: nil, execute: nil) }
  let(:vmi) { created.find { |m| m['kind'] == 'VirtualMachineInstance' } }
  let(:service) { created.find { |m| m['kind'] == 'Service' } }

  before do
    instance
    allow(driver).to receive(:sleep)
    allow(driver).to receive(:run_command) do |*args|
      cmd = args[0]
      input = (args[1] || {})[:input]
      if cmd.include?('delete')
        deleted << cmd
        ''
      else
        manifest = YAML.safe_load(input)
        created << manifest
        JSON.generate(manifest.merge('metadata' => manifest['metadata'].merge('uid' => 'uid-1')))
      end
    end
    allow(Mixlib::ShellOut).to receive(:new) do |cmd|
      stdout =
        if cmd.include?('services')
          {status: {loadBalancer: {ingress: [{ip: '192.0.2.10'}]}}}
        else
          {status: {phase: phase, interfaces: [{ipAddress: '198.51.100.7'}],
                    conditions: [{type: 'Ready', message: 'no kvm'}]}}
        end
      double('shellout', run_command: nil, error?: false, stdout: JSON.generate(stdout), stderr: '')
    end
    allow(instance.transport).to receive(:connection).and_yield(connection)
  end

  it 'boots a bridged VM from the platform containerDisk with external DNS' do
    driver.create(state)
    expect(vmi['apiVersion']).to eq 'kubevirt.io/v1'
    expect(vmi['metadata']).to include('name' => 'myvm', 'labels' => include('kitchen-kubernetes/managed-by' => 'kitchen-kubernetes'))
    spec = vmi['spec']
    expect(spec['domain']).to include('cpu' => {'cores' => 1}, 'memory' => {'guest' => '1Gi'})
    expect(spec['domain']['devices']['interfaces']).to eq [{'name' => 'default', 'bridge' => {}}]
    expect(spec).to include('dnsPolicy' => 'None', 'dnsConfig' => {'nameservers' => %w{1.1.1.1 8.8.8.8}})
    root = spec['volumes'].find { |v| v['name'] == 'root' }
    expect(root['containerDisk']).to eq('image' => 'quay.io/containerdisks/centos:7')
  end

  it 'uses the VM defaults for size when the node sets none' do
    node.delete(:cpus)
    node.delete(:memory)
    driver.create(state)
    expect(vmi['spec']['domain']).to include('cpu' => {'cores' => 2}, 'memory' => {'guest' => '4Gi'})
  end

  it 'puts only the public key into cloud-init, for a passwordless sudo user' do
    driver.create(state)
    user_data = vmi['spec']['volumes'].find { |v| v['name'] == 'cloudinit' }['cloudInitNoCloud']['userData']
    expect(user_data).to start_with("#cloud-config\n")
    user = YAML.safe_load(user_data)['users'].first
    expect(user).to include('name' => 'kitchen', 'sudo' => 'ALL=(ALL) NOPASSWD:ALL')
    expect(user['ssh_authorized_keys'].first).to start_with('ssh-ed25519 ')
    expect(user_data).not_to include('PRIVATE KEY')
  end

  it 'records how the ssh transport reaches the VM' do
    driver.create(state)
    expect(state).to include(hostname: '198.51.100.7', username: 'kitchen')
    expect(File.read(state[:ssh_key])).to include('PRIVATE KEY')
    expect(state).not_to have_key(:pod_id)
  end

  it 'publishes the VM with an ssh endpoint in the inventory' do
    driver.create(state)
    node = Kitchen::Multinode::Inventory.from_state(state).node('vm')
    expect(node.kind).to eq 'vm'
    expect(node.internal_address).to eq '198.51.100.7'
    expect(node.endpoint('ssh')).to eq('endpoint_schema' => 1, 'host' => '198.51.100.7', 'port' => 22,
                                       'user' => 'kitchen', 'key_ref' => state[:ssh_key])
  end

  it 'waits for SSH and cloud-init' do
    expect(connection).to receive(:wait_until_ready)
    expect(connection).to receive(:execute).with(/cloud-init status --wait/)
    driver.create(state)
  end

  it 'keeps the ssh transport and sudo, as the VM user is not root' do
    expect(instance.transport).to be(transport)
    expect(provisioner[:sudo]).to be true
  end

  context 'with a load balancer' do
    let(:vm) { {access: 'load_balancer', service_annotations: {'metallb.universe.tf/address-pool' => 'lab'}} }

    it 'exposes SSH through a Service owned by the VM' do
      driver.create(state)
      expect(service['spec']).to include('type' => 'LoadBalancer', 'ports' => [{'name' => 'ssh', 'port' => 22, 'targetPort' => 22}])
      expect(service['spec']['selector']).to eq('kitchen-kubernetes/vm' => 'myvm')
      expect(vmi['metadata']['labels']).to include('kitchen-kubernetes/vm' => 'myvm')
      expect(service['metadata']['ownerReferences']).to eq [{'apiVersion' => 'kubevirt.io/v1', 'kind' => 'VirtualMachineInstance', 'name' => 'myvm', 'uid' => 'uid-1'}]
      expect(service['metadata']['annotations']).to include('metallb.universe.tf/address-pool' => 'lab')
      expect(state[:hostname]).to eq '192.0.2.10'
    end
  end

  context 'with access: auto' do
    let(:vm) { {access: 'auto'} }

    it 'uses the pod IP inside a cluster' do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('KUBERNETES_SERVICE_HOST').and_return('10.96.0.1')
      driver.create(state)
      expect(service).to be_nil
      expect(state[:hostname]).to eq '198.51.100.7'
    end

    it 'uses a load balancer elsewhere' do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('KUBERNETES_SERVICE_HOST').and_return(nil)
      driver.create(state)
      expect(service).not_to be_nil
      expect(state[:hostname]).to eq '192.0.2.10'
    end
  end

  context 'when the VM fails' do
    let(:phase) { 'Failed' }

    it 'reports the VM conditions and removes the VM and its key' do
      expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed, /no kvm/)
      expect(deleted.flatten).to include('virtualmachineinstances.kubevirt.io/myvm')
      expect(Dir.glob(File.join(kitchen_root, '.kitchen', '*.key*'))).to be_empty
      expect(state).not_to include(:hostname, :kubernetes_resources)
    end
  end

  context 'when the VM never gets an address' do
    let(:phase) { 'Scheduling' }

    it 'times out' do
      expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed, /no address after 0 seconds/)
    end
  end

  {
    'an unknown interface' => {interface: 'tap'},
    'an unknown access' => {access: 'vpn'},
    'an unknown setting' => {intreface: 'bridge'},
    'oversized cloud-init data' => {cloud_config: {write_files: [{path: '/x', content: 'x' * 3000}]}},
  }.each do |what, settings|
    context "with #{what}" do
      let(:vm) { settings }

      it 'refuses before touching the cluster' do
        expect { driver.create(state) }.to raise_error(Kitchen::UserError, /vm|cloud-init/)
        expect(created).to be_empty
      end
    end
  end

  context 'with oversized cloud-init data and a namespace per instance' do
    let(:vm) { {cloud_config: {write_files: [{path: '/x', content: 'x' * 3000}]}} }
    let(:extra) { {namespace: {mode: 'per_instance'}} }

    it 'refuses before creating the namespace' do
      expect { driver.create(state) }.to raise_error(Kitchen::UserError, /cloud-init/)
      expect(created).to be_empty
    end
  end

  context 'with a generated name' do
    let(:extra) { {pod_name: nil}.tap { |c| c.delete(:pod_name) } }
    let(:driver_config) { {pod_ready_timeout: 0, namespace: 'ns', topology: {nodes: {'vm' => node}}, vm: vm} }

    # Kitchen evaluates the pod_name default again on every access.
    it 'uses one name for the VM, its Service and its key' do
      vm[:access] = 'load_balancer'
      driver.create(state)
      name = vmi['metadata']['name']
      expect(service['metadata']['name']).to eq name
      expect(File.basename(state[:ssh_key], '.key')).to eq name
    end
  end

  it 'does nothing when the VM already exists' do
    driver.create(state)
    created.clear
    driver.create(state)
    expect(created).to be_empty
  end

  describe '#destroy' do
    it 'deletes the VM, its Service and the key' do
      driver.create(state)
      key = state[:ssh_key]
      driver.destroy(state)
      expect(deleted.last).to include('virtualmachineinstances.kubevirt.io/myvm', '--ignore-not-found')
      expect(File.exist?(key)).to be false
      expect(state).not_to include(:hostname, :ssh_key, :username)
    end
  end
end
