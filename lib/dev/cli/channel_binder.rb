# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"

module Dev
  module Cli
    # The composition root's step between parsing dev.yml and building
    # `deploy`: the project's channels are the ones it **declares** under
    # `deploy:`, each bound to the publisher the lock contributes under its
    # name — the one place a project declaration meets a lifecycle builtin:
    #
    # - a declared channel with `run:` is a script channel; on a name the
    #   lock also contributes it **replaces** that publisher (the `run:` is
    #   the protocol; dev's stage still selects, checks and records);
    # - a declared channel without `run:` **configures** the lock's
    #   publisher of its name — its `targets:` is the accept set, the
    #   protocol is the integration's — and when the lock contributes none
    #   it binds with a **Fault** saying why — this dev ships no such
    #   publisher, or the lock pins no type reaching it — and what to do
    #   (#faults): it lists, and `deploy <channel>` refuses with the
    #   fault; nothing else does
    #   (a manifest ahead of the installed dev must not take
    #   `dev deps install` down with it); one whose publisher **takes**
    #   another kind of artifact than an accepted target **packages**
    #   (Publisher#takes against PackagerSpec#produces, both known at load)
    #   binds with a Fault the same way, so a channel over the wrong
    #   packager is refused before anything builds;
    # - a publisher the lock contributes that the project does not declare
    #   is **no channel** (dev#552): the lock says what a project *could*
    #   publish through, only the project says what it publishes. The offer
    #   is listed (#offered) — a footer on `deploy`'s usage, and the
    #   refusal `deploy <offered>` gives with the declaration it would need.
    #
    # This is the "third merge case" of CommandRepository#merge, applied to
    # channels rather than command nodes: the loader lifts `deploy`'s
    # children out of the command tree (ChannelParser), so no `deploy`
    # child ever lands on a builtin slot — the binding happens here, before
    # the tree exists, as every lock-referencing name in dev.yml is bound
    # at load (PlacementBinder for `environment:`).
    #
    # The contributed publishers are fixed for a checkout and
    # constructor-owned; the declared channels are per call.
    class ChannelBinder
      extend T::Sig

      # Why a declared channel has no protocol, and what to do.
      # `summary` is the cause alone, for `dev help deploy`'s Protocol line;
      # `message` is the refusal `deploy <channel>` raises, cause and fixes.
      class Fault < T::Struct
        const :summary, String
        const :message, String
      end

      # @param publishers [Hash{String => Lifecycle::Publisher}] the publishers
      #   the lock contributes, by channel name (ProjectPublishers#contributed)
      # @param reach [Hash{String => Array<Symbol>}] every channel this dev
      #   could contribute, with the types whose pin reaches it
      #   (ProjectPublishers#reach) — tells a publisher this dev lacks from
      #   one the lock does not pin
      sig { params(publishers: T::Hash[String, Lifecycle::Publisher], reach: T::Hash[String, T::Array[Symbol]]).void }
      def initialize(publishers:, reach:)
        @publishers = publishers
        @reach = reach
      end

      # The project's channels: the declared ones as declared, a
      # protocol-less one included (see #faults). Nothing is added.
      #
      # @param declared [Hash{String => Lifecycle::Channel}] the manifest's
      #   channels, in declaration order
      # @return [Hash{String => Lifecycle::Channel}]
      sig { params(declared: T::Hash[String, Lifecycle::Channel]).returns(T::Hash[String, Lifecycle::Channel]) }
      def bind(declared)
        declared
      end

      # The publishers the lock contributes that the project does not
      # declare, in registry order: what `deploy` could ship through once
      # declared.
      #
      # @param declared [Hash{String => Lifecycle::Channel}] the manifest's channels
      # @return [Array<String>] channel names
      sig { params(declared: T::Hash[String, Lifecycle::Channel]).returns(T::Array[String]) }
      def offered(declared)
        @publishers.keys.reject { |name| declared.key?(name) }
      end

      # The declared channels that cannot ship, each with its Fault. One
      # without a protocol: it declares no `run:` and the lock contributes
      # no publisher of its name — because this dev ships none (a release
      # ahead of the installed dev: `dev up` once one does), or because
      # deps.lock pins no type that reaches it (depend on one, `dev deps
      # update`). One with a protocol whose publisher takes other kinds
      # than an accepted target's packager produces, when the packager
      # says (a script's and a bare `as-is`'s output is unknown until it
      # runs; the publisher checks the file then).
      #
      # @param declared [Hash{String => Lifecycle::Channel}] the manifest's channels
      # @return [Hash{String => Fault}] channel name => fault
      sig { params(declared: T::Hash[String, Lifecycle::Channel]).returns(T::Hash[String, Fault]) }
      def faults(declared)
        declared.filter_map do |name, channel|
          spec = channel.publisher
          next unless spec.is_a?(Lifecycle::PublisherSpec::Integration)

          publisher = @publishers[spec.name]
          fault = publisher ? contract_fault(channel, publisher) : protocol_fault(channel, spec)
          [name, fault] if fault
        end.to_h
      end

      private

      # @param channel [Lifecycle::Channel] a declared channel with the lock's publisher
      # @param publisher [Lifecycle::Publisher] that publisher
      # @return [Fault, nil] the first accepted target packaging a kind the publisher does not take
      sig { params(channel: Lifecycle::Channel, publisher: Lifecycle::Publisher).returns(T.nilable(Fault)) }
      def contract_fault(channel, publisher)
        takes = publisher.takes
        return nil if takes.nil?

        channel.accepts.each do |pattern|
          declaration = pattern.declaration
          produced = declaration.packager.produces
          next if produced.nil? || takes.include?(produced)

          # Spelled out before joining: T::Enum refuses implicit conversion.
          taken = takes.map(&:to_s)
          return Fault.new(
            summary: "#{declaration} packages #{produced.with_article}, #{channel} takes #{takes.map(&:serialize).join(" or ")}",
            message: "channel 'deploy #{channel}' takes #{taken.join(" or ")}; " \
                     "its target #{declaration} packages #{produced.with_article} (`packager: #{declaration.packager}`) — #{contract_fix(takes)}",
          )
        end
        nil
      end

      # What to declare on the target so it packages what the channel takes.
      #
      # @param takes [Array<Lifecycle::ArtifactKind>] what the publisher takes
      # @return [String] the built-in packager writing the first kind, if dev has one, and the `as-is` form
      sig { params(takes: T::Array[Lifecycle::ArtifactKind]).returns(String) }
      def contract_fix(takes)
        kind = T.must(takes.first)
        builtin = kind.built_in_packager
        as_is = "`packager: { as-is: { kind: #{kind.serialize} } }` when the build already writes #{kind.with_article}"
        builtin ? "declare `packager: #{builtin}` on the target, or #{as_is}" : "declare #{as_is}"
      end

      # @param channel [Lifecycle::Channel] a declared channel without a protocol
      # @param spec [Lifecycle::PublisherSpec::Integration] the publisher it names
      # @return [Fault] the cause, and the refusal naming it with both fixes
      sig { params(channel: Lifecycle::Channel, spec: Lifecycle::PublisherSpec::Integration).returns(Fault) }
      def protocol_fault(channel, spec)
        types = @reach[spec.name]
        summary, fix =
          if types.nil?
            ["this dev ships no `#{spec.name}` publisher", "`dev up` once a release ships it"]
          else
            pins = types.size == 1 ? "no `#{spec.name}`" : "none of #{types.map { |type| "`#{type}`" }.join(", ")}"
            ["deps.lock pins #{pins}", "depend on one in dependencies.rb and `dev deps update`"]
          end
        Fault.new(
          summary:,
          message: "channel 'deploy #{channel}' has no protocol: it declares no `run:` and #{summary} — #{fix}, " \
                   "or declare `run:` (a script shipping `$DEV_ARTIFACT`)",
        )
      end
    end
  end
end
