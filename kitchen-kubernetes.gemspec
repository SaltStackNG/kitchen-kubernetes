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

lib = File.expand_path('../lib', __FILE__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
require 'kitchen-kubernetes/version'

Gem::Specification.new do |spec|
  spec.name          = 'kitchen-kubernetes'
  spec.version       = KitchenKubernetes::VERSION
  spec.authors       = ['Noah Kantrowitz', 'SaltStackNG']
  spec.summary       = 'A Kubernetes driver and transport for Test Kitchen'
  spec.description   = 'Runs Test Kitchen instances as Kubernetes pods reached with kubectl exec, ' \
                       'including multi-node stands through kitchen-multinode-core.'
  spec.homepage      = 'https://github.com/SaltStackNG/kitchen-kubernetes'
  spec.license       = 'Apache-2.0'
  spec.metadata      = {
    'source_code_uri' => spec.homepage,
    'changelog_uri' => "#{spec.homepage}/blob/master/CHANGELOG.md",
  }

  spec.files         = `git ls-files`.split($/)
  spec.executables   = []
  spec.test_files    = spec.files.grep(%r{^(test|spec|features)/})
  spec.require_paths = ['lib']

  spec.required_ruby_version = '>= 3.1'

  spec.add_dependency 'kitchen-multinode-core', '~> 0.1.0.pre'
  spec.add_dependency 'test-kitchen', '>= 4.3.0', '< 5'

  spec.add_development_dependency 'bundler', '>= 2.0'
  spec.add_development_dependency 'rake', '~> 13.0'

  # Unit testing gems.
  spec.add_development_dependency 'rspec', '~> 3.2'
  spec.add_development_dependency 'rspec-its', '~> 1.2'

  # Integration testing.
  spec.add_development_dependency 'kitchen-inspec', '>= 2.0', '< 4'
  # Without a lower bound Bundler may pick inspec-core 4.x together with
  # thor 1.5, which inspec-core 4.x cannot load.
  spec.add_development_dependency 'inspec-core', '>= 5', '< 8'
end
