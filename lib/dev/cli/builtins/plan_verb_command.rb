# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/plan"
require "dev/ui"
require "dev/cli/workspace_root"
require "dev/host_probe_guard"

module Dev
  module Cli
    module Builtins
      # The shape every `dev plan <verb>` leaf shares: the accessor is built
      # per call over the context's Ui, anchored at the enclosing workspace
      # (nearest dev.yml, else git root, else the cwd — a global command runs
      # from any directory), the host hook point runs first (shipped skill
      # links + org learnings artifacts, see Plan::Accessor#refresh_host),
      # then the verb. Subclasses own the verb: its argv shape and which
      # accessor method it calls.
      class PlanVerbCommand < BuiltinCommand
        extend T::Sig
        extend T::Helpers

        abstract!

        # Builds the accessor over the Ui the verb speaks through.
        AccessorFactory = T.type_alias { T.proc.params(ui: Dev::Ui).returns(Dev::Plan::Accessor) }
        # Answers the terminal a drawing verb measures its glyphs on; nil off a terminal.
        GlyphProbeFactory = T.type_alias { T.proc.returns(T.nilable(Dev::Plan::GlyphProbe)) }
        # The glyph a terminal is measured by: a symbol the selector makes
        # an emoji of, as every such state glyph is.
        PROBE_GLYPH = T.let(Dev::Plan::State::Held.glyph, String)

        # Target the org plans repo instead of the enclosing project's. Shared
        # by every verb that resolves a repo, as the one flag they all list.
        # On a verb taking a `<ref>` it is sugar: a bare number is the plans
        # repo's; on a creating verb it is `--repo <plans repo>`.
        ORG_FLAG = "--org"
        ORG = Cli::Flag.new(ORG_FLAG, desc: "target the org plans repo instead of this project's").freeze

        # Where a creating verb files the issue (dev#1183): a repo of the
        # plan's other target repos, named as `owner/repo` or as the bare
        # `repo` of `repo#n`. Only the verbs that have no issue yet to name
        # take it — everything else names its repo in the ref.
        REPO_FLAG = "--repo"
        REPO = Cli::Flag.new(
          REPO_FLAG, takes_value: true,
          desc: "create the issue in this repo instead of the project's (owner/repo, or a bare repo under the default_org setting); #{ORG_FLAG} is #{REPO_FLAG} <the org plans repo>"
        ).freeze

        # Placement at creation (dev#993): the plan the issue is a sub-issue of,
        # and the issues it waits on. Shared by the verbs that create or attach
        # an issue. A ref is n, #n, owner/repo#n or an issue URL; a bare n is
        # in the repo the verb targets.
        PARENT_FLAG = "--parent"
        PARENT = Cli::Flag.new(
          PARENT_FLAG, takes_value: true, desc: "the plan to place the issue under, as a native sub-issue (n, owner/repo#n, or URL)"
        ).freeze
        BLOCKED_BY_FLAG = "--blocked-by"
        BLOCKED_BY = Cli::Flag.new(
          BLOCKED_BY_FLAG, takes_value: true, desc: "an issue this one waits on — a blocked-by edge; repeatable"
        ).freeze

        # The production factory; a constant so its wiring is testable apart
        # from any verb.
        DEFAULT_ACCESSOR_FACTORY = T.let(
          ->(ui) { Dev::Plan::Accessor.new(project_root: WorkspaceRoot.workspace, ui:) },
          AccessorFactory,
        )

        # The production probe: the process's own streams when both are a
        # terminal — not the Ui's wrapped stdout, which draws frame bars.
        DEFAULT_GLYPH_PROBE = T.let(
          lambda do
            HostProbeGuard.probe("the terminal (GlyphProbe)", inject: "glyph_probe:") do
              STDIN.tty? && STDOUT.tty? ? Dev::Plan::GlyphProbe.new(input: STDIN, output: STDOUT) : nil
            end
          end,
          GlyphProbeFactory,
        )

        sig { params(accessor_factory: AccessorFactory, glyph_probe: GlyphProbeFactory).void }
        def initialize(accessor_factory: DEFAULT_ACCESSOR_FACTORY, glyph_probe: DEFAULT_GLYPH_PROBE)
          super()
          @accessor_factory = accessor_factory
          @glyph_probe = glyph_probe
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        # plan never touches dependencies and runs headlessly from Cursor
        # hooks, where a staleness warning would only add noise.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          Dev::Plan::IssueLocks.keep_inherited(env: ENV.to_h)
          calibrate_glyphs if draws?
          accessor = @accessor_factory.call(context.ui)
          accessor.refresh_host
          perform(accessor, args)
        end

        private

        # Whether the verb draws state glyphs — a graph, a board, a build's
        # frame — and so measures the terminal first. Off by default.
        sig { overridable.returns(T::Boolean) }
        def draws?
          false
        end

        # @return [Dev::Plan::GlyphProbe, nil] the terminal to measure on
        sig { returns(T.nilable(Dev::Plan::GlyphProbe)) }
        def glyph_probe
          @glyph_probe.call
        end

        # The terminal's advance over a selector glyph, taken as the measure
        # for the run; unknown (no terminal, no answer, an answer no
        # terminal gives) leaves the default.
        sig { void }
        def calibrate_glyphs
          advance = glyph_probe&.advance(PROBE_GLYPH)
          Dev::Plan::DisplayWidth.calibrate(advance) if advance && (1..Dev::Plan::DisplayWidth::SELECTOR_DRAWN).cover?(advance)
        end

        # The verb itself, after the host refresh.
        #
        # @param accessor [Dev::Plan::Accessor] anchored at the workspace
        # @param args [Cli::ParsedArgs] the parsed args after the verb
        # @return [void]
        sig { abstract.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args); end
      end
    end
  end
end
