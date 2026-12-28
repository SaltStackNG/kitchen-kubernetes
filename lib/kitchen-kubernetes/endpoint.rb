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
require 'json_schemer'


module KitchenKubernetes
  # The kubernetes_exec inventory endpoint published by the driver and
  # accepted by the transport. Its schema ships with this plugin, not with
  # kitchen-multinode-core.
  #
  # @since 2.0
  module Endpoint
    TYPE = 'kubernetes_exec'.freeze
    VERSION = 1
    SCHEMA_PATH = File.expand_path('schemas/endpoint.kubernetes_exec.v1.json', __dir__)
    # Container the transport execs into unless the endpoint says otherwise.
    DEFAULT_CONTAINER = 'default'.freeze

    # Problems with an endpoint, empty when valid. Messages name JSON
    # pointers, like kitchen-multinode-core, so values are not echoed.
    #
    # @param endpoint [Hash] endpoint with string or symbol keys
    # @return [Array<String>]
    def self.errors(endpoint)
      data = endpoint.to_h { |key, value| [key.to_s, value] }
      schemer.validate(data).map do |error|
        pointer = error['data_pointer'].to_s
        pointer.empty? ? error['error'].to_s : "#{pointer}: #{error['error']}"
      end
    end

    # Build an endpoint hash, leaving out unset optional fields.
    #
    # @return [Hash{String => Object}]
    def self.build(pod:, namespace: nil, context: nil, container: DEFAULT_CONTAINER)
      {
        'endpoint_schema' => VERSION,
        'pod' => pod,
        'namespace' => namespace,
        'context' => context,
        'container' => container,
      }.compact
    end

    def self.schemer
      @schemer ||= JSONSchemer.schema(JSON.parse(File.read(SCHEMA_PATH)))
    end
    private_class_method :schemer
  end
end
