# typed: strict
# frozen_string_literal: true

require "pathname"
require "yaml"
require_relative "../value_equality"
require_relative "mcp_server"

module Dev
  module Agent
    # What a project says about the agent passes run in its checkout — the
    # `agent:` block of its dev.yml:
    #
    #   agent:
    #     models:
    #       run: <model id>          # per verb: `run`, `build-node`
    #     mcp:
    #       allow:                   # the servers a session is opened with
    #         - name: github
    #           command: npx
    #           args: [-y, "@modelcontextprotocol/server-github"]
    #           env: [GITHUB_TOKEN]
    #
    # Read from the checkout the agent works in (`--cwd`), not the one dev
    # was invoked from: the policy is the worked-on project's. A checkout
    # without a dev.yml, or one without the block, has the empty policy
    # (NONE). Stateless reader; the block is the value.
    class ProjectPolicy
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The block is not a policy: a key of the wrong shape.
      class MalformedPolicyError < RuntimeError; end

      # The dev.yml key, and the block's keys.
      KEY = "agent"
      MODELS_KEY = "models"
      MCP_KEY = "mcp"
      ALLOW_KEY = "allow"

      # The model per verb, as declared.
      sig { returns(T::Hash[String, String]) }
      attr_reader :models

      # The MCP servers a session is opened with.
      sig { returns(T::Array[McpServer]) }
      attr_reader :mcp_allow

      # @param models [Hash{String => String}]
      # @param mcp_allow [Array<McpServer>]
      sig { params(models: T::Hash[String, String], mcp_allow: T::Array[McpServer]).void }
      def initialize(models: {}, mcp_allow: [])
        @models = models
        @mcp_allow = mcp_allow
      end

      # The policy of a checkout that states none.
      NONE = T.let(new.freeze, ProjectPolicy)

      class << self
        extend T::Sig

        # The policy of the checkout at +root+: its dev.yml's `agent:` block,
        # NONE without a dev.yml or without the block.
        #
        # @param root [Pathname] the checkout the agent works in
        # @return [ProjectPolicy]
        # @raise [MalformedPolicyError]
        # @raise [McpServer::MalformedServerError]
        sig { params(root: Pathname).returns(ProjectPolicy) }
        def load(root)
          path = root / Dev::DEV_YAML_FILENAME
          return NONE unless path.file?

          yaml = YAML.safe_load(path.read) || {}
          parse(yaml.is_a?(Hash) ? yaml[KEY] : nil)
        end

        # @param raw [Object, nil] the `agent:` block as YAML delivered it
        # @return [ProjectPolicy] NONE for nil
        # @raise [MalformedPolicyError]
        # @raise [McpServer::MalformedServerError]
        sig { params(raw: T.untyped).returns(ProjectPolicy) }
        def parse(raw)
          return NONE if raw.nil?
          raise MalformedPolicyError, "dev.yml `#{KEY}:` is a mapping (`#{MODELS_KEY}:`, `#{MCP_KEY}:`)" unless raw.is_a?(Hash)

          new(models: parse_models(raw[MODELS_KEY]), mcp_allow: parse_allow(raw[MCP_KEY]))
        end

        private

        # @param raw [Object, nil] the `models:` mapping
        # @return [Hash{String => String}]
        # @raise [MalformedPolicyError]
        sig { params(raw: T.untyped).returns(T::Hash[String, String]) }
        def parse_models(raw)
          return {} if raw.nil?
          raise MalformedPolicyError, "dev.yml `#{KEY}: #{MODELS_KEY}:` is a mapping of verb → model id" unless raw.is_a?(Hash)

          raw.to_h do |verb, model|
            unless model.is_a?(String) && !model.strip.empty?
              raise MalformedPolicyError, "dev.yml `#{KEY}: #{MODELS_KEY}: #{verb}:` names no model id"
            end

            [verb.to_s, model]
          end
        end

        # @param raw [Object, nil] the `mcp:` mapping
        # @return [Array<McpServer>]
        # @raise [MalformedPolicyError]
        # @raise [McpServer::MalformedServerError]
        sig { params(raw: T.untyped).returns(T::Array[McpServer]) }
        def parse_allow(raw)
          return [] if raw.nil?
          raise MalformedPolicyError, "dev.yml `#{KEY}: #{MCP_KEY}:` is a mapping (`#{ALLOW_KEY}:`)" unless raw.is_a?(Hash)

          allow = raw[ALLOW_KEY]
          return [] if allow.nil?
          raise MalformedPolicyError, "dev.yml `#{KEY}: #{MCP_KEY}: #{ALLOW_KEY}:` is a list of servers" unless allow.is_a?(Array)

          allow.map { |entry| McpServer.parse(entry) }
        end
      end

      # The model the project names for a verb, if any.
      #
      # @param verb [String] `run`, `build-node`
      # @return [String, nil]
      sig { params(verb: String).returns(T.nilable(String)) }
      def model_for(verb)
        @models[verb]
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@models, @mcp_allow]
      end
    end
  end
end
