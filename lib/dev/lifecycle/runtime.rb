# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/deps/dependency"
require_relative "platform"

module Dev
  module Lifecycle
    # The port between dev and a pin that materialises a runtime: a game
    # root an executable loads peers from, and the platform it executes.
    # The `steam` depot pin knows the install it provisioned
    # (`<depot>/install`) and that its one target is linux64; dev knows
    # only that a target's closure pins such a thing, and asks.
    #
    # Contributed by the integration's registry entry, as its publisher
    # is; `dev run` looks for a runtime among the pins of the target's
    # closure, and places the target's exported peers into the one that
    # executes here before the launch (RuntimePeers).
    module Runtime
      extend T::Sig
      extend T::Helpers
      include Kernel
      abstract!

      # The root the pin materialised on this host.
      #
      # @param pin [Deps::Dependency] a locked pin of this runtime's integration
      # @return [Pathname]
      # @raise [StandardError] the runtime's own refusal: the pin is not installed here
      sig { abstract.params(pin: Deps::Dependency).returns(Pathname) }
      def root_of(pin); end

      # The platform the pin's runtime executes.
      #
      # @param pin [Deps::Dependency] a locked pin of this runtime's integration
      # @return [Platform]
      sig { abstract.params(pin: Deps::Dependency).returns(Platform) }
      def platform_of(pin); end
    end
  end
end
