# typed: false
# frozen_string_literal: true

require "dev/deps/tap_clone"

# A tap's clone standing in the scratch without git: `sync!` lays the
# tap's formulas down where the clone has none yet (a fresh clone, or the
# reset to the tip that leaves an earlier rewrite in place when the tap
# itself holds it), `commit!` and `push!` record what they were asked,
# `head` is a fixed sha. The formulas are real files the publisher reads
# and rewrites as it would in a clone, so a test reads the tap's state
# from them.
class StandingTapClone < Dev::Deps::TapClone
  HEAD = "feedfacefeedfacefeedfacefeedfacefeedface"

  Commit = Struct.new(:message, :formulas, keyword_init: true)

  attr_reader :commits, :pushes, :syncs

  # @param tap [Dev::Deps::Tap]
  # @param dir [Pathname]
  # @param formulas [Hash{String => String}] the tap's formulas by name, as `sync!` lays them down
  def initialize(tap:, dir:, formulas:)
    super(tap:, dir:)
    @formulas = formulas
    @commits = []
    @pushes = 0
    @syncs = 0
  end

  def sync!
    @syncs += 1
    (dir / FORMULA_DIR).mkpath
    @formulas.each do |name, source|
      path = formula(name).path
      path.write(source) unless path.exist?
    end
  end

  def commit!(message:, files:)
    @commits << Commit.new(message:, formulas: files.map(&:name))
  end

  def push!
    @pushes += 1
  end

  def head
    HEAD
  end
end
