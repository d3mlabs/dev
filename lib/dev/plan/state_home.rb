# typed: strict
# frozen_string_literal: true

require "pathname"

module Dev
  module Plan
    # Where dev keeps this machine's plan state — the per-node locks, the
    # local drivers' build records: `$XDG_STATE_HOME/dev`, `~/.local/state/dev`
    # when the variable is unset or empty. One resolution, so the locks a
    # driver takes and the records `dev plan watch` reads never disagree
    # about the base.
    module StateHome
      extend T::Sig

      # dev's directory under the state home.
      DIR_NAME = "dev"
      # The XDG variable naming the state home.
      ENV_VAR = "XDG_STATE_HOME"

      class << self
        extend T::Sig

        # @param env [Hash{String => String, nil}] the process environment
        # @return [Pathname] `$XDG_STATE_HOME/dev`, `~/.local/state/dev` without the variable
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Pathname) }
        def dir(env:)
          state_home = env[ENV_VAR]
          base = state_home && !state_home.empty? ? Pathname(state_home) : Pathname(Dir.home) / ".local" / "state"
          base / DIR_NAME
        end
      end
    end
  end
end
