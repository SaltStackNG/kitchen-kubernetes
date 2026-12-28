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

require 'fileutils'
require 'securerandom'
require 'shellwords'

require 'kitchen/login_command'
require 'kitchen/shell_out'
require 'kitchen/transport/base'

require 'kitchen/multinode'

require 'kitchen-kubernetes/endpoint'
require 'kitchen-kubernetes/helper'


module Kitchen
  module Transport

    # Kubernetes transport for Kitchen. Uses kubectl exec.
    #
    # @author Noah Kantrowitz <noah@coderanger>
    # @since 1.0.0
    # @see Kitchen::Driver::Kubernetes
    class Kubernetes < Kitchen::Transport::Base
      include Kitchen::Multinode::Mixins::Transport

      kitchen_transport_api_version 1
      multinode_api_version 1
      multinode_capabilities_path File.expand_path('kubernetes_capabilities.yml', __dir__)

      # Settings shared with the driver. Unset ones are filled from the driver
      # configuration (see Driver::Kubernetes#finalize_config!), so usually
      # only the driver needs to be configured.
      SHARED_SETTINGS = %i{kubectl_command context namespace rsync_command rsync_rsh}.freeze

      default_config :kubectl_command, 'kubectl'
      default_config :context, nil
      default_config :namespace, nil
      default_config :rsync_command, 'rsync'
      # nil means auto-generate from kubectl_command and context.
      default_config :rsync_rsh, nil

      # (see Base#connection)
      def connection(state, &block)
        # The driver records the namespace it used; fall back to config.
        open_connection(pod_id: state[:pod_id], namespace: state[:namespace] || config[:namespace], &block)
      end

      # (see Kitchen::Multinode::Mixins::Transport#validate_endpoint)
      def validate_endpoint(_type, endpoint)
        KitchenKubernetes::Endpoint.errors(endpoint)
      end

      # Connection to one node of a multi-node stand, from its inventory
      # endpoint. Unset endpoint fields fall back to the transport settings.
      #
      # (see Kitchen::Multinode::Mixins::Transport#connection_for)
      def connection_for(_node, _type, endpoint, _state, &block)
        open_connection(
          pod_id: endpoint.fetch('pod'),
          namespace: endpoint['namespace'] || config[:namespace],
          context: endpoint['context'] || config[:context],
          container: endpoint['container'],
          &block
        )
      end

      private

      def open_connection(pod_id:, namespace:, context: config[:context], container: nil, &block)
        # No persistent anything so no need to reuse connections.
        Connection.new(
          pod_id: pod_id,
          container: container,
          kubectl_command: config[:kubectl_command],
          context: context,
          namespace: namespace,
          rsync_command: config[:rsync_command],
          rsync_rsh: config[:rsync_rsh],
          log_level: config[:log_level],
          logger: logger
        ).tap do |conn|
          block.call(conn) if block
        end
      end

      public

      # Volume shared between the default and rsync containers.
      SHARED_DIR = '/tmp/kitchen'.freeze

      class Connection < Kitchen::Transport::Base::Connection
        include ShellOut
        include KitchenKubernetes::Helper

        # (see Base::Connection#execute)
        def execute(command)
          return if command.nil?
          # Run via kubectl exec. Commands from provisioners/verifiers are shell
          # snippets (pipes, &&, redirects, env vars), so hand them to a shell.
          run_command(kubectl_command('exec', '--tty', "--container=#{container}", options[:pod_id], '--', '/bin/sh', '-c', command))
        end

        # (see Base::Connection#upload)
        def upload(locals, remote)
          return if locals.empty?
          # Use rsync over kubectl exec to send files. rsync runs in the
          # sidecar, which only shares the kitchen volume with the default
          # container, so other targets are staged there and copied into place.
          remote = remote.to_s
          if remote == SHARED_DIR || remote.start_with?("#{SHARED_DIR}/")
            return run_command(rsync_command + Array(locals) + ["#{options[:pod_id]}:#{remote}"])
          end
          # rsync creates only the last path component, so stage directly
          # under the shared directory.
          staging = "#{SHARED_DIR}/.transfer-upload-#{SecureRandom.hex(8)}"
          begin
            run_command(rsync_command + Array(locals) + ["#{options[:pod_id]}:#{staging}/"])
            target = Shellwords.escape(remote)
            execute("mkdir -p #{target} && cp -a #{staging}/. #{target}/")
          ensure
            execute("rm -rf #{staging}")
          end
        end

        # (see Base::Connection#download)
        def download(remotes, local)
          # Same semantics as Kitchen's ssh transport: make sure the parent of
          # the local target exists, then fetch each remote path into it.
          FileUtils.mkdir_p(File.dirname(local))
          # rsync runs in the sidecar, which only shares the kitchen volume
          # with the default container, so stage each path there first.
          staging = "#{SHARED_DIR}/.transfer/download-#{SecureRandom.hex(8)}"
          begin
            Array(remotes).map(&:to_s).each do |remote|
              execute("mkdir -p #{staging} && cp -a #{Shellwords.escape(remote)} #{staging}/")
              run_command(rsync_command + ["#{options[:pod_id]}:#{staging}/#{File.basename(remote)}", local])
            end
          ensure
            execute("rm -rf #{staging}")
          end
        end

        # Common rsync invocation over kubectl exec.
        #
        # @return [Array<String>]
        def rsync_command
          [options[:rsync_command], '--archive', '--progress', '--blocking-io', '--rsh', rsync_rsh] +
            (options[:log_level] == :debug ? %w{--verbose --verbose --verbose} : [])
        end

        # Container that runs commands (the rsync sidecar only moves files).
        #
        # @return [String]
        def container
          options[:container] || KitchenKubernetes::Endpoint::DEFAULT_CONTAINER
        end

        # Remote shell command for rsync. Rsync invokes it as
        # `<rsh> <pod_id> <rsync server command...>`, so we wrap kubectl exec in
        # a tiny Ruby shim to splice the pod name in at the right spot.
        #
        # @return [String]
        def rsync_rsh
          return options[:rsync_rsh] if options[:rsync_rsh]
          kubectl = kubectl_command('exec', '--stdin', '--container=rsync')
          shim = "exec(*#{kubectl.inspect}, ARGV[0], '--', *ARGV[1..-1])"
          # Rsync splits this string itself: words are space-separated and
          # single quotes are escaped by doubling them (no backslashes).
          [RbConfig.ruby, '-e', shim].map {|arg| "'#{arg.gsub("'", "''")}'" }.join(' ')
        end

        # (see Base::Connection#login_command)
        def login_command
          # Find a valid login shell and exec it. This is so weridly complex
          # because it has to work with a /bin/sh that might be bash, dash, or
          # busybox. Also CentOS images doesn't have `which` for some reason.
          # Dash's `type` is super weird so use `which` first in case of dash but
          # fall back to `type` for basically just CentOS.
          login_cmd = "IFS=$'\n'; for f in `which bash zsh sh 2>/dev/null || type -P bash zsh sh`; do exec \"$f\" -l; done"
          cmd = kubectl_command('exec', '--stdin', '--tty', "--container=#{container}", options[:pod_id], '--', '/bin/sh', '-c', login_cmd)
          LoginCommand.new(cmd[0], cmd.drop(1))
        end
      end
    end
  end
end
