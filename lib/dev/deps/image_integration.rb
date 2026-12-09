# typed: strict
# frozen_string_literal: true

require "dev/environment_image"
require_relative "integration"
require_relative "lockfile"

module Dev
  module Deps
    # The environment image as a dependency integration. Nothing installs
    # an image — the container layer reads the pin and builds or pulls it —
    # so this integration has no install batch; its say is in the lock. An
    # image's identity is a function of its pin and of dev's container
    # template (EnvironmentImage), so the lock stores the digest and a dev
    # with another template refuses the entry as stale instead of
    # re-minting it. The image's platform is read from the floor the
    # resolver described and stored with the digest, so the lock says
    # which platform the image is.
    class ImageIntegration < Integration
      extend T::Sig

      class << self
        extend T::Sig

        sig { override.returns(T::Boolean) }
        def installs?
          false
        end
      end

      # Every image pin stamped with the platform read from its floor and
      # the digest this dev computes for it — both re-read, whatever the
      # pin carried (a stale digest, a platform written under the retired
      # `platform` line): the re-lock is where staleness is cured. Other
      # pins untouched.
      #
      # @param lockfile [Lockfile] the lock about to be written
      # @return [Lockfile]
      # @raise [Dev::EnvironmentImage::PlatformError]
      sig { override.params(lockfile: Lockfile).returns(Lockfile) }
      def lock(lockfile)
        Lockfile.new(lockfile.pins.map do |pin|
          next pin unless pin.integration == Lockfile::IMAGE_INTEGRATION

          recipe = pin.with(metadata: pin.metadata.except(Dev::EnvironmentImage::DIGEST_KEY, Dev::EnvironmentImage::PLATFORM_KEY))
          Dev::EnvironmentImage.from_pin(recipe).with_lock_facts(recipe)
        end)
      end
    end
  end
end
