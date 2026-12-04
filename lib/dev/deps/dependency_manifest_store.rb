# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "pathname"
require "dev/deps"
require_relative "config"
require_relative "integration"

module Dev
  module Deps
    # The project's manifest as a file: the one object that knows
    # dependencies.rb exists and where it is. Reads it into the Config its
    # `Dev::Deps.define` produces.
    class DependencyManifestStore
      extend T::Sig

      # @param dir [Pathname, String] the project root
      sig { params(dir: T.any(Pathname, String)).void }
      def initialize(dir:)
        @dir = T.let(Pathname(dir), Pathname)
      end

      # @return [Pathname] where the manifest is, present or not
      sig { returns(Pathname) }
      def path
        @dir / Integration::MANIFEST_FILE
      end

      # @return [Boolean] whether the project carries a dependencies.rb
      sig { returns(T::Boolean) }
      def exists?
        path.file?
      end

      # The manifest.
      #
      # @return [Config]
      # @raise [ManifestNotFoundError] if the project has no dependencies.rb
      # @raise [UndefinedManifestError] if the file never calls Dev::Deps.define
      sig { returns(Config) }
      def read
        Dev::Deps.evaluate(path)
      end
    end
  end
end
