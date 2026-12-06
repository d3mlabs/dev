# typed: strict
# frozen_string_literal: true

module Dev
  # Kill-switch against narrating to the terminal, for processes whose
  # output is read by a reporter: the test suite. The plain Ui tier
  # (NoUi) writes its frames, steps and notes to the sink it is given,
  # or to stdout as it stands when it is given none — and most classes
  # default their `ui:` to that sinkless NoUi for the user's benefit. A
  # test that builds one without a sink (directly, or through a default it
  # left in place) prints its fake's narration between the reporter's
  # dots: `✓ Installing cmake`, `Downloading SML@3.12.0`, `brew: 2 pins`,
  # hundreds of lines a reader of `dev test` has to see past. test_helper
  # sets DEV_FORBID_BARE_UI=1 for every test process; NoUi's constructor
  # calls check! when it has no sink, so the test fails at the
  # construction naming the sink to pass. Outside the harness the variable
  # is unset and the guard is a no-op; it is not a user setting. The same
  # shape as ProvisioningGuard and HostProbeGuard, for a different hazard.
  module BareUiGuard
    extend T::Sig

    # A sinkless NoUi was built while the kill-switch is armed. An
    # Exception, not a StandardError, for the reason HostProbeGuard's is:
    # the CLI boundary maps StandardErrors to `exit 1`, and a test through
    # the composition root would turn the refusal into a real exit.
    class SinkError < Exception; end

    ENV_VAR = "DEV_FORBID_BARE_UI"

    class << self
      extend T::Sig

      # Whether the kill-switch is armed in this process.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def forbidden?
        ENV.fetch(ENV_VAR, nil) == "1"
      end

      # The seam's gate: refuses the sinkless construction while armed.
      #
      # @return [void]
      # @raise [SinkError] while the kill-switch is armed
      sig { void }
      def check!
        return unless forbidden?

        raise SinkError, <<~MSG
          refusing to build a NoUi with no sink: #{ENV_VAR}=1 (the test harness arms it).
          A test reached a Ui that narrates to the terminal — pass `ui: RecordingUi.new` (or `ui: NoUi.new(out: StringIO.new)`) where the class under test is built, so its frames and steps land in the test, not between the reporter's dots.
          If this test exercises the terminal default itself, lift the guard for its duration (allow_bare_ui / restore_bare_ui_guard).
        MSG
      end
    end
  end
end
