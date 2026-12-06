# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/cli/command"
require "dev/build_container"
require "dev/container_engine"

module Dev
  module Cli
    module Builtins
      # What the five `dev container` verbs share: they exist only in a project
      # with an environment image (the group is gated on
      # ProjectImages#containerized?), and they act through one BuildContainer
      # over the invoking user's engine, resolved lazily so a verb that never
      # reaches docker (`tag`) never reads the engine record.
      class ContainerCommand < BuiltinCommand
        extend T::Sig
        extend T::Helpers
        abstract!

        # @param container_client [Dev::BuildContainer, nil] the docker seam; resolved on first use when nil
        # @param ui [Dev::Ui] where a client resolved here tells the image's resolution
        # @param out [IO, StringIO] where the verb's own lines go
        sig { params(ui: Dev::Ui, container_client: T.nilable(Dev::BuildContainer), out: T.any(IO, StringIO)).void }
        def initialize(ui:, container_client: nil, out: $stdout)
          super()
          @ui = ui
          @container_client = container_client
          @out = out
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        # The container verbs are lifecycle plumbing, never a staleness nag:
        # a fresh CI checkout has no stamp and `container up` is how it gets one.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        private

        # @return [Dev::BuildContainer]
        sig { returns(Dev::BuildContainer) }
        def client
          @container_client ||= BuildContainer.new(engine: Dev::ContainerEngine.resolve, ui: @ui)
        end
      end
    end
  end
end
