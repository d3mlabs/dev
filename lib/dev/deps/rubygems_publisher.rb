# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/credentials"
require "dev/lifecycle/channel"
require "dev/lifecycle/head_strategy"
require "dev/lifecycle/publisher"
require "dev/lifecycle/receipt"
require "dev/lifecycle/shell"
require "dev/lifecycle/shipment"
require "dev/lifecycle/shipped_workflow"
require "dev/lifecycle/track"

module Dev
  module Deps
    # The write side of the gems entry: `gem push` of each shipped `.gem`
    # to rubygems.org. Every project whose lock pins gems gets the `deploy
    # rubygems` channel with no dev.yml line.
    #
    # rubygems.org has a single track: a pushed version is live the moment
    # it lands and its number can never be reused. So the testing track is
    # refused rather than mapped; a release's archive ships with `dev
    # deploy rubygems --release <v>`. The API key is the publisher's own:
    # the Credentials provider under `rubygems api_key` (`GEM_HOST_API_KEY`
    # in the environment overrides it), handed to `gem push` through its
    # env and never on argv. The archive is read-only input and nothing
    # lands in the scratch.
    #
    # The project publishes from the workflow dev ships
    # (`share/workflows/dev-publish-rubygems.yml`), which runs this verb on
    # a hosted runner with a trusted-publishing key in `GEM_HOST_API_KEY`.
    # A project carrying no copy of it is refused with the copy named, as
    # the remote dispatch refuses without its workflow.
    #
    # The channel's head is derived: rubygems.org keeps every pushed
    # version and no pointer — what `gem install <name>` takes is the
    # greatest non-prerelease version, computed from the versions there —
    # so a deploy moves the head by pushing a greater version, and nothing
    # moves it back.
    #
    # The project root (where `gem` runs), the shell and the credential
    # provider are fixed for a checkout and constructor-owned; the
    # shipments are per call.
    class RubygemsPublisher
      extend T::Sig
      include Lifecycle::Publisher

      # Asked to ship a working artifact: rubygems.org has no track that
      # is not live.
      class TestingTrackUnsupportedError < RuntimeError; end

      # The project carries no copy of the publish workflow.
      class PublishWorkflowMissingError < RuntimeError; end

      # A shipped archive is not a `.gem`: the target's packager does not
      # produce what this channel uploads.
      class NotAGemError < RuntimeError; end

      # `gem push` ended other than with exit 0.
      class PushFailedError < RuntimeError; end

      # The one destination this channel knows, passed to `gem push`
      # explicitly so a gemspec's `allowed_push_host` elsewhere is a
      # refusal, never a silent redirect.
      HOST = "https://rubygems.org"
      EXTENSION = ".gem"
      CREDENTIAL_NAMESPACE = "rubygems"
      CREDENTIAL_KEY = "api_key"
      # The variable `gem push` reads its key from, so the operator's own
      # environment overrides the stored credential the way it does for gem.
      API_KEY_ENV_VAR = "GEM_HOST_API_KEY"
      API_KEY_URL = "https://rubygems.org/profile/api_keys/new"
      # The workflow dev ships for this channel, under the name the project
      # carries it by.
      WORKFLOW_FILE_NAME = "dev-publish-rubygems.yml"

      # @param project_root [Pathname] where `gem push` runs
      # @param shell [Lifecycle::Shell] the process boundary
      # @param credentials [#resolve] the credential provider (default: Dev::Credentials)
      sig { params(project_root: Pathname, shell: Lifecycle::Shell, credentials: T.untyped).void }
      def initialize(project_root:, shell: Lifecycle::Shell.new, credentials: Credentials)
        @project_root = project_root
        @shell = shell
        @credentials = credentials
        @workflow = T.let(Lifecycle::ShippedWorkflow.new(file_name: WORKFLOW_FILE_NAME, root: project_root), Lifecycle::ShippedWorkflow)
      end

      # Push every shipped gem, in order. The whole set is checked before
      # the first upload: a refusal after one gem went live would leave a
      # release half-published with no way back.
      #
      # @param shipments [Array<Lifecycle::Shipment>] each archive a `.gem`
      # @param channel [Lifecycle::Channel] for the messages
      # @param track [Lifecycle::Track] must be live
      # @param scratch [Pathname] unused: nothing is materialised
      # @return [Lifecycle::Receipt] the gems pushed, by file name
      # @raise [TestingTrackUnsupportedError]
      # @raise [PublishWorkflowMissingError]
      # @raise [NotAGemError]
      # @raise [PushFailedError] at the first gem rubygems.org refuses
      # @raise [Credentials::MissingCredentialError] on a non-interactive miss of the API key
      # @raise [Lifecycle::Shell::SpawnError]
      sig do
        override.params(
          shipments: T::Array[Lifecycle::Shipment], channel: Lifecycle::Channel, track: Lifecycle::Track, scratch: Pathname,
        ).returns(Lifecycle::Receipt)
      end
      def publish(shipments, channel:, track:, scratch:)
        _ = scratch
        refuse_testing!(track, channel)
        assert_workflow_installed!(channel)
        shipments.each { |shipment| assert_gem!(shipment, channel) }
        env = { API_KEY_ENV_VAR => api_key }
        shipments.each { |shipment| push(shipment, env:) }
        Lifecycle::Receipt.new(summary: "pushed to #{HOST}: #{shipments.map { |shipment| shipment.archive.basename }.join(", ")}")
      end

      # Derived: rubygems.org has versions and no pointer.
      sig { override.returns(Lifecycle::HeadStrategy) }
      def head_strategy
        Lifecycle::HeadStrategy::Derived
      end

      # A gem: `gem push` takes nothing else.
      sig { override.returns(T.nilable(T::Array[Lifecycle::ArtifactKind])) }
      def takes
        [Lifecycle::ArtifactKind::Gem]
      end

      # The declaration as `dev help` renders it.
      sig { returns(String) }
      def to_s
        "gem push"
      end

      private

      # @param track [Lifecycle::Track]
      # @param channel [Lifecycle::Channel]
      # @raise [TestingTrackUnsupportedError]
      sig { params(track: Lifecycle::Track, channel: Lifecycle::Channel).void }
      def refuse_testing!(track, channel)
        return if track.live?

        raise TestingTrackUnsupportedError,
          "channel '#{channel}' ships to rubygems.org, which has no testing track: a pushed version is live and can " \
            "never be reused — cut a release and deploy that (`dev release <version>`, then " \
            "`dev deploy #{channel} --release <version>`)"
      end

      # @param channel [Lifecycle::Channel]
      # @raise [PublishWorkflowMissingError]
      sig { params(channel: Lifecycle::Channel).void }
      def assert_workflow_installed!(channel)
        return if @workflow.installed?

        raise PublishWorkflowMissingError,
          "#{@project_root} has no #{@workflow.project_path}: `deploy #{channel}` publishes a release from the project's " \
            "copy of dev's publish workflow, which runs it under rubygems.org trusted publishing — copy it in and commit " \
            "it (#{@workflow.copy_instruction})"
      end

      # @param shipment [Lifecycle::Shipment]
      # @param channel [Lifecycle::Channel]
      # @raise [NotAGemError]
      sig { params(shipment: Lifecycle::Shipment, channel: Lifecycle::Channel).void }
      def assert_gem!(shipment, channel)
        return if shipment.archive.extname == EXTENSION

        raise NotAGemError,
          "channel '#{channel}' uploads gems, and #{shipment.name}'s archive is #{shipment.archive.basename} — give its " \
            "target a packager that produces a .gem (`packager: as-is` over a `builder:` running `gem build`)"
      end

      # @param shipment [Lifecycle::Shipment]
      # @param env [Hash{String => String}] the API key, as `gem` reads it
      # @raise [PushFailedError]
      # @raise [Lifecycle::Shell::SpawnError]
      sig { params(shipment: Lifecycle::Shipment, env: T::Hash[String, String]).void }
      def push(shipment, env:)
        status = @shell.run(["gem", "push", "--host", HOST, shipment.archive.to_s], chdir: @project_root, env:)
        return if status.success?

        raise PushFailedError, "gem push #{shipment.archive.basename} (#{shipment}) #{Lifecycle::Shell.describe(status)}"
      end

      # The API key through the provider's chain: the environment, the
      # stored credential, a prompt when interactive.
      #
      # @return [String]
      # @raise [Credentials::MissingCredentialError]
      sig { returns(String) }
      def api_key
        @credentials.resolve(
          namespace: CREDENTIAL_NAMESPACE, key: CREDENTIAL_KEY, env_var: API_KEY_ENV_VAR,
          prompt_label: "rubygems.org API key with push scope", create_url: API_KEY_URL,
        )
      end
    end
  end
end
