# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "value_equality"

module Dev
  # A project's `Gemfile.lock`, read for the one thing two of dev's layers
  # care about: the lines bundler writes about the project's **own gems**
  # — the specs under a `PATH` block whose `remote:` is inside the project
  # (`.` for a gem at the root, `gems/b` for a nested one; dev#941), whose
  # version mirrors `VERSION` when the gemspec reads it. Bundler records
  # that version twice: the spec line (`    dev (0.8.0)`, four spaces in
  # under `specs:`, its dependencies six) and, since bundler 2.6, a
  # `CHECKSUMS` entry (`  dev (0.8.0)`, two spaces in, no digest for a
  # path gem).
  #
  # `Lifecycle::ProjectVersion` moves both lines on a release bump, so the
  # lock is never left half-moved for the next `bundle` to
  # rewrite. `Deps::InstallStamp` digests the lock **without** them: a path
  # gem is pointed at, never installed from the lock, so its version is a
  # label and not an ingredient — counting it made every release bump nag
  # "run dev up" for nothing. A sibling checkout (`remote: ../x`) is any
  # other gem here.
  class GemfileLock
    extend T::Sig

    FILE_NAME = "Gemfile.lock"

    # The lock has no own gem at the version to move from: nothing of the
    # project's to move.
    class NoOwnGemError < RuntimeError; end

    # One of the project's gems as the lock records it.
    class OwnGem < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      const :name, String
      const :version, String

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [name, version]
      end
    end

    # A `PATH` block: its remote and its spec lines, in bundler's layout.
    PATH_BLOCK = /^PATH\n  remote: (?<remote>.+)\n  specs:\n(?<specs>(?:    .+\n)*)/
    # A spec line under `specs:`: four spaces in (a dependency's is six).
    SPEC_LINE = /^    (?<gem>\S+) \((?<version>[^)]+)\)$/
    # The remote of a gem at the project root.
    ROOT_REMOTE = "."

    # @param text [String] the lock's contents
    sig { params(text: String).void }
    def initialize(text)
      @text = text
      @own_gems = T.let(read_own_gems, T::Array[OwnGem])
    end

    # @return [Array<OwnGem>] the project's gems, in the lock's order
    sig { returns(T::Array[OwnGem]) }
    attr_reader :own_gems

    # @return [String, nil] the own gems' version — the project's one
    #   `VERSION`, mirrored; nil when the lock has no own gem
    sig { returns(T.nilable(String)) }
    def own_version
      own_gems.first&.version
    end

    # The lock with every own gem at +from+ moved to +version+: its spec
    # line and, when the lock has one, its `CHECKSUMS` entry — nothing else.
    #
    # @param version [String]
    # @param from [String] the version the gems are at now
    # @return [String]
    # @raise [NoOwnGemError]
    sig { params(version: String, from: String).returns(String) }
    def with_own_version(version, from:)
      moving = own_gems.select { |gem| gem.version == from }
      raise NoOwnGemError, "#{FILE_NAME} has no gem of the project's at #{from} under PATH to move" if moving.empty?

      rewrite_own_lines(moving) { version }
    end

    # The lock as an install reads it: the own gems' version lines blanked,
    # so two locks differing only there read the same. A lock with no own
    # gem is itself.
    #
    # @return [String]
    sig { returns(String) }
    def without_own_version
      rewrite_own_lines(own_gems) { "" }
    end

    private

    # @return [Array<OwnGem>]
    sig { returns(T::Array[OwnGem]) }
    def read_own_gems
      @text.to_enum(:scan, PATH_BLOCK).map { T.must(Regexp.last_match) }
        .select { |block| inside?(T.must(block[:remote])) }
        .flat_map do |block|
          T.must(block[:specs]).scan(SPEC_LINE).map { |pair| OwnGem.new(name: T.must(pair[0]), version: T.must(pair[1])) }
        end
    end

    # Whether a `remote:` is a directory of the project: the root, or a
    # relative path that never climbs out of it.
    #
    # @param remote [String]
    # @return [Boolean]
    sig { params(remote: String).returns(T::Boolean) }
    def inside?(remote)
      return true if remote == ROOT_REMOTE

      !remote.start_with?("/", "~") && remote.split("/").none?("..")
    end

    # @param gems [Array<OwnGem>] whose lines move
    # @yieldreturn [String] what replaces each gem's version
    # @return [String]
    sig { params(gems: T::Array[OwnGem], block: T.proc.returns(String)).returns(String) }
    def rewrite_own_lines(gems, &block)
      gems.reduce(@text) do |text, gem|
        text.sub(spec_line(gem)) { "#{Regexp.last_match(:lead)}#{block.call})" }
          .sub(checksum_entry(gem)) { "#{Regexp.last_match(:lead)}#{block.call})" }
      end
    end

    # An own gem's spec line: four spaces in, so a dependency's constraint
    # (six) never matches, and a remote gem of the same name cannot exist.
    #
    # @param gem [OwnGem]
    # @return [Regexp] with a `lead` group running to the opening paren
    sig { params(gem: OwnGem).returns(Regexp) }
    def spec_line(gem)
      /^(?<lead>    #{Regexp.escape(gem.name)} \()#{Regexp.escape(gem.version)}\)$/
    end

    # An own gem's `CHECKSUMS` entry (bundler ≥ 2.6): two spaces in and
    # nothing after the version, a path gem carrying no digest; absent from
    # an older bundler's lock, where the substitution is a no-op.
    #
    # @param gem [OwnGem]
    # @return [Regexp] with a `lead` group running to the opening paren
    sig { params(gem: OwnGem).returns(Regexp) }
    def checksum_entry(gem)
      /^(?<lead>  #{Regexp.escape(gem.name)} \()#{Regexp.escape(gem.version)}\)$/
    end
  end
end
