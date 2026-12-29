# typed: strict
# frozen_string_literal: true

require "pathname"

module Dev
  module Plan
    # What starts and stops a local driver, as the accessor needs it
    # (dev#1271): start one from the command line it decided on, and
    # interrupt one by the pid its record holds. `DriverProcess` is the
    # implementation — the process of its own, in its own group — and a
    # test stands an in-process fake behind the role; the accessor's job
    # is deciding what to start, the adapter's is starting it.
    module Drivers
      extend T::Sig
      extend T::Helpers

      interface!

      # Start the driver: its record directory made, its log opened
      # fresh, the process started so its output goes there.
      #
      # @param argv [Array<String>] the whole command line, `dev plan build-driver …`
      # @param env [Hash{String => String, nil}] what the child's environment gets on top of this process's
      # @param dir [Pathname] the record's directory, named by the dispatch id
      # @param chdir [Pathname] where the driver runs: the checkout
      # @return [DriverProcess] the driver, for its watcher
      sig { abstract.params(argv: T::Array[String], env: T::Hash[String, T.nilable(String)], dir: Pathname, chdir: Pathname).returns(DriverProcess) }
      def start(argv:, env:, dir:, chdir:); end

      # Stop a driver by pid, as its watcher's Ctrl-C would.
      #
      # @param pid [Integer] the driver's pid, as its record holds it
      # @return [void]
      # @raise [Errno::ESRCH] no such process
      sig { abstract.params(pid: Integer).void }
      def interrupt(pid); end
    end
  end
end
