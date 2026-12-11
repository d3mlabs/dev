# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "acceptance"
require_relative "target"
require_relative "packager"
require_relative "packager_spec"
require_relative "packed_archive"
require_relative "shell"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # The built-in `rubygem` packager (dev#434, dev#941): `gem build` in the
    # gem's root of the stage over `<name>.gemspec`, written to
    # `<archive>.gem` — the one file the rubygems channel pushes. The
    # gemspec is `dev deps update`'s to write (Deps::GemspecRender); the
    # stage is the builder's (a builder-less target's is the checkout's
    # tracked files), so the gemspec's own file selection sees what a
    # release ships and nothing the working tree merely holds. A previous
    # archive is replaced, never rewritten in place: a release holds a
    # hard link to it.
    class RubygemPackager
      extend T::Sig
      include Packager
      include Dev::ValueEquality::Derived

      # The stage holds no gemspec at `<root>/<name>.gemspec`.
      class NoGemspecError < RuntimeError; end

      # `gem build` ended other than cleanly.
      class GemBuildFailedError < RuntimeError; end

      # @return [String] the gem's name
      sig { returns(String) }
      attr_reader :name

      # @return [String] the gem's directory, relative to the stage
      sig { returns(String) }
      attr_reader :root

      # @param name [String] the gem's name — `<name>.gemspec` is built
      # @param root [String] the gem's directory in the stage; `.` for the stage itself
      # @param shell [Shell]
      sig { params(name: String, root: String, shell: Shell).void }
      def initialize(name:, root: PackagerSpec::Rubygem::ROOT, shell: Shell.new)
        @name = name
        @root = root
        @shell = shell
      end

      # @param target [Target] unused: the gem's name is the declaration's
      # @param stage [Pathname] the tree whose `<root>/` `gem build` runs in
      # @param archive [Pathname] the path without extension; `.gem` is appended
      # @param acceptance [Acceptance] unused: `gem build` writes the file, there is no tree to present
      # @return [PackedArchive]
      # @raise [NoGemspecError]
      # @raise [GemBuildFailedError]
      # @raise [Shell::SpawnError]
      sig { override.params(target: Target, stage: Pathname, archive: Pathname, acceptance: Acceptance).returns(PackedArchive) }
      def package(target, stage, archive, acceptance: Acceptance.unconditional)
        _ = [target, acceptance]
        gem_root = stage / root
        gemspec = "#{name}.gemspec"
        unless (gem_root / gemspec).file?
          raise NoGemspecError,
            "rubygem: #{gem_root / gemspec} does not exist — `dev deps update` writes it from " \
              "`packager: { rubygem: { name: #{name.inspect}, root: #{root.inspect} } }`"
        end

        output = Pathname("#{archive}.gem")
        output.dirname.mkpath
        # Unlinked first: a file written over keeps its inode, which a
        # release's hard link shares.
        FileUtils.rm_f(output)
        argv = ["gem", "build", gemspec, "--output", output.to_s]
        status = @shell.run(argv, chdir: gem_root)
        raise GemBuildFailedError, "rubygem: `gem build #{gemspec}` #{Shell.describe(status)}" unless status.success?

        PackedArchive.new(archive: output)
      end

      # The declaration as `dev help` renders it.
      sig { returns(String) }
      def to_s
        PackagerSpec::Rubygem.new(name:, root:).to_s
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [name, root]
      end
    end
  end
end
