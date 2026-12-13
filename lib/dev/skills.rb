# typed: strict
# frozen_string_literal: true

require "dev/skills/layout"
require "dev/skills/channel"
require "dev/skills/installer"
require "dev/skills/manifest"
require "dev/skills/materializer"
require "dev/skills/corpus_channel"
require "dev/skills/legacy"
require "dev/skills/accessor"

module Dev
  # Skill materialization: the one place dev places agent skills into their
  # discovery roots. Producers — dev's own shipped set, the org knowledge
  # corpus (Learnings), the lock's packages (Deps) — describe what they have
  # as a Channel; the Materializer links each channel into its root, prunes
  # what the channel stopped declaring (exactly, against the root's
  # Manifest of what it placed last time), and records provenance. The
  # Layout owns the roots and the `dev/<integration>/<package>/<skill>`
  # shape. `Dev::Skills` never learns a producer's vocabulary (gems,
  # caches); producers never touch a symlink.
  module Skills
  end
end
