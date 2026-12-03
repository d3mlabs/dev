# typed: strict
# frozen_string_literal: true

require "dev/cli/execution_context"
require "dev/deps/selection"

module Dev
  module Cli
    module Builtins
      # The bring-up port of a service dependency — a service this project
      # needs *running* to build and run (the build container, an environment
      # service it executes in; application services it connects to, later).
      #
      # `dev up` orchestrates these: it calls the operation, it does not
      # delegate the user's intent — there is no argv, and no ExecutionContext
      # (a CLI concern), only the project the service is for and the
      # selection the up was asked for: a service that is itself a pin of
      # the lock (an environment image is) is this up's business only when
      # the selection covers it, and what it installs inside is the same
      # selection. A BuiltinCommand that exposes the same operation as a
      # CLI verb includes this and makes its `call` the adapter:
      # `call(args:, context:) = up(project: …, selection: ALL)`. Which
      # object implements the port is the composition root's choice.
      module ServiceUp
        extend T::Sig
        extend T::Helpers
        interface!

        # @param project [ProjectContext] the checkout the service serves
        # @param selection [Dev::Deps::Selection] the subset of the lock this up is for
        # @return [void]
        sig { abstract.params(project: ProjectContext, selection: Dev::Deps::Selection).void }
        def up(project:, selection:); end

        # The cold topology of the same bring-up (`dev up --no-cache`): the
        # service does its full provisioning from nothing, against the
        # throwaway data root the caller has made current, in a one-shot
        # instance that leaves no state — the warm instance `up` would reuse
        # is not touched.
        #
        # @param project [ProjectContext] the checkout the service serves
        # @param selection [Dev::Deps::Selection] the subset of the lock this up is for
        # @return [void]
        sig { abstract.params(project: ProjectContext, selection: Dev::Deps::Selection).void }
        def cold_up(project:, selection:); end
      end
    end
  end
end
