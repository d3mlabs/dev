# typed: strict
# frozen_string_literal: true

require "set"
require "sorbet-runtime"
require_relative "admission"
require_relative "dependency"
require_relative "environment"
require_relative "package_id"
require_relative "placement"
require_relative "published_pin"

module Dev
  module Deps
    # One pin's entry in `deps.lock`, written and read: the only place the
    # lock's spelling of a pin appears. The pin's own values — its
    # `Placement`, its `Admission`s, the `Environment`s holding it — know
    # nothing of it.
    #
    # An entry is the pin's slots (`group`; `version`, `hash` and `source`
    # where the pin has them), then the integration's facts as the pin's
    # metadata holds them, then where it is held (`env`; `environments`
    # as `host` and `image` lists), then why the lock holds it
    # (`needed_by`, `admitted_by`). Each line only where the pin has
    # something to say, so a lock of universal rows no row admits reads as
    # it did before any of this was recorded.
    #
    # A carried pin crosses a release boundary with the lines beyond its
    # slots (#lines) as the published pin's metadata, and is read back as
    # the pin the lock held (#carried).
    class LockEntry
      extend T::Sig

      GROUP = "group"
      VERSION = "version"
      HASH = "hash"
      SOURCE = "source"
      ENV = "env"
      ENVIRONMENTS = "environments"
      HOST = "host"
      IMAGE = "image"
      NEEDED_BY = "needed_by"
      ADMITTED_BY = "admitted_by"

      # The lines with a slot of their own; everything else in an entry is
      # the integration's, its placement or its admissions.
      SLOTS = T.let([GROUP, VERSION, HASH, SOURCE].freeze, T::Array[String])

      # The lines that are not the integration's facts.
      OWN = T.let([*SLOTS, ENV, ENVIRONMENTS, NEEDED_BY, ADMITTED_BY].freeze, T::Array[String])

      # @param pin [Dependency]
      # @return [Hash{String => Object}] the entry's value hash, in lock order
      sig { params(pin: Dependency).returns(T::Hash[String, T.untyped]) }
      def write(pin)
        entry = T.let({ GROUP => pin.group.to_s }, T::Hash[String, T.untyped])
        entry[VERSION] = pin.version if pin.version
        entry[HASH] = pin.hash if pin.hash
        entry[SOURCE] = pin.source if pin.source
        entry.merge(lines(pin))
      end

      # @param name [String] the entry's key in its section
      # @param integration [Symbol] the section's key
      # @param attrs [Hash{String => Object}] the entry's value hash
      # @return [Dependency]
      # @raise [PackageId::MalformedIdError] for an `admitted_by` line that is not `<integration>:<name>`
      sig { params(name: String, integration: Symbol, attrs: T::Hash[String, T.untyped]).returns(Dependency) }
      def read(name:, integration:, attrs:)
        Dependency.new(
          name:,
          integration:,
          placement: placement(attrs.fetch(GROUP).to_s.to_sym, attrs),
          version: attrs[VERSION],
          hash: attrs[HASH],
          source: attrs[SOURCE],
          metadata: attrs.reject { |key, _| OWN.include?(key) },
          admissions: admissions(attrs),
        )
      end

      # The entry beyond its slots: the integration's facts, then the
      # placement, then the admissions.
      #
      # @param pin [Dependency]
      # @return [Hash{String => Object}]
      sig { params(pin: Dependency).returns(T::Hash[String, T.untyped]) }
      def lines(pin)
        pin.metadata.transform_keys(&:to_s).merge(placement_lines(pin.placement)).merge(admission_lines(pin.admissions))
      end

      # A published pin carrying its lines, read back as the pin the lock
      # held under +group+.
      #
      # @param group [Symbol] the group it is carried under
      # @param pin [PublishedPin]
      # @return [Dependency]
      sig { params(group: Symbol, pin: PublishedPin).returns(Dependency) }
      def carried(group:, pin:)
        attrs = { GROUP => group.to_s, VERSION => pin.version, HASH => pin.digest, SOURCE => pin.source }.compact
        read(name: pin.address.name, integration: pin.address.integration, attrs: attrs.merge(pin.metadata || {}))
      end

      # The environments an entry's lines hold a pin in.
      #
      # @param lines [Hash{String => Object}] an entry's value hash, or a carried pin's metadata
      # @return [Set<Environment>, nil] nil for a universal pin
      sig { params(lines: T::Hash[String, T.untyped]).returns(T.nilable(T::Set[Environment])) }
      def environments(lines)
        block = lines[ENVIRONMENTS]
        return nil unless block.is_a?(Hash)

        hosts = Array(block[HOST]).map { |os| Environment::Host.new(os: os.to_s.to_sym) }
        images = Array(block[IMAGE]).map { |name| Environment::Image.new(name: name.to_s) }
        Set.new(hosts + images)
      end

      private

      # @param group [Symbol]
      # @param attrs [Hash{String => Object}]
      # @return [Placement]
      sig { params(group: Symbol, attrs: T::Hash[String, T.untyped]).returns(Placement) }
      def placement(group, attrs)
        Placement.new(group:, environments: environments(attrs), env: attrs[ENV]&.to_s)
      end

      # @param attrs [Hash{String => Object}]
      # @return [Array<Admission>] the needs, then the edges, as written
      sig { params(attrs: T::Hash[String, T.untyped]).returns(T::Array[Admission]) }
      def admissions(attrs)
        needs = Array(attrs[NEEDED_BY]).map { |integration| Admission::ByNeed.new(integration: integration.to_s.to_sym) }
        edges = Array(attrs[ADMITTED_BY]).map { |text| Admission::ByEdge.new(admitter: PackageId.parse(text.to_s)) }
        needs + edges
      end

      # @param placement [Placement]
      # @return [Hash{String => Object}] `env` where the pin has one, then `environments` where it is held
      sig { params(placement: Placement).returns(T::Hash[String, T.untyped]) }
      def placement_lines(placement)
        lines = T.let({}, T::Hash[String, T.untyped])
        env = placement.env
        lines[ENV] = env if env
        held = placement.environments
        lines[ENVIRONMENTS] = environment_lines(held) if held
        lines
      end

      # @param environments [Set<Environment>]
      # @return [Hash{String => Array<String>}] the host OSes and the image names, each sorted, each key only when non-empty
      sig { params(environments: T::Set[Environment]).returns(T::Hash[String, T::Array[String]]) }
      def environment_lines(environments)
        hosts = T.let([], T::Array[String])
        images = T.let([], T::Array[String])
        environments.each do |environment|
          case environment
          when Environment::Host then hosts << environment.os.to_s
          when Environment::Image then images << environment.name
          else T.absurd(environment)
          end
        end
        lines = T.let({}, T::Hash[String, T::Array[String]])
        lines[HOST] = hosts.sort unless hosts.empty?
        lines[IMAGE] = images.sort unless images.empty?
        lines
      end

      # @param admissions [Array<Admission>]
      # @return [Hash{String => Array<String>}] the needs' integrations, then the admitters, each sorted, each key only when non-empty
      sig { params(admissions: T::Array[Admission]).returns(T::Hash[String, T::Array[String]]) }
      def admission_lines(admissions)
        needs = T.let([], T::Array[String])
        edges = T.let([], T::Array[String])
        admissions.each do |admission|
          case admission
          when Admission::ByNeed then needs << admission.integration.to_s
          when Admission::ByEdge then edges << admission.admitter.to_s
          else T.absurd(admission)
          end
        end
        lines = T.let({}, T::Hash[String, T::Array[String]])
        lines[NEEDED_BY] = needs.uniq.sort unless needs.empty?
        lines[ADMITTED_BY] = edges.uniq.sort unless edges.empty?
        lines
      end
    end
  end
end
