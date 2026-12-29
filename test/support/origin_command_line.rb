# typed: false
# frozen_string_literal: true

require "dev/plan/command_line"

# The CLI boundary of a plan test whose checkout is a directory, not a
# git repository (dev#1271): answers the one command the workspace asks
# of git about the checkout — the origin remote's URL — runs `git
# merge-file`, which reads files alone and no repository, and refuses
# any other command, so a verb that reaches for `gh` or `git` past its
# injected ports fails by name rather than touching this machine. A
# real CommandLine subclass, since the accessor's typed seam takes one.
class OriginCommandLine < Dev::Plan::CommandLine
  # @param origin_repo [String] "owner/repo" the checkout's origin remote names
  def initialize(origin_repo)
    super()
    @origin_repo = origin_repo
  end

  def capture(*argv, stdin: nil)
    return ["git@github.com:#{@origin_repo}.git\n", "", true] if argv[0] == "git" && argv[3..] == ["remote", "get-url", "origin"]
    return super if argv.first(2) == ["git", "merge-file"]

    raise NotImplementedError, "OriginCommandLine answers only the origin remote and a merge, not: #{argv.join(" ")}"
  end
end unless defined?(OriginCommandLine)
