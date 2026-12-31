# typed: false
# frozen_string_literal: true

require "support/fake_plan_issues"

# The label slice of Plan::Issues the board writes through (dev#1226),
# over the whole-port fake: labels per ref, each write recorded and
# answered with the labels after it, as GitHub answers. `refuse!` makes
# every write fail as gh does for an issue the token cannot write;
# `stick!` makes every write change nothing — a removal answers with the
# label still on, an addition without it — as a readback that disagrees.
class FakeLabelStore < FakePlanIssues
  attr_reader :writes

  def initialize
    super
    @labels = Hash.new { |hash, key| hash[key] = [] }
    @writes = []
    @refuse = false
    @stick = false
  end

  def seed(ref, *names)
    @labels[ref.to_s].concat(names)
    self
  end

  def refuse!
    @refuse = true
    self
  end

  def stick!
    @stick = true
    self
  end

  def labels(ref)
    @labels[ref.to_s].dup
  end

  def add_labels(ref, names)
    refuse_label_write(ref, "POST") if @refuse
    @writes << [:add, ref.to_s, names]
    @labels[ref.to_s] |= names unless @stick
    labels(ref)
  end

  def remove_label(ref, name)
    refuse_label_write(ref, "DELETE") if @refuse
    @writes << [:remove, ref.to_s, name]
    @labels[ref.to_s].delete(name) unless @stick
    labels(ref)
  end

  private

  def refuse_label_write(ref, method)
    raise Dev::Plan::Issues::Error, "gh api repos/#{ref.owner_repo}/issues/#{ref.number}/labels failed (#{method}): HTTP 403"
  end
end
