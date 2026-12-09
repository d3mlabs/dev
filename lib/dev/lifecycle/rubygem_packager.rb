# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "acceptance"
require_relative "target"
require_relative "packager"
require_relative "packed_archive"
require_relative "shell"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # The built-in `rubygem` packager (dev#434): `gem build` over the
    # stage's gemspec, written to `<archive>.gem` — the one file the
    # rubygems channel pushes. The stage is the builder's (a builder-less
    # target's is the checkout's tracked files), so the gemspec's
    # `git ls-files` sees what a release ships and nothing the working
    # tree merely holds. A previous archive is replaced, never rewritten
    # in place: a release holds a hard link to it.
    class RubygemPackager
      extend T::Sig
      include Packager
      include Dev::ValueEquality::Derived

      # The stage holds no gemspec, or the declared one is not there.
      class NoGemspecError < RuntimeError; end

      # The stage holds more than one gemspec and the declaration names none.
      class AmbiguousGemspecError < RuntimeError; end

      # `gem build` ended other than cleanly.
      class GemBuildFailedError < RuntimeError; end

      # What the declaration says to do when the stage does not settle it.
      DECLARE = "declare `packager: { rubygem: { gemspec: <path> } }`"

      # @return [String, nil] the `gemspec:` option, relative to the stage
      sig { returns(T.nilable(String)) }
      attr_reader :gemspec

      # @param gemspec [String, nil] the gemspec's path in the stage; nil
      #   finds the one `*.gemspec` at the stage's root
      # @param shell [Shell]
      sig { params(gemspec: T.nilable(String), shell: Shell).void }
      def initialize(gemspec: nil, shell: Shell.new)
        @gemspec = gemspec
        @shell = shell
      end

      # @param target [Target] unused: the gem's name is the gemspec's
      # @param stage [Pathname] the tree `gem build` runs in
      # @param archive [Pathname] the path without extension; `.gem` is appended
      # @param acceptance [Acceptance] unused: `gem build` writes the file, there is no tree to present
      # @return [PackedArchive]
      # @raise [NoGemspecError]
      # @raise [AmbiguousGemspecError]
      # @raise [GemBuildFailedError]
      # @raise [Shell::SpawnError]
      sig { override.params(target: Target, stage: Pathname, archive: Pathname, acceptance: Acceptance).returns(PackedArchive) }
      def package(target, stage, archive, acceptance: Acceptance.unconditional)
        _ = [target, acceptance]
        spec = gemspec_in(stage)
        output = Pathname("#{archive}.gem")
        output.dirname.mkpath
        # Unlinked first: a file written over keeps its inode, which a
        # release's hard link shares.
        FileUtils.rm_f(output)
        argv = ["gem", "build", spec, "--output", output.to_s]
        status = @shell.run(argv, chdir: stage)
        raise GemBuildFailedError, "rubygem: `gem build #{spec}` #{Shell.describe(status)}" unless status.success?

        PackedArchive.new(archive: output)
      end

      # The declaration as `dev help` renders it.
      sig { returns(String) }
      def to_s
        gemspec ? "rubygem (#{gemspec})" : "rubygem"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [gemspec]
      end

      private

      # The gemspec to build, relative to the stage.
      #
      # @param stage [Pathname]
      # @return [String]
      # @raise [NoGemspecError]
      # @raise [AmbiguousGemspecError]
      sig { params(stage: Pathname).returns(String) }
      def gemspec_in(stage)
        declared = gemspec
        if declared
          raise NoGemspecError, "rubygem: #{stage / declared} does not exist (`gemspec: #{declared}`)" unless (stage / declared).file?

          return declared
        end

        found = stage.directory? ? stage.children.select { |path| path.file? && path.extname == ".gemspec" }.sort : []
        raise NoGemspecError, "rubygem: #{stage} holds no *.gemspec; #{DECLARE} when it lives elsewhere" if found.empty?
        return T.must(found.first).basename.to_s if found.one?

        raise AmbiguousGemspecError,
          "rubygem: #{stage} holds #{found.size} gemspecs (#{found.map(&:basename).join(", ")}); #{DECLARE}"
      end
    end
  end
end
