# typed: false
# frozen_string_literal: true

# A clock a subject reads and a sleeper it calls, both the test's: time
# moves only when the subject sleeps, by what it asked for, and each
# sleep runs the next step the test queued — what another process would
# have done meanwhile. No wall-clock time passes.
class HeldClock
  # @return [Array<Numeric>] every sleep the subject asked for, in order
  attr_reader :slept

  def initialize
    @now = 0.0
    @slept = []
    @steps = []
  end

  # @return [Proc] what the subject reads the time from
  def clock
    -> { @now }
  end

  # @return [Proc] what the subject sleeps on
  def sleeper
    ->(seconds) { advance(seconds) }
  end

  # Queue what happens during the subject's next sleep not yet spoken for.
  #
  # @yield the step
  # @return [self]
  def meanwhile(&step)
    @steps << step
    self
  end

  private

  def advance(seconds)
    @slept << seconds
    @now += seconds
    step = @steps.shift
    step&.call
    nil
  end
end
