# typed: false
# frozen_string_literal: true

require "dev/bare_ui_guard"

# Per-test opt-out of the bare-Ui kill-switch test_helper arms for the
# whole process. Only a test that *exercises the terminal default itself*
# (NoUi writing to stdout as it stands) lifts the guard, and only for its
# own duration:
#
#   guard = allow_bare_ui            # Given
#   ...
#   restore_bare_ui_guard(guard)     # Cleanup
#
# Every other test keeps the guard: a sinkless NoUi it did not mean to
# build fails at construction naming the sink to pass, instead of
# narrating between the reporter's dots. The same shape as
# ProvisioningGuardHelper and HostProbeGuardHelper.
module BareUiGuardHelper
  # Lifts the guard; returns the switch's prior value for restore.
  #
  # @return [String, nil]
  def allow_bare_ui
    previous = ENV.fetch(Dev::BareUiGuard::ENV_VAR, nil)
    ENV.delete(Dev::BareUiGuard::ENV_VAR)
    previous
  end

  # Re-arms the guard exactly as it was before allow_bare_ui.
  #
  # @param previous [String, nil] allow_bare_ui's return
  # @return [void]
  def restore_bare_ui_guard(previous)
    if previous.nil?
      ENV.delete(Dev::BareUiGuard::ENV_VAR)
    else
      ENV[Dev::BareUiGuard::ENV_VAR] = previous
    end
    nil
  end
end
