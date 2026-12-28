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
