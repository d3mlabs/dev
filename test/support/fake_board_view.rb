# typed: false
# frozen_string_literal: true

require "dev/plan/board_view"

# The board's view for a presenter or host test: no terminal, every
# frame shown kept and a scripted key per tick. `keys` is read one entry
# per `key` — a `Dev::Plan::Key`, nil for a tick with no key, or a proc
# for a tick that does something between two keys (a driver writing its
# stream), handed the view and answering the tick's key — and once it
# runs out `then` answers each tick, handed the view so it may read what
# was shown (nil by default: the board keeps ticking until something else
# ends it). A tick without a key sleeps the timeout it was given, as a
# real read would wait. `opened` is how many times the sitting was
# entered and `open?` whether it still is — the restoration check.
class FakeBoardView < Dev::Plan::BoardView
  attr_reader :frames, :urls, :opened

  # @param keys [Array<Dev::Plan::Key, Proc, nil>] one per tick
  # @param size [Array(Integer, Integer)] rows, columns
  # @param then [Proc] answers a tick once the keys ran out, given the view
  def initialize(keys: [], size: [12, 80], then: ->(_view) { nil })
    super()
    @keys = keys.dup
    @size = size
    @then = binding.local_variable_get(:then)
    @frames = []
    @urls = []
    @opened = 0
    @open = false
  end

  def showing(&block)
    @opened += 1
    @open = true
    block.call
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

  def show(frame)
    @frames << frame
  end

  def key(timeout:)
    key = @keys.empty? ? @then.call(self) : @keys.shift
    key = key.call(self) if key.respond_to?(:call)
    sleep(timeout) if key.nil?
    key
  end

  def open(url)
    @urls << url
  end

  # @return [Dev::Plan::Frame] the last frame shown
  def last_frame
    @frames.fetch(-1)
  end
end
