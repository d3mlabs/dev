# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require "dev/cli/channel_binder"
require "dev/cli/command"
require "dev/cli/deploy_selector"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/lifecycle"
require "dev/cli/placement"

module Dev
  module Cli
    module Builtins
      # `dev deploy <channel> [--release V] [--allow-stale] [--dry-run]`:
      # ship the channel to its destination. One instance per channel,
      # each a child of `deploy` (DeployAllCommand), so a channel is a
      # subcommand with its own help, flags and completion. A deploy is the
      # channel, whole: its `targets:` is the shape of one shipment,
      # decided in dev.yml, and the verb takes no target. `deploy` never
      # builds: what ships is selected (DeploySelector — one archive per
      # accepted target) from the store — refused when missing, or stale
      # without `--allow-stale` — or, under `--release <version>`, from the
      # release of that version on the forge: its archives downloaded and
      # verified against `release.json`, refused when the release carries
      # none of an accepted target.
      #
      # The stage: `before` resolves where the protocol runs (the channel's
      # `run:` environment under the host rule, the runner `--runner`
      # names, or the container `--container` forces; the host for an
      # integration's publisher) and hands that
      # dispatch the invocation a remote host would run — the channel and
      # the selection flags as given, so the host selects
      # from *its* store, or downloads the release itself (deploy never
      # fetches an artifact across the dispatch) — and, for a seam that runs
      # here, the env: the tree read once (what staleness is read against),
      # the argv consumed into the selection — which carries the track: the
      # **testing** one for the store's working artifacts, the **live** one
      # for a release's archives — and the publisher (Ports: the `run:` as a
      # ScriptPublisher, or the one the lock contributed); the seam is the
      # publisher over the selected shipments, on that track, with the
      # channel's scratch in the store — or, under `--dry-run`, the
      # publisher's preview of its destination (what it holds and what
      # would move), reported and nothing shipped; `after`
      # records the deploy as a GitHub Deployment: the channel as its
      # environment, the shipments' ref — the
      # artifacts' commit, or the release's tag — as its ref, the builds and
      # the track in its payload, the publisher's receipt in its `success`
      # status. A seam that raises is recorded too, as a `failure` carrying
      # the error — best-effort, since the protocol's own error is the one
      # the operator must see — before the error bubbles. The receipt
      # crosses from the seam to `after` through the env: the template's one
      # channel between the stages.
      #
      # The UI is the lifecycle verbs' shared one: a frame naming
      # the channel and the track that lists what ships, a step around the
      # publisher (it has the terminal), a spin for the record, and an
      # epilogue — the deployment and its page, the receipt, the receipt's
      # hint.
      class DeployCommand < LifecycleCommand
        extend T::Sig

        NAME = "deploy"
        DRY_RUN_FLAG = "--dry-run"

        # The flags a remote host receives again: the selection's and the
        # dry run — never the dispatch's.
        SELECTION_FLAGS = T.let(
          (DeploySelector::FLAGS + [Cli::Flag.new(DRY_RUN_FLAG, desc: "select and report, ship nothing, record nothing")]).freeze,
          T::Array[Cli::Flag],
        )

        # The channel's protocol has no placement bound: the lock could not
        # be read at load (the root said so and kept the tree so the re-lock
        # stays reachable).
        class UnboundChannelError < RuntimeError; end

        # `after` ran before the seam handed back a receipt — a wiring bug.
        class NoReceiptError < StandardError; end

        # The archives shipped, but the ledger refused the record (a ref the
        # forge does not have, a token without `deployments: write`, an
        # artifact packaged outside a checkout). The deploy happened; the
        # message says so and carries the ledger's reason.
        class NotRecordedError < RuntimeError; end

        # What `before` resolves; the seam fills `receipt` for `after`.
        class DeployEnv
          extend T::Sig

          sig { returns(Lifecycle::Channel) }
          attr_reader :channel

          sig { returns(DeploySelector::Selection) }
          attr_reader :selection

          sig { returns(Lifecycle::Publisher) }
          attr_reader :publisher

          # @return [Pathname] the channel's scratch directory in the store
          sig { returns(Pathname) }
          attr_reader :scratch

          sig { returns(T::Boolean) }
          attr_reader :dry_run

          # @return [Lifecycle::Receipt, nil] what the publisher said
          sig { returns(T.nilable(Lifecycle::Receipt)) }
          attr_accessor :receipt

          sig do
            params(
              channel: Lifecycle::Channel,
              selection: DeploySelector::Selection,
              publisher: Lifecycle::Publisher,
              scratch: Pathname,
              dry_run: T::Boolean,
            ).void
          end
          def initialize(channel:, selection:, publisher:, scratch:, dry_run:)
            @channel = channel
            @selection = selection
            @publisher = publisher
            @scratch = scratch
            @dry_run = dry_run
            @receipt = T.let(nil, T.nilable(Lifecycle::Receipt))
          end

          # @return [Lifecycle::Receipt]
          # @raise [NoReceiptError]
          sig { returns(Lifecycle::Receipt) }
          def receipt!
            @receipt || raise(NoReceiptError, "deploy #{@channel}: `after` ran before the seam handed back a receipt")
          end
        end

        Env = type_member { { fixed: DeployEnv } }

        # @param channel [Lifecycle::Channel] the destination this command ships to
        # @param selector [DeploySelector] argv → the artifacts
        # @param ports [Lifecycle::Ports] the channel's protocol, resolved when the verb runs
        # @param store [Lifecycle::Store] where the channel's scratch is
        # @param resolver [DispatchResolver] where the protocol runs
        # @param placement [Placement, nil] the protocol's bound environment;
        #   nil when the lock could not place it at load
        # @param deployments [Lifecycle::GithubDeployments] the ledger each deploy is recorded in
        # @param err [IO, StringIO] where a failure record that itself failed is reported
        # @param fault [ChannelBinder::Fault, nil] why the channel cannot
        #   ship — a declared channel with no protocol (ChannelBinder#faults):
        #   its summary joins the Protocol detail, its message is the
        #   refusal `deploy <channel>` raises
        sig do
          params(
            channel: Lifecycle::Channel,
            selector: DeploySelector,
            ports: Lifecycle::Ports,
            store: Lifecycle::Store,
            resolver: DispatchResolver,
            placement: T.nilable(Placement),
            deployments: Lifecycle::GithubDeployments,
            err: T.any(IO, StringIO),
            fault: T.nilable(ChannelBinder::Fault),
          ).void
        end
        def initialize(channel:, selector:, ports:, store:, resolver:, placement:, deployments:, err: $stderr, fault: nil)
          super()
          @channel = channel
          @selector = selector
          @ports = ports
          @store = store
          @resolver = resolver
          @placement = placement
          @fault = fault
          @deployments = deployments
          @err = err
        end

        sig { override.returns(String) }
        def desc
          @channel.desc
        end


        # The selection's flags, the publisher's own (each setting one of
        # its options for this deploy — none for most destinations), and
        # the dispatch's.
        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          SELECTION_FLAGS + publisher_flags.keys + DispatchResolver::FLAGS
        end

        sig { override.returns(T.nilable(Placement)) }
        attr_reader :placement

        # The accept set, expanded, where the protocol comes from and how
        # the destination keeps its head — what `dev help deploy` says of
        # each channel. A faulted channel has no publisher to ask for a
        # head, so its line is the fault's.
        sig { override.returns(T::Array[String]) }
        def details
          protocol = ["Protocol: #{@channel.publisher}", @fault&.summary].compact.join(" — ")
          head = @fault.nil? ? ["Head: #{@ports.publisher_for(@channel).head_strategy}"] : []
          ["Accepts: #{@channel.targets.map(&:name).join(", ")}", protocol, *head]
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).returns(Dispatch::Outcome[DeployEnv]) }
        def before(args:, context:)
          dispatch = @resolver.resolve(
            placement!, subject: "#{NAME} #{@channel}",
            runner: args.value(DispatchResolver::RUNNER_FLAG), container: args.flag?(DispatchResolver::CONTAINER_FLAG),
          )
          forwarded = publisher_flags
          invocation = Lifecycle::VerbInvocation.new(words: [NAME, @channel.name, *args.spelling(SELECTION_FLAGS + forwarded.keys)])
          dispatch.dispatch(invocation) do
            state = Lifecycle::GitState.read(context.project!.root)
            DeployEnv.new(
              channel: @channel.with_options(given_options(args, forwarded)),
              selection: @selector.select(args, state:),
              publisher: @ports.publisher_for(@channel),
              scratch: @store.scratch(@channel),
              dry_run: args.flag?(DRY_RUN_FLAG),
            )
          end
        end

        sig { override.params(env: DeployEnv, context: ExecutionContext).void }
        def seam(env, context:)
          ui = context.ui
          ui.frame("Deploying #{env.channel} (#{source(env.selection)})#{" — dry run" if env.dry_run}") do
            env.selection.shipments.each { |shipment| ui.note("  #{shipment_line(env, shipment)}") }
            if env.dry_run
              # What the publisher reads of its destination (a pointed
              # channel's heads and the candidate); nothing for most.
              env.publisher.preview(env.selection.shipments, channel: env.channel, track: env.selection.track).each { |line| ui.note("  #{line}") }
              next
            end

            # The publisher has the terminal — a `run:` script's lines, `gem
            # push`'s OTP prompt — so a step, never a spin.
            ui.step("Shipping via #{env.channel.publisher}") do
              env.receipt = env.publisher.publish(env.selection.shipments, channel: env.channel, track: env.selection.track, scratch: env.scratch)
            end
          end
        rescue StandardError => e
          # A dry run records nothing, its refusals included.
          record_failure(env, e) unless env.dry_run
          raise
        end

        sig { override.params(env: DeployEnv, context: ExecutionContext).void }
        def after(env, context:)
          ui = context.ui
          if env.dry_run
            ui.note("Nothing shipped, nothing recorded (#{DRY_RUN_FLAG})")
            return
          end

          receipt = env.receipt!
          deployments = ui.spin("Recording as GitHub Deployment") do
            records(env, state: Lifecycle::DeploymentState::Success, description: receipt.summary, facts: receipt.facts)
              .map { |record| @deployments.record(record) }
          end
          report(env, deployments, receipt, ui:)
        rescue Lifecycle::GithubDeployments::Error, Lifecycle::DeploymentRecord::UnknownRefError => e
          raise NotRecordedError, "deployed to #{env.channel}, but the deploy was not recorded: #{e.message}"
        end

        private

        # @return [Placement]
        # @raise [UnboundChannelError] the channel's fault when it has one,
        #   else the lock could not place it
        sig { returns(Placement) }
        def placement!
          return @placement if @placement

          raise UnboundChannelError, @fault.message if @fault

          raise UnboundChannelError,
            "`deploy #{@channel}` has no environment bound: the lock could not place it at load — re-lock it (dev deps update) and retry"
        end

        # Where the shipments come from, for the frame's title: the store's
        # testing track, or the live track of a release.
        #
        # @param selection [DeploySelector::Selection]
        # @return [String]
        sig { params(selection: DeploySelector::Selection).returns(String) }
        def source(selection)
          release = selection.shipments.map(&:provenance).grep(Lifecycle::Provenance::Release).first
          release ? "#{selection.track} track, release #{release.tag}" : "#{selection.track} track"
        end

        # @param env [DeployEnv]
        # @param shipment [Lifecycle::Shipment]
        # @return [String] the shipment, its archive, and the staleness it ships under
        sig { params(env: DeployEnv, shipment: Lifecycle::Shipment).returns(String) }
        def shipment_line(env, shipment)
          line = "#{shipment}: #{shipment.archive}"
          line += " — stale, shipped under #{DeploySelector::ALLOW_STALE_FLAG}" if env.selection.stale.include?(shipment)
          line
        end

        # The epilogue: the channel deployed, the records and their page,
        # the receipt, and the receipt's hint when the publisher left one.
        #
        # @param env [DeployEnv]
        # @param deployments [Array<Lifecycle::Deployment>] the records made, in ref order
        # @param receipt [Lifecycle::Receipt]
        # @param ui [Ui]
        # @return [void]
        sig { params(env: DeployEnv, deployments: T::Array[Lifecycle::Deployment], receipt: Lifecycle::Receipt, ui: Ui).void }
        def report(env, deployments, receipt, ui:)
          count = env.selection.shipments.size
          ids = deployments.map { |deployment| "##{deployment.id}" }.join(", ")
          ui.note(
            "{{v}} {{bold:#{env.channel} deployed!}} #{count} archive#{"s" unless count == 1} (#{env.selection.track} track), " \
              "GitHub Deployment#{"s" unless deployments.one?} #{ids} → #{T.must(deployments.first).url}",
          )
          ui.note("  #{receipt.summary}")
          hint = receipt.hint
          ui.note(hint) if hint
        end

        # The records this deploy makes, one per ref the shipments came from
        # (a commit each for the store's, the one tag for a release's).
        #
        # @param env [DeployEnv]
        # @param state [Lifecycle::DeploymentState]
        # @param description [String]
        # @param facts [Hash{String => Object}] the receipt's facts, when the seam handed back any
        # @return [Array<Lifecycle::DeploymentRecord>]
        # @raise [Lifecycle::DeploymentRecord::UnknownRefError]
        sig do
          params(env: DeployEnv, state: Lifecycle::DeploymentState, description: String, facts: Lifecycle::Receipt::Facts)
            .returns(T::Array[Lifecycle::DeploymentRecord])
        end
        def records(env, state:, description:, facts: {})
          Lifecycle::DeploymentRecord.of(env.selection.shipments, channel: env.channel.name, track: env.selection.track, state:, description:, facts:)
        end

        # Record a seam that raised as a failed deploy — with what the
        # publisher did land, when it raised an incomplete deploy carrying
        # its receipt. Best-effort: the protocol's error is what the
        # operator must see, so a ledger that cannot be written is reported
        # on stderr and never replaces it.
        #
        # @param env [DeployEnv]
        # @param error [StandardError] what the seam raised
        # @return [void]
        sig { params(env: DeployEnv, error: StandardError).void }
        def record_failure(env, error)
          facts = error.is_a?(Lifecycle::Publisher::IncompleteError) ? error.receipt.facts : {}
          records(env, state: Lifecycle::DeploymentState::Failure, description: error.message, facts:).each { |record| @deployments.record(record) }
        rescue Lifecycle::GithubDeployments::Error, Lifecycle::DeploymentRecord::UnknownRefError => e
          @err.puts "dev: the failed deploy #{env.channel} was not recorded: #{e.message}"
        end

        # The publisher's flags as the verb renders them, each to the option
        # it sets. None for a channel without a placement — faulted, or
        # unbound on an unreadable lock: it has no publisher to ask, and
        # the verb refuses before the flags would matter.
        #
        # @return [Hash{Cli::Flag => String}] flag → option
        sig { returns(T::Hash[Cli::Flag, String]) }
        def publisher_flags
          return {} if @fault || @placement.nil?

          @ports.publisher_for(@channel).flags.to_h do |flag|
            [Cli::Flag.new(flag.name, takes_value: true, desc: flag.desc), flag.option]
          end
        end

        # The options the publisher's flags set on this invocation: each
        # flag given, by the option it names, with its value as typed.
        #
        # @param args [Cli::ParsedArgs]
        # @param forwarded [Hash{Cli::Flag => String}] flag → option (#publisher_flags)
        # @return [Hash{String => String}]
        sig { params(args: Cli::ParsedArgs, forwarded: T::Hash[Cli::Flag, String]).returns(Lifecycle::Channel::Options) }
        def given_options(args, forwarded)
          forwarded.filter_map do |flag, option|
            value = args.value(flag.name)
            [option, value] if value
          end.to_h
        end
      end
    end
  end
end
