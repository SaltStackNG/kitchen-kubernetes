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
require 'kitchen/multinode/contract_testing/rspec'

RSpec.describe Kitchen::Driver::Kubernetes, 'SSH to container nodes' do
  after { FileUtils.remove_entry(kitchen_root) }
  before { allow_any_instance_of(described_class).to receive(:permission?).and_return(true) }

  let(:logged_output) { StringIO.new }
  let(:kitchen_root) { Dir.mktmpdir }
  let(:common_config) { {kitchen_root: kitchen_root, test_base_path: kitchen_root} }
  let(:container) { {ssh: true, access: 'pod_ip'} }
  let(:extra) { {} }
  let(:driver_config) do
    {pod_name: 'mypod', pod_ready_timeout: 0, namespace: 'ns', container: container}.merge(extra)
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
  let(:execs) { [] }
  let(:sshd_exit) { 0 }
  let(:connection) { double('ssh connection', wait_until_ready: nil, execute: nil) }
  let(:pods) { created.select { |m| m['kind'] == 'Pod' } }
  let(:pod) { pods.first }
  let(:default_container) { pod['spec']['containers'].find { |c| c['name'] == 'default' } }
  let(:secrets) { created.select { |m| m['kind'] == 'Secret' }.to_h { |m| [m['metadata']['name'], m] } }
  let(:lb_services) { created.select { |m| m['kind'] == 'Service' && m.dig('spec', 'type') == 'LoadBalancer' } }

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
      if cmd.include?('exec')
        execs << cmd
        next double('shellout', run_command: nil, error?: sshd_exit != 0, exitstatus: sshd_exit, stdout: '', stderr: '')
      end
      stdout =
        if cmd.include?('services')
          {status: {loadBalancer: {ingress: [{ip: '192.0.2.10'}]}}}
        elsif cmd.include?(KitchenKubernetes::Kubevirt::VMI_RESOURCE)
          {status: {phase: 'Running', interfaces: [{ipAddress: '10.244.0.5'}], conditions: []}}
        else
          {status: {phase: 'Running', podIP: '10.244.0.9'}}
        end
      double('shellout', run_command: nil, error?: false, exitstatus: 0, stdout: JSON.generate(stdout), stderr: '')
    end
    allow(instance.transport).to receive(:connection).and_yield(connection)
  end

  describe 'a single container node' do
    it 'keeps the ssh transport even though replace_ssh_transport is true' do
      expect(instance.transport).to be(transport)
    end

    it 'puts the public key and sshd settings in a Secret created before the pod' do
      driver.create(state)
      expect(created.map { |m| m['kind'] }).to eq %w{Secret Pod}
      data = secrets.fetch('mypod-ssh')['stringData']
      expect(data['authorized_keys']).to start_with('ssh-ed25519 ')
      expect(data['kitchen.conf']).to include('AuthorizedKeysFile /etc/kitchen-ssh/authorized_keys',
                                              'PermitRootLogin prohibit-password', 'PasswordAuthentication no')
      expect(created.to_s).not_to include('PRIVATE KEY')
      expect(secrets.fetch('mypod-ssh')['metadata']['labels']).to include('kitchen-kubernetes/managed-by' => 'kitchen-kubernetes')
    end

    it 'mounts the key file read-only and exposes port 22' do
      driver.create(state)
      expect(default_container['ports']).to eq [{'name' => 'ssh', 'containerPort' => 22}]
      expect(default_container['volumeMounts']).to include(
        'name' => 'kitchen-ssh', 'mountPath' => '/etc/kitchen-ssh/authorized_keys',
        'subPath' => 'authorized_keys', 'readOnly' => true
      )
      volume = pod['spec']['volumes'].find { |v| v['name'] == 'kitchen-ssh' }
      expect(volume).to eq('name' => 'kitchen-ssh', 'secret' => {'secretName' => 'mypod-ssh', 'defaultMode' => 0o644})
    end

    it 'starts sshd in the background before sleeping' do
      driver.create(state)
      script = default_container['command'].last
      expect(default_container['command'].first(2)).to eq ['/bin/sh', '-c']
      expect(default_container['env']).to include('name' => 'KITCHEN_SSHD', 'value' => '/usr/sbin/sshd')
      expect(script).to include('ssh-keygen -A', 'mkdir -p /run/sshd',
                                '"$KITCHEN_SSHD" -D -e -o AuthorizedKeysFile=/etc/kitchen-ssh/authorized_keys ' \
                                '-o PermitRootLogin=prohibit-password -o PasswordAuthentication=no &')
      expect(script.index('KITCHEN_SSHD" -D')).to be < script.index('sleep 2147483647')
    end

    it 'checks that the image has sshd' do
      driver.create(state)
      expect(execs.first).to include('exec', 'mypod', '-c', 'default', '--', 'test', '-x', '/usr/sbin/sshd')
    end

    it 'waits for SSH within pod_ready_timeout, without cloud-init' do
      expect(instance.transport).to receive(:connection)
        .with(hash_including(hostname: '10.244.0.9', username: 'root', max_wait_until_ready: 0))
        .and_yield(connection)
      expect(connection).to receive(:wait_until_ready)
      expect(connection).not_to receive(:execute)
      driver.create(state)
    end

    it 'records how the ssh transport reaches the pod, hostname last' do
      driver.create(state)
      expect(state).to include(pod_id: 'mypod', hostname: '10.244.0.9', username: 'root', namespace: 'ns')
      expect(File.read(state[:ssh_key])).to include('PRIVATE KEY')
      expect(state.keys.last).to eq :hostname
    end

    it 'publishes both the kubernetes_exec and the ssh endpoint' do
      driver.create(state)
      node = Kitchen::Multinode::Inventory.from_state(state).node('default')
      expect(node.endpoint('kubernetes_exec')).to include('pod' => 'mypod', 'namespace' => 'ns', 'container' => 'default')
      expect(node.endpoint('ssh')).to eq('endpoint_schema' => 1, 'host' => '10.244.0.9', 'port' => 22,
                                         'user' => 'root', 'key_ref' => state[:ssh_key])
    end

    it 'keeps sudo off for root' do
      expect(provisioner[:sudo]).to be false
    end

    context 'with another user' do
      let(:container) { {ssh: true, access: 'pod_ip', username: 'kitchen'} }

      it 'keeps sudo' do
        expect(provisioner[:sudo]).to be true
      end
    end

    context 'with another sshd path' do
      let(:container) { {ssh: true, access: 'pod_ip', sshd_command: '/usr/local/sbin/sshd'} }

      it 'starts and checks that one' do
        driver.create(state)
        expect(default_container['env']).to include('name' => 'KITCHEN_SSHD', 'value' => '/usr/local/sbin/sshd')
        expect(execs.first).to include('/usr/local/sbin/sshd')
      end
    end

    context 'with an image without sshd' do
      let(:sshd_exit) { 1 }

      it 'fails with a clear message and removes what it created' do
        expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed) { |error|
          expect(error.message).to include('image centos:7 has no sshd at /usr/sbin/sshd',
                                           'container.ssh: false', 'openssh-server')
        }
        expect(deleted.last).to include('pod/mypod', 'secrets/mypod-ssh', '--ignore-not-found')
        expect(Dir.glob(File.join(kitchen_root, '.kitchen', '*.key*'))).to be_empty
        expect(state).not_to include(:hostname, :pod_id, :kubernetes_resources)
      end
    end

    context 'with init_system systemd' do
      let(:extra) { {init_system: 'systemd'} }

      it 'lets systemd start sshd with a drop-in sshd configuration' do
        driver.create(state)
        expect(default_container['command']).to eq ['/sbin/init']
        expect(default_container['volumeMounts']).to include(
          'name' => 'kitchen-ssh', 'mountPath' => '/etc/ssh/sshd_config.d/kitchen.conf',
          'subPath' => 'kitchen.conf', 'readOnly' => true
        )
        expect(default_container['ports']).to eq [{'name' => 'ssh', 'containerPort' => 22}]
      end
    end

    context 'with a load balancer' do
      let(:container) { {ssh: true, access: 'load_balancer', service_annotations: {'metallb.universe.tf/address-pool' => 'lab'}} }

      it 'exposes SSH through a Service owned by the pod' do
        driver.create(state)
        service = lb_services.first
        expect(service['metadata']['name']).to eq 'mypod'
        expect(service['spec']).to include('ports' => [{'name' => 'ssh', 'port' => 22, 'targetPort' => 22}],
                                           'selector' => {'kitchen-kubernetes/pod' => 'mypod'})
        expect(pod['metadata']['labels']).to include('kitchen-kubernetes/pod' => 'mypod')
        expect(service['metadata']['ownerReferences']).to eq [{'apiVersion' => 'v1', 'kind' => 'Pod', 'name' => 'mypod', 'uid' => 'uid-1'}]
        expect(service['metadata']['annotations']).to include('metallb.universe.tf/address-pool' => 'lab')
        expect(state[:hostname]).to eq '192.0.2.10'
      end
    end

    context 'with access: auto' do
      let(:container) { {ssh: true} }

      before { allow(ENV).to receive(:[]).and_call_original }

      it 'uses the pod IP inside a cluster' do
        allow(ENV).to receive(:[]).with('KUBERNETES_SERVICE_HOST').and_return('10.96.0.1')
        driver.create(state)
        expect(lb_services).to be_empty
        expect(state[:hostname]).to eq '10.244.0.9'
      end

      it 'uses a load balancer elsewhere' do
        allow(ENV).to receive(:[]).with('KUBERNETES_SERVICE_HOST').and_return(nil)
        driver.create(state)
        expect(lb_services.size).to eq 1
        expect(state[:hostname]).to eq '192.0.2.10'
      end
    end

    it 'does nothing when the pod already exists' do
      driver.create(state)
      created.clear
      driver.create(state)
      expect(created).to be_empty
    end

    describe '#destroy' do
      let(:container) { {ssh: true, access: 'load_balancer'} }

      it 'deletes the pod, its Secret, its Service and the key' do
        driver.create(state)
        key = state[:ssh_key]
        driver.destroy(state)
        expect(deleted.last).to include('pod/mypod', 'secrets/mypod-ssh', 'services/mypod', '--ignore-not-found')
        expect(File.exist?(key)).to be false
        expect(state).not_to include(:hostname, :ssh_key, :username, :pod_id)
      end
    end
  end

  describe 'container.ssh' do
    context 'when false (the default)' do
      let(:container) { {} }

      it 'replaces the ssh transport and runs no sshd' do
        expect(instance.transport).to be_a(Kitchen::Transport::Kubernetes)
        driver.create(state)
        expect(secrets).to be_empty
        expect(default_container).not_to have_key('ports')
        expect(default_container['command'].last).not_to include('sshd')
        expect(execs).to be_empty
        expect(state).not_to have_key(:hostname)
      end

      it 'offers only kubernetes_exec for containers' do
        expect(driver.multinode_capabilities.endpoints_for('container')).to eq('kubernetes_exec' => [1])
      end
    end

    context 'when true' do
      it 'offers ssh for containers too' do
        expect(driver.multinode_capabilities.endpoints_for('container')).to eq('kubernetes_exec' => [1], 'ssh' => [1])
      end
    end

    context 'when auto' do
      let(:container) { {ssh: 'auto', access: 'pod_ip'} }

      it 'stays off when the ssh transport is replaced' do
        expect(instance.transport).to be_a(Kitchen::Transport::Kubernetes)
        driver.create(state)
        expect(secrets).to be_empty
      end

      context 'with replace_ssh_transport: false' do
        let(:extra) { {replace_ssh_transport: false} }

        it 'turns on with the kept ssh transport' do
          expect(instance.transport).to be(transport)
          driver.create(state)
          expect(secrets).to have_key('mypod-ssh')
          expect(state[:hostname]).to eq '10.244.0.9'
        end
      end
    end

    {
      'an unknown mode' => {ssh: 'yes'},
      'an unknown access' => {ssh: true, access: 'vpn'},
      'an unknown setting' => {ssh: true, usernme: 'root'},
      'a relative sshd path' => {ssh: true, sshd_command: 'sshd'},
      'an empty username' => {ssh: true, username: ''},
    }.each do |what, settings|
      context "with #{what}" do
        let(:container) { settings }

        it 'refuses before touching the cluster' do
          expect { driver.create(state) }.to raise_error(Kitchen::UserError, /container/)
          expect(created).to be_empty
        end
      end
    end
  end

  describe 'topology validation' do
    let(:container) { {} }
    let(:extra) do
      {replace_ssh_transport: false,
       topology: {controller: 'lb-1', nodes: {'lb-1' => {kind: 'container'}, 'master-1' => {kind: 'vm'}}}}
    end

    it 'rejects container nodes behind the ssh transport without container.ssh' do
      expect { driver.create(state) }.to raise_error(Kitchen::UserError) { |error|
        expect(error.message).to include('lb-1', 'container.ssh')
      }
      expect(created).to be_empty
    end
  end

  describe 'permission preflight' do
    let(:checks) { [] }

    before do
      allow(driver).to receive(:permission?) do |verb, resource, _namespace|
        checks << "#{verb} #{resource}"
        true
      end
    end

    it 'checks the secret permissions' do
      driver.create(state)
      expect(checks).to include('create secrets', 'delete secrets')
      expect(checks).not_to include('create services')
    end

    context 'with a load balancer' do
      let(:container) { {ssh: true, access: 'load_balancer'} }

      it 'also checks the service permissions' do
        driver.create(state)
        expect(checks).to include('create secrets', 'delete secrets', 'create services', 'delete services')
      end
    end
  end

  describe 'a mixed stand: container load balancer and VMs' do
    let(:container) { {ssh: 'auto', access: 'pod_ip'} }
    let(:extra) do
      {replace_ssh_transport: false, vm: {access: 'pod_ip'},
       topology: {controller: 'lb-1', nodes: {
         'lb-1' => {kind: 'container'}, 'master-1' => {kind: 'vm'},
         'worker-1' => {kind: 'vm'}, 'worker-2' => {kind: 'vm'},
       }}}
    end

    it 'passes the preflight with the ssh transport' do
      expect { driver.create(state) }.not_to raise_error
      expect(instance.transport).to be(transport)
    end

    it 'uses one key for the whole stand' do
      driver.create(state)
      keys = secrets.values.map { |s| (s['stringData']['authorized_keys'] || s['stringData']['key'])&.strip }.compact.uniq
      expect(keys.size).to eq 1
    end

    it 'runs sshd in the container pod, with stand labels on its Secret' do
      driver.create(state)
      stand = state[:kubernetes_stand_id]
      secret = secrets.fetch("lb-1-#{stand}-ssh")
      expect(secret['stringData']).to have_key('authorized_keys')
      expect(secret['metadata']['labels']).to include('kitchen-kubernetes/stand' => stand)
      expect(default_container['ports']).to eq [{'name' => 'ssh', 'containerPort' => 22}]
    end

    it 'publishes both endpoints for the container node' do
      driver.create(state)
      stand = state[:kubernetes_stand_id]
      lb = Kitchen::Multinode::Inventory.from_state(state).node('lb-1')
      expect(lb.endpoint('kubernetes_exec')).to include('pod' => "lb-1-#{stand}")
      expect(lb.endpoint('ssh')).to include('host' => '10.244.0.9', 'user' => 'root', 'key_ref' => state[:ssh_key])
      expect(lb.internal_address).to eq "lb-1.kitchen-#{stand}"
    end

    it 'points the ssh state keys at the container controller, hostname last' do
      driver.create(state)
      stand = state[:kubernetes_stand_id]
      expect(state).to include(pod_id: "lb-1-#{stand}", hostname: '10.244.0.9', username: 'root')
      expect(state.keys.last).to eq :hostname
    end

    it 'deletes the container Secret with the stand' do
      driver.create(state)
      stand = state[:kubernetes_stand_id]
      driver.destroy(state)
      expect(deleted.last).to include("pod/lb-1-#{stand}", "secrets/lb-1-#{stand}-ssh")
    end
  end

  describe 'multi-node contract with container.ssh' do
    let(:plugin_config) { common_config.merge(container: {ssh: true}) }

    it_behaves_like 'a kitchen-multinode plugin'
  end
end
