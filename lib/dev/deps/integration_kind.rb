# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # What an integration's pins are to the rest of dev — the one
    # classification its policies read, stated once on the integration's
    # Registry entry:
    #
    # - Interpreter: a language runtime (ruby, python). Installed before
    #   any other pin of a re-lock, so the tools under it have one to run
    #   in; never exported — a library does not pick its consumer's Ruby.
    # - UnderInterpreter(interpreter): a tool installed into an
    #   interpreter's own ecosystem (gems under ruby, pip under python).
    #   A closure consuming such pins must pin the interpreter; never
    #   exported, for the same reason.
    # - Image: an environment a target runs in, never something it
    #   consumes; never exported.
    # - Package: everything else — what a release exports to its
    #   consumers, and what a destination installs.
    #
    # The cask's versionless regime is not a kind: it is a property of its
    # universe (BrewCaskRepository mints no version), read from the pin.
    module IntegrationKind
      extend T::Sig
      extend T::Helpers

      # Every includer is an Object; this tells Sorbet the Object protocol
      # exists on a value typed as the interface.
      include Kernel

      abstract!
      sealed!

      # A language runtime.
      class Interpreter
        extend T::Sig
        extend T::Helpers
        include IntegrationKind
        final!
        include Dev::ValueEquality::Derived

        sig(:final) { void }
        def initialize
          freeze
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          []
        end
      end

      # A tool installed into an interpreter's ecosystem.
      class UnderInterpreter
        extend T::Sig
        extend T::Helpers
        include IntegrationKind
        final!
        include Dev::ValueEquality::Derived

        # @return [Symbol] the interpreter integration the tool installs under
        sig(:final) { returns(Symbol) }
        attr_reader :interpreter

        # @param interpreter [Symbol]
        sig(:final) { params(interpreter: Symbol).void }
        def initialize(interpreter:)
          @interpreter = interpreter
          freeze
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          [@interpreter]
        end
      end

      # An environment a target runs in.
      class Image
        extend T::Sig
        extend T::Helpers
        include IntegrationKind
        final!
        include Dev::ValueEquality::Derived

        sig(:final) { void }
        def initialize
          freeze
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          []
        end
      end

      # What a release exports and a destination installs.
      class Package
        extend T::Sig
        extend T::Helpers
        include IntegrationKind
        final!
        include Dev::ValueEquality::Derived

        sig(:final) { void }
        def initialize
          freeze
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          []
        end
      end

      # The kind of an integration a table does not name: a custom
      # integration, an integration a test invents. Its pins are packages.
      DEFAULT = Package.new
    end
  end
end
