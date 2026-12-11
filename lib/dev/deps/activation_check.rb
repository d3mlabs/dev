# typed: strict
# frozen_string_literal: true

require "pathname"
require "sorbet-runtime"
require_relative "dependency"
require_relative "toolchain_exec"

module Dev
  module Deps
    # The proof an install's activation holds: the interpreter that
    # resolves on the project's activated PATH is the one the lock pins.
    # Each interpreter pin handed in is probed through the project
    # shadowenv — where it resolves and what version it reports — and a
    # disagreement is refused naming the pin, what was found and where, and
    # the activation file whose prepend put it there. The files are already
    # on disk when this runs, so the message points at what to read.
    #
    # The manifest refuses the one known cause at load (a `brew` row for a
    # pinned interpreter, DSL::InterpreterRedeclaredAsBrewError); this
    # catches the symptom whatever the cause — any integration that puts a
    # second interpreter ahead of the pin — so no adopter's CI passes on a
    # version coincidence (dev#948).
    class ActivationCheck
      extend T::Sig

      # The activated PATH resolves an interpreter pin to another version,
      # or to nothing.
      class InterpreterMismatchError < RuntimeError; end

      # Per interpreter integration: the executable the activation puts on
      # PATH and the argv that prints its version, nothing else.
      PROBES = T.let(
        {
          ruby: ["ruby", "-e", "print RUBY_VERSION"],
          python: ["python3", "-c", "import platform; print(platform.python_version(), end='')"],
        }.freeze,
        T::Hash[Symbol, T::Array[String]],
      )

      # @param exec [ToolchainExec] runs a command under the project's activation
      # @param shadowenv_dir [Pathname] this side's `.shadowenv.d`, read to
      #   name the file a wrong interpreter's directory comes from
      sig { params(exec: ToolchainExec, shadowenv_dir: Pathname).void }
      def initialize(exec:, shadowenv_dir:)
        @exec = exec
        @shadowenv_dir = shadowenv_dir
      end

      # Probe every interpreter pin among `pins`; pins of other integrations
      # are not interpreters and are left alone.
      #
      # @param pins [Array<Dependency>] what the install covered
      # @return [void]
      # @raise [InterpreterMismatchError] the first interpreter the
      #   activation resolves to another version, or to nothing
      sig { params(pins: T::Array[Dependency]).void }
      def check!(pins)
        pins.each do |pin|
          probe = PROBES[pin.integration]
          next unless probe

          verify!(pin, T.must(probe.first), probe)
        end
      end

      private

      # @param pin [Dependency] the interpreter pin
      # @param executable [String] what the activation should resolve
      # @param probe [Array<String>] the version-printing argv
      # @return [void]
      # @raise [InterpreterMismatchError]
      sig { params(pin: Dependency, executable: String, probe: T::Array[String]).void }
      def verify!(pin, executable, probe)
        pinned = spelled(pin)
        found_at, _err, status = @exec.capture3("sh", "-c", "command -v #{executable}")
        unless status.success?
          raise InterpreterMismatchError,
            "#{pinned} is the lock's, but there is no `#{executable}` on the activated PATH — " \
              "the install wrote no activation for it; read #{@shadowenv_dir}"
        end

        found_at = found_at.strip
        version, _err, _status = T.unsafe(@exec).capture3(*probe)
        version = version.strip
        return if version == interpreter_version(pin)

        raise InterpreterMismatchError,
          "#{pinned} is the lock's, but the activated PATH resolves `#{executable}` to #{found_at} (#{version}): " \
            "#{put_first(File.dirname(found_at))} — a second #{executable} is being activated ahead of the pin; " \
            "find what declares it and drop it"
      end

      # The pin as the manifest spells it: `ruby 4.0.6`.
      #
      # @param pin [Dependency]
      # @return [String]
      sig { params(pin: Dependency).returns(String) }
      def spelled(pin)
        "#{pin.integration} #{interpreter_version(pin)}"
      end

      # The interpreter's own version: the lock's, less a formula revision
      # suffix (`3.12.8_1`), which is brew's rebuild counter and not what
      # the interpreter reports.
      #
      # @param pin [Dependency]
      # @return [String]
      sig { params(pin: Dependency).returns(String) }
      def interpreter_version(pin)
        pin.version.to_s.sub(/_\d+\z/, "")
      end

      # Which activation file prepends `dir` to PATH — the last one by name
      # when several do, since a later file's prepend lands first — or that
      # none does, in which case the shell's own PATH supplied it.
      #
      # @param dir [String] the directory the wrong interpreter resolved in
      # @return [String]
      sig { params(dir: String).returns(String) }
      def put_first(dir)
        prepend = %((env/prepend-to-pathlist "PATH" "#{dir}"))
        files = @shadowenv_dir.glob("*.lisp").sort.select { |file| file.read.include?(prepend) }
        culprit = files.last
        return "#{culprit.basename} prepends #{dir}, after the pin's own activation" if culprit

        "no file in #{@shadowenv_dir} prepends #{dir}, so it is the shell's own PATH"
      end
    end
  end
end
