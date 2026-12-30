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
require 'kitchen/multinode/contract_testing/rspec'

# Live kitchen-multinode-core contract against a real cluster. Runs only when
# KITCHEN_KUBERNETES_CONTEXT names a kubectl context (test/kind/run.sh sets it).
RSpec.describe Kitchen::Driver::Kubernetes, 'live multi-node contract',
               if: ENV['KITCHEN_KUBERNETES_CONTEXT'] do
  it_behaves_like 'a kitchen-multinode driver lifecycle' do
    let(:kitchen_config) do
      {
        driver: {
          name: 'kubernetes',
          context: ENV['KITCHEN_KUBERNETES_CONTEXT'],
          namespace: {mode: 'per_instance'},
          pod_ready_timeout: 300,
          topology: {controller: 'control', nodes: {'control' => {}, 'node-a' => {}}},
        },
        transport: {name: 'kubernetes'},
        provisioner: {name: 'dummy'},
        verifier: {name: 'dummy'},
        platforms: [{name: 'debian-12'}],
        suites: [{name: 'contract'}],
      }
    end
  end
end

# The same with sshd in the pods and the ssh transport. Runs only when
# KITCHEN_KUBERNETES_SSH_IMAGE names an image with openssh-server and the
# cluster has load balancers (test/kind/kubevirt/run.sh sets both).
RSpec.describe Kitchen::Driver::Kubernetes, 'live multi-node contract with container.ssh',
               if: ENV['KITCHEN_KUBERNETES_CONTEXT'] && ENV['KITCHEN_KUBERNETES_SSH_IMAGE'] do
  it_behaves_like 'a kitchen-multinode driver lifecycle' do
    let(:kitchen_config) do
      {
        driver: {
          name: 'kubernetes',
          context: ENV['KITCHEN_KUBERNETES_CONTEXT'],
          namespace: {mode: 'per_instance'},
          pod_ready_timeout: 300,
          replace_ssh_transport: false,
          container: {ssh: true, access: 'load_balancer'},
          images: {'debian-12' => ENV['KITCHEN_KUBERNETES_SSH_IMAGE']},
          topology: {controller: 'control', nodes: {'control' => {}, 'node-a' => {}}},
        },
        transport: {name: 'ssh'},
        provisioner: {name: 'dummy'},
        verifier: {name: 'dummy'},
        platforms: [{name: 'debian-12'}],
        suites: [{name: 'contract'}],
      }
    end
  end
end
