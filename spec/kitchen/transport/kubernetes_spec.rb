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
  end
end
