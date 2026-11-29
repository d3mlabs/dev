# typed: strict
# frozen_string_literal: true

require "dev/platform"
require_relative "../value_equality"

module Dev
  module Deps
    # The `assets:` of a gh declaration: which of a release's assets the
    # dependency materializes. A glob over the release's asset names — and,
    # for a release that ships one archive per platform, a glob carrying
    # `{os}` and `{arch}`, filled at install from the installing host's
    # platform in Dev::Platform's spelling (`darwin`/`linux`/`windows`,
    # `x86_64`/`arm64`), through a per-value alias map for an upstream that
    # spells them its own way (`macos`, `x64`). Two placeholders and their
    # aliases are the whole language: an upstream whose naming needs a
    # conditional declares the asset name literally.
    #
    # A pattern without a placeholder is the glob it always was. One with a
    # placeholder is **platform-keyed**: the asset it selects is this
    # host's, and the tree is placed under the host's platform in the store
    # (TreeKey#platform), so a Mac and the container it mounts the data
    # root into each hold their own.
    class AssetPattern
      extend T::Sig
      include ValueEquality::Derived

      # A `{…}` in the glob naming neither of the two facts the host has.
      class UnknownPlaceholderError < ArgumentError; end

      # An alias map for a placeholder the glob does not use.
      class AliasWithoutPlaceholderError < ArgumentError; end

      # An alias map keyed on a spelling Dev::Platform never produces: the
      # key is dev's spelling, the value the upstream's.
      class UnknownPlatformSpellingError < ArgumentError; end

      PLACEHOLDER = /\{([^{}]*)\}/
      OS = "os"
      ARCH = "arch"
      PLACEHOLDERS = T.let([OS, ARCH].freeze, T::Array[String])

      # The pin's keys: the glob as every gh pin has carried it, and the
      # alias maps only when the declaration gave them — a pin without
      # placeholders round-trips unchanged.
      PATTERN_KEY = "asset_pattern"
      OS_KEY = "asset_os"
      ARCH_KEY = "asset_arch"

      # @return [String] the glob, placeholders as written
      sig { returns(String) }
      attr_reader :glob

      # @return [Hash{String => String}] dev's OS spelling → the upstream's
      sig { returns(T::Hash[String, String]) }
      attr_reader :os

      # @return [Hash{String => String}] dev's arch spelling → the upstream's
      sig { returns(T::Hash[String, String]) }
      attr_reader :arch

      class << self
        extend T::Sig

        # The pattern a gh pin carries, or nil for a pin materialized from
        # source (no `asset_pattern`).
        #
        # @param metadata [Hash] the pin's metadata, as the lock reads it
        # @return [AssetPattern, nil]
        sig { params(metadata: T::Hash[String, T.untyped]).returns(T.nilable(AssetPattern)) }
        def from_lock(metadata)
          glob = metadata[PATTERN_KEY]
          return nil if glob.nil?

          new(glob: glob.to_s, os: metadata[OS_KEY] || {}, arch: metadata[ARCH_KEY] || {})
        end
      end

      # @param glob [String] a glob over asset names, `{os}` / `{arch}` allowed
      # @param os [Hash{String, Symbol => String}] dev's OS spelling → the upstream's
      # @param arch [Hash{String, Symbol => String}] dev's arch spelling → the upstream's
      # @raise [UnknownPlaceholderError] for a `{…}` other than the two
      # @raise [AliasWithoutPlaceholderError] for an alias map whose placeholder the glob lacks
      # @raise [UnknownPlatformSpellingError] for an alias keyed on a spelling that is not dev's
      sig do
        params(
          glob: String,
          os: T::Hash[T.any(String, Symbol), T.any(String, Symbol)],
          arch: T::Hash[T.any(String, Symbol), T.any(String, Symbol)],
        ).void
      end
      def initialize(glob:, os: {}, arch: {})
        @glob = glob
        @os = T.let(os.to_h { |key, value| [key.to_s, value.to_s] }, T::Hash[String, String])
        @arch = T.let(arch.to_h { |key, value| [key.to_s, value.to_s] }, T::Hash[String, String])
        validate_placeholders!
        validate_aliases!(OS, @os, Platform::OSES)
        validate_aliases!(ARCH, @arch, Platform::ARCH_NAMES)
        freeze
      end

      # Whether the glob names the host's platform — and so selects a
      # different asset, and a different tree, per platform.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def platform_keyed?
        placeholders.any?
      end

      # The glob for one platform: each placeholder replaced by that
      # platform's spelling, through the alias map where the declaration
      # gave one. A pattern without placeholders is returned as written.
      #
      # @param platform [String] a Dev::Platform key, e.g. "linux-x86_64"
      # @return [String] the glob `gh release download --pattern` takes
      sig { params(platform: String).returns(String) }
      def expand(platform:)
        host_os, host_arch = Platform.parts(platform)
        glob.gsub(PLACEHOLDER) do
          Regexp.last_match(1) == OS ? @os.fetch(host_os, host_os) : @arch.fetch(host_arch, host_arch)
        end
      end

      # The pin's keys for this pattern.
      #
      # @return [Hash{String => Object}]
      sig { returns(T::Hash[String, T.untyped]) }
      def to_lock
        lock = T.let({ PATTERN_KEY => glob }, T::Hash[String, T.untyped])
        lock[OS_KEY] = @os unless @os.empty?
        lock[ARCH_KEY] = @arch unless @arch.empty?
        lock
      end

      # @return [String] the glob as written
      sig { returns(String) }
      def to_s
        glob
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [glob, os, arch]
      end

      private

      # @return [Array<String>] the placeholder names the glob uses, each once
      sig { returns(T::Array[String]) }
      def placeholders
        glob.scan(PLACEHOLDER).flatten.uniq
      end

      # @raise [UnknownPlaceholderError]
      sig { void }
      def validate_placeholders!
        unknown = placeholders - PLACEHOLDERS
        return if unknown.empty?

        raise UnknownPlaceholderError,
          "assets: #{glob.inspect} names #{unknown.map { |name| "{#{name}}" }.join(", ")} — the installing host " \
            "has two facts to fill in, {os} and {arch}"
      end

      # @param placeholder [String] OS or ARCH
      # @param aliases [Hash{String => String}] the map for it
      # @param spellings [Array<String>] the keys Dev::Platform can answer with
      # @raise [AliasWithoutPlaceholderError]
      # @raise [UnknownPlatformSpellingError]
      sig { params(placeholder: String, aliases: T::Hash[String, String], spellings: T::Array[String]).void }
      def validate_aliases!(placeholder, aliases, spellings)
        return if aliases.empty?

        unless placeholders.include?(placeholder)
          raise AliasWithoutPlaceholderError,
            "#{placeholder}: spells {#{placeholder}} for an upstream, and assets: #{glob.inspect} has no {#{placeholder}}"
        end

        unknown = aliases.keys - spellings
        return if unknown.empty?

        raise UnknownPlatformSpellingError,
          "#{placeholder}: is keyed on #{unknown.map(&:inspect).join(", ")} — the key is dev's spelling " \
            "(#{spellings.join(", ")}), the value the upstream's"
      end
    end
  end
end
