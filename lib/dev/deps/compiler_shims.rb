# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "dev/data_root"
require "dev/platform"
require_relative "artifact_store"

module Dev
  module Deps
    # Where `gcc` resolves while a native gem builds against a Linuxbrew
    # Ruby.
    #
    # mkmf compiles an extension with the compiler the Ruby's RbConfig
    # names — a bare `gcc` for a brew Ruby on Linux, resolved on PATH; a
    # `CC` in the env or a `--with-cc` on the command line changes nothing.
    # Linuxbrew installs its GCC as versioned binaries only (`gcc-16`), so
    # the bare `gcc` is the OS's, and an extension it compiles links
    # against a libruby built on brew's glibc with the OS's: `undefined
    # reference to fmod@GLIBC_2.38`. Homebrew's own builds answer this with
    # shims — a bin directory first on PATH where `gcc` and `cc` are the
    # brewed GCC — and so does this: a directory per GCC keg in the store,
    # where `gcc`, `g++`, `cc`, `c++` and `cpp` link to the keg's versioned
    # binaries, prepended to PATH for the build.
    #
    # Only Linuxbrew is shimmed. A macOS brew Ruby names the system clang
    # and builds with it; a Linux without brew has nothing to shim; a
    # Linuxbrew without a GCC keg builds with the OS's, as brew would.
    class CompilerShims
      extend T::Sig

      # The store base the shim directories live under: one per GCC keg,
      # the keg's version its name.
      ROOT = T.let("#{Dev::DataRoot::HOME_ROOT}/shims/gcc".freeze, String)

      # The formula whose keg the shims point into.
      FORMULA = "gcc"

      # Each shim and the keg binary it links to, before the `-<major>`
      # suffix brew gives it.
      SHIMS = T.let(
        { "gcc" => "gcc", "cc" => "gcc", "g++" => "g++", "c++" => "g++", "cpp" => "cpp" }.freeze,
        T::Hash[String, String],
      )

      # @param brew_prefix [String, Pathname, nil] the machine's Homebrew prefix (Settings.brew_prefix); nil without brew
      # @param store [ArtifactStore] where the shim directories live
      # @param os [String] "darwin" / "linux" / "windows" (Platform.os; injectable for tests)
      sig { params(brew_prefix: T.nilable(T.any(String, Pathname)), store: ArtifactStore, os: String).void }
      def initialize(brew_prefix:, store:, os: Platform.os)
        @brew_prefix = T.let(brew_prefix.nil? ? nil : Pathname(brew_prefix), T.nilable(Pathname))
        @store = store
        @os = os
      end

      # The env a native build runs under: `PATH` with the shims first, or
      # nothing when there is nothing to shim.
      #
      # @param path [String] the PATH the build would otherwise see
      # @return [Hash{String => String}]
      sig { params(path: String).returns(T::Hash[String, String]) }
      def env(path: ENV.fetch("PATH", ""))
        keg = gcc_keg
        return {} if keg.nil?

        { "PATH" => [shims_for(keg).to_s, path].reject(&:empty?).join(File::PATH_SEPARATOR) }
      end

      private

      # The newest GCC keg in the prefix's Cellar that carries a
      # `gcc-<major>`, on Linux with a prefix; nil otherwise.
      #
      # @return [Pathname, nil]
      sig { returns(T.nilable(Pathname)) }
      def gcc_keg
        return nil unless @os == "linux" && @brew_prefix

        cellar = @brew_prefix / "Cellar" / FORMULA
        return nil unless cellar.directory?

        kegs = cellar.children.select { |keg| keg.directory? && gcc_binary(keg, "gcc").executable? }
        kegs.max_by { |keg| Gem::Version.new(keg.basename.to_s.tr("_", ".")) }
      end

      # The keg's directory of shims in the store, its links written or
      # rewritten to the keg's binaries.
      #
      # @param keg [Pathname]
      # @return [Pathname]
      sig { params(keg: Pathname).returns(Pathname) }
      def shims_for(keg)
        dir = @store.workdir(TreeKey.new(base: ROOT, version: keg.basename.to_s))
        SHIMS.each { |shim, binary| FileUtils.ln_sf(gcc_binary(keg, binary).to_s, (dir / shim).to_s) }
        dir
      end

      # A GCC keg's binary as brew names it: `bin/<binary>-<major>`.
      #
      # @param keg [Pathname] `<prefix>/Cellar/gcc/<version>`
      # @param binary [String] "gcc", "g++" or "cpp"
      # @return [Pathname]
      sig { params(keg: Pathname, binary: String).returns(Pathname) }
      def gcc_binary(keg, binary)
        keg / "bin" / "#{binary}-#{keg.basename.to_s.split(".").first}"
      end
    end
  end
end
