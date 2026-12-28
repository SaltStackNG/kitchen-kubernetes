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

require 'kitchen/verifier/train_kubernetes_hack'

RSpec.describe Train::Transports::KubernetesHack do
  let(:options) { {pod: 'mypod', kubectl_path: '/opt/bin/kubectl', context: 'my-ctx', container: 'default'} }
  let(:kubectl_args) do
    args = nil
    allow(Mixlib::ShellOut).to receive(:new) do |cmd, **_opts|
      args = cmd
      double('shellout', run_command: nil, error?: false, stdout: 'ok', stderr: '', exitstatus: 0)
    end
    described_class.new(options).connection.run_command('id -u')
    args
  end

  it 'runs the command in the pod through kubectl exec' do
    expect(kubectl_args).to eq ['/opt/bin/kubectl', 'exec', '--context', 'my-ctx', '--container', 'default', 'mypod', '--', '/bin/sh', '-c', 'id -u']
  end

  it 'passes the namespace when set' do
    options[:namespace] = 'kitchen-ns'
    expect(kubectl_args).to include('--namespace', 'kitchen-ns')
  end
end
