# typed: false
# frozen_string_literal: true

require "dev/plan/screen"

# A terminal for a board test: no console, a scripted key per tick and
# every frame drawn kept. `keys` is read one entry per `read_key` — a
# `Dev::Plan::Key`, nil for a tick with no key, or a proc for a tick
# that does something between two keys (a driver writing its stream),
# handed the screen and answering the tick's key — and once it runs out
# `then` answers each tick, handed the screen so it may read what was
# drawn (nil by default: the board keeps ticking until something else
# ends it). A tick without a key sleeps the timeout it was given, as a
# real read would wait. `opened` is how many times the screen was entered
# and `open?` whether it still is — the restoration check. A sitting that
# idles `MAX_IDLE_TICKS` ticks in a row without a key is stuck — waiting
# on a frame the board will never draw — and fails naming the last frame
# rather than spinning the suite.
class FakeScreen < Dev::Plan::Screen
  # Ticks in a row without a key before the sitting is called stuck.
  MAX_IDLE_TICKS = 1_000

  # The board idled `MAX_IDLE_TICKS` ticks without a key.
  class StuckError < RuntimeError; end

  attr_reader :frames, :urls, :opened

  # @param keys [Array<Dev::Plan::Key, Proc, nil>] one per tick
  # @param size [Array(Integer, Integer)] rows, columns
  # @param then [Proc] answers a tick once the keys ran out, given the screen
  def initialize(keys: [], size: [12, 80], then: ->(_screen) { nil })
    super(input: File.open(File::NULL), output: File.open(File::NULL, "w"), opener: "true")
    @keys = keys.dup
    @size = size
    @then = binding.local_variable_get(:then)
    @frames = []
    @urls = []
    @opened = 0
    @open = false
    @idle = 0
  end

  def open
    @opened += 1
    @open = true
    yield
  ensure
    @open = false
  end

  def open?
    @open
  end

  def size
    @size
  end

  # @param size [Array(Integer, Integer)] the terminal's new size
  def resize(size)
    @size = size
  end

  def read_key(timeout)
    key = @keys.empty? ? @then.call(self) : @keys.shift
    key = key.call(self) if key.respond_to?(:call)
    if key.nil?
      @idle += 1
      raise StuckError, "no key in #{MAX_IDLE_TICKS} ticks; the last frame:\n#{(@frames.last || ["(none drawn)"]).join("\n")}" if @idle >= MAX_IDLE_TICKS

      sleep(timeout)
    else
      @idle = 0
    end
    key
  end

  def draw(lines)
    @frames << lines
  end

  def open_in_browser(url)
    @urls << url
  end

  # @return [Array<String>] the last frame drawn
  def last_frame
    @frames.fetch(-1)
  end
end
