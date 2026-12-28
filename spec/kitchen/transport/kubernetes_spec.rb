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

require 'kitchen/transport/kubernetes'
require 'tmpdir'

RSpec.describe Kitchen::Transport::Kubernetes do
  let(:transport_config) do
    {
      kubectl_command: '/opt/bin/kubectl',
      context: 'my-ctx',
      rsync_command: 'rsync',
      rsync_rsh: nil,
    }
  end
  let(:transport) { described_class.new(transport_config) }
  let(:connection) { transport.connection(pod_id: 'mypod') }

  describe 'Connection#execute' do
    it 'uses the configured kubectl and context' do
      expect(connection).to receive(:run_command) do |cmd|
        expect(cmd.first(3)).to eq ['/opt/bin/kubectl', '--context', 'my-ctx']
        expect(cmd).to include('mypod')
      end
      connection.execute('true')
    end

    it 'runs the command through a shell so shell syntax works' do
      expect(connection).to receive(:run_command) do |cmd|
        expect(cmd.last(4)).to eq ['--', '/bin/sh', '-c', 'mkdir -p /tmp/x && echo "$HOME" > /tmp/x/y']
      end
      connection.execute('mkdir -p /tmp/x && echo "$HOME" > /tmp/x/y')
    end

    it 'does nothing for a nil command' do
      expect(connection).not_to receive(:run_command)
      connection.execute(nil)
    end
  end

  describe 'namespace' do
    def kubectl_args(conn)
      cmd = nil
      allow(conn).to receive(:run_command) { |c| cmd = c }
      conn.execute('true')
      cmd
    end

    it 'is omitted when not configured' do
      expect(kubectl_args(connection)).not_to include('--namespace')
    end

    context 'when configured' do
      before { transport_config[:namespace] = 'kitchen-ns' }

      it 'is passed to exec' do
        expect(kubectl_args(connection).first(5)).to eq ['/opt/bin/kubectl', '--context', 'my-ctx', '--namespace', 'kitchen-ns']
      end

      it 'is passed to login' do
        expect(connection.login_command.arguments.first(4)).to eq ['--context', 'my-ctx', '--namespace', 'kitchen-ns']
      end

      it 'is passed to the rsync remote shell' do
        cmd = nil
        allow(connection).to receive(:run_command) { |c| cmd = c }
        connection.upload(['/local/file'], '/tmp/kitchen')
        expect(cmd[cmd.index('--rsh') + 1]).to include('kitchen-ns')
      end

      it 'is overridden by the namespace recorded in state' do
        conn = transport.connection(pod_id: 'mypod', namespace: 'from-state')
        expect(kubectl_args(conn)).to include('--namespace', 'from-state')
        expect(kubectl_args(conn)).not_to include('kitchen-ns')
      end
    end
  end

  describe 'Connection#download' do
    let(:tmp) { Dir.mktmpdir }
    let(:local) { File.join(tmp, 'out', 'files') }
    let(:calls) { [] }
    let(:rsync_calls) { calls.select { |c| c.first == 'rsync' } }
    # Shell snippets run in the default container.
    let(:container_scripts) { calls.reject { |c| c.first == 'rsync' }.map(&:last) }

    before { allow(connection).to receive(:run_command) { |cmd| calls << cmd } }
    after { FileUtils.remove_entry(tmp) }

    # The rsync sidecar only shares /tmp/kitchen with the default container, so
    # remote paths are staged there first.
    it 'stages each remote path on the shared volume and rsyncs it from there' do
      connection.download(['/srv/a file', '/var/log/b'], local)
      expect(container_scripts[0]).to match(%r{\Amkdir -p (/tmp/kitchen/\.transfer/\S+) && cp -a /srv/a\\ file \1/\z})
      staging = container_scripts[0][%r{/tmp/kitchen/\.transfer/\S+}]
      expect(rsync_calls.map { |c| c.last(2) }).to eq [["mypod:#{staging}/a file", local], ["mypod:#{staging}/b", local]]
      expect(rsync_calls).to all(include('--rsh', connection.rsync_rsh))
      expect(container_scripts.last).to eq "rm -rf #{staging}"
    end

    it 'accepts a single remote path' do
      connection.download('/tmp/a', local)
      expect(rsync_calls.size).to eq 1
    end

    # Kitchen symbolizes the keys of the provisioner downloads hash.
    it 'accepts remote paths given as symbols' do
      connection.download(:'/tmp/a', local)
      expect(container_scripts.first).to include('cp -a /tmp/a ')
      expect(rsync_calls.first.last(2).first).to end_with '/a'
    end

    it 'removes the staging directory even if rsync fails' do
      allow(connection).to receive(:run_command) do |cmd|
        calls << cmd
        raise Kitchen::ShellOut::ShellCommandFailed, 'boom' if cmd.first == 'rsync'
      end
      expect { connection.download('/tmp/a', local) }.to raise_error(Kitchen::ShellOut::ShellCommandFailed)
      expect(container_scripts.last).to start_with 'rm -rf /tmp/kitchen/.transfer/'
    end

    it 'creates the parent of the local path' do
      connection.download('/tmp/a', local)
      expect(File.directory?(File.dirname(local))).to be true
    end
  end

  describe 'Connection#login_command' do
    it 'uses the configured kubectl and context' do
      login = connection.login_command
      expect(login.command).to eq '/opt/bin/kubectl'
      expect(login.arguments.first(2)).to eq ['--context', 'my-ctx']
    end
  end

  describe 'Connection#upload' do
    let(:rsh) do
      cmd = nil
      allow(connection).to receive(:run_command) { |c| cmd = c }
      connection.upload(['/local/file'], '/tmp/kitchen')
      cmd[cmd.index('--rsh') + 1]
    end

    it 'targets the pod' do
      allow(connection).to receive(:run_command) do |cmd|
        expect(cmd.last(2)).to eq ['/local/file', 'mypod:/tmp/kitchen']
      end
      connection.upload(['/local/file'], '/tmp/kitchen')
    end

    it 'builds an rsh that uses the configured kubectl and context' do
      expect(rsh).to include('/opt/bin/kubectl')
      expect(rsh).to include('my-ctx')
    end

    it 'honors an explicit rsync_rsh override' do
      transport_config[:rsync_rsh] = 'my-rsh'
      expect(rsh).to eq 'my-rsh'
    end

    context 'to a path outside the shared volume' do
      let(:calls) { [] }
      let(:rsync_calls) { calls.select { |c| c.first == 'rsync' } }
      let(:container_scripts) { calls.reject { |c| c.first == 'rsync' }.map(&:last) }

      before { allow(connection).to receive(:run_command) { |cmd| calls << cmd } }

      # The rsync sidecar only sees /tmp/kitchen, so the files are staged there
      # and copied into place inside the default container.
      it 'stages the files and copies them into place in the default container' do
        connection.upload(['/local/a', '/local/b'], '/etc/my app')
        staging = rsync_calls.first.last[%r{\Amypod:(/tmp/kitchen/\.transfer-upload-\h+)/\z}, 1]
        expect(staging).not_to be_nil
        expect(rsync_calls.first.last(3).first(2)).to eq ['/local/a', '/local/b']
        expect(container_scripts).to eq [
          "mkdir -p /etc/my\\ app && cp -a #{staging}/. /etc/my\\ app/",
          "rm -rf #{staging}",
        ]
      end

      it 'removes the staging directory even if rsync fails' do
        allow(connection).to receive(:run_command) do |cmd|
          calls << cmd
          raise Kitchen::ShellOut::ShellCommandFailed, 'boom' if cmd.first == 'rsync'
        end
        expect { connection.upload(['/local/a'], '/etc/app') }.to raise_error(Kitchen::ShellOut::ShellCommandFailed)
        expect(container_scripts).to match [start_with('rm -rf /tmp/kitchen/.transfer-upload-')]
      end

      it 'rsyncs directly into subdirectories of the shared volume' do
        connection.upload(['/local/a'], '/tmp/kitchen/data')
        expect(calls).to match [include('mypod:/tmp/kitchen/data')]
      end
    end
  end
end

require 'kitchen/multinode/contract_testing/rspec'

RSpec.describe Kitchen::Transport::Kubernetes, 'multi-node contract' do
  let(:sample_endpoints) { {kubernetes_exec: {endpoint_schema: 1, pod: 'node-a-abc', namespace: 'ns'}} }

  it_behaves_like 'a kitchen-multinode plugin'

  describe '#validate_endpoint' do
    subject(:transport) { described_class.new }

    def problems(endpoint)
      transport.validate_endpoint('kubernetes_exec', {'endpoint_schema' => 1}.merge(endpoint))
    end

    it 'accepts a pod with optional namespace, context and container' do
      expect(problems('pod' => 'node-a-x1', 'namespace' => 'ns', 'context' => 'kind-x', 'container' => 'default')).to eq []
      expect(problems('pod' => 'node-a-x1')).to eq []
    end

    it 'requires a pod' do
      expect(problems({})).to include(match(/pod/))
    end

    it 'rejects names Kubernetes would refuse' do
      expect(problems('pod' => 'Node_A')).not_to be_empty
      expect(problems('pod' => 'node-a', 'namespace' => 'NS')).not_to be_empty
    end

    it 'rejects unknown keys' do
      expect(problems('pod' => 'node-a', 'host' => 'x')).not_to be_empty
    end
  end

  describe '#connection_for' do
    let(:transport) { described_class.new(kubectl_command: '/opt/bin/kubectl', context: 'config-ctx', namespace: 'config-ns') }

    def kubectl_args(conn)
      cmd = nil
      allow(conn).to receive(:run_command) { |c| cmd = c }
      conn.execute('true')
      cmd
    end

    it 'targets the pod, namespace and context of the endpoint' do
      endpoint = {'endpoint_schema' => 1, 'pod' => 'node-a-x1', 'namespace' => 'stand-ns', 'context' => 'stand-ctx'}
      conn = transport.connection_for('node-a', 'kubernetes_exec', endpoint, {})
      expect(kubectl_args(conn)).to start_with('/opt/bin/kubectl', '--context', 'stand-ctx', '--namespace', 'stand-ns')
      expect(kubectl_args(conn)).to include('node-a-x1')
    end

    it 'execs into the container of the endpoint' do
      conn = transport.connection_for('node-a', 'kubernetes_exec', {'endpoint_schema' => 1, 'pod' => 'node-a-x1', 'container' => 'main'}, {})
      expect(kubectl_args(conn)).to include('--container=main')
      expect(conn.login_command.arguments).to include('--container=main')
    end

    it 'falls back to the transport context and namespace' do
      conn = transport.connection_for('node-a', 'kubernetes_exec', {'endpoint_schema' => 1, 'pod' => 'node-a-x1'}, {})
      expect(kubectl_args(conn)).to start_with('/opt/bin/kubectl', '--context', 'config-ctx', '--namespace', 'config-ns')
    end
  end
end
