# typed: strict
# frozen_string_literal: true

require "cli/ui"
require "stringio"
require "dev/terminal_owner"

module Dev
  # The UI vocabulary of dev's own output. A project command gets a
  # colored header before dev execs into it and handles its own UI from
  # there; a lifecycle verb (`release`, `deploy`) speaks this
  # vocabulary: a timed
  # **frame** around a stage; a **spin** for an action under a spinner;
  # a **step** for an action that owns the terminal; a **confirm**
  # before anything irreversible; a **choose** when the verb needs one
  # of several named things picked; **note** for a formatted line;
  # **echo** for a line another process wrote, relayed as written; and
  # **width**, how many cells a line has inside the open frames, for a
  # caller that wraps its own rows.
  #
  # The split between spin and step is the stdio contract, learned the
  # hard way: a spinner captures every Ruby-level write and
  # masks stdin while it animates, so only in-process work or a
  # captured subprocess (`Open3.capture3`, stdin supplied) may run
  # under one. A child that inherits the terminal — a `builder:` script,
  # a publisher, anything that may prompt — runs under a step: no
  # spinner, nothing captured, its lines and prompts landing as
  # written. The rule is enforced, not reviewed: a spin owns
  # the thread's terminal (TerminalOwner), and the places dev spawns
  # with inherited stdio refuse to run under it.
  #
  # The StdoutRouter — CLI::UI's Ruby-level `$stdout` writer, which
  # prefixes each line with the open frame's bar — is turned on by the
  # first frame and stays on: cli-ui cannot turn it on twice,
  # and with no frame open it prefixes nothing. It is Ruby-level: a
  # child's own lines are never prefixed, by any tier, and nothing
  # here pretends otherwise.
  #
  # Two tiers: Dev::Cli::UiImpl (TTY/CI — CLI::UI; the shell's, chosen
  # at bin/dev) and NoUi here (pipe/file/tests — the same facts as plain
  # lines, no escape codes, nobody to ask). The vocabulary lives in
  # `lib` so a feature may take `ui:` and a project script may require
  # it.
  module Ui
    extend T::Sig
    extend T::Helpers

    interface!

    # What the crossing line says before the destination.
    CROSSING_PREFIX = "→ "

    sig { abstract.params(command: String).void }
    def print_header(command); end

    # The one line about where a command or verb runs, printed only at
    # a crossing — when it leaves this machine for a build host: where it
    # went and what that host holds of the tree, `→ on ue-engine-hosted,
    # snapshot 3f2a1c9d8e7b`, `→ in snappy-linux (container), snapshot …`.
    # Dim: a note under the header, not a header. Native and host runs
    # print nothing.
    #
    # @param destination [String] the transport's name for where (Transport#destination)
    # @param workspace [String] the host's workspace as it names itself (Lifecycle::Workspace#description)
    sig { abstract.params(destination: String, workspace: String).void }
    def print_remote_crossing(destination:, workspace:); end

    # Ask for a secret at the terminal, input hidden. nil when there is
    # no terminal to ask at (a pipe, CI): the caller falls back to its
    # headless path — it never blocks on a prompt nobody will see.
    #
    # @param question [String]
    # @return [String, nil] the answer ("" when the user just pressed Enter)
    sig { abstract.params(question: String).returns(T.nilable(String)) }
    def ask_secret(question); end

    # A titled, timed frame around a stage of a verb: dev's own lines
    # inside it carry its bar (a child's do not — see above).
    #
    # @param title [String]
    # @yieldreturn the block's value, answered
    # @raise [TerminalOwner::UnderSpinnerError] under a spin
    sig { abstract.type_parameters(:T).params(title: String, block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
    def frame(title, &block); end

    # One action under a spinner: ✓ when the block returns, ✗ when it
    # raises — and the raise comes back out as itself, so the verb's
    # own failure path runs (a step that swallowed its failure once
    # cascaded a tag that never reached GitHub into a published
    # formula, v0.2.73). The block is in-process work or a captured
    # subprocess; it owns the terminal for the block, so a child with
    # inherited stdio, a prompt, a frame, a step or a spin under it is
    # refused (TerminalOwner).
    #
    # @param name [String] in the progressive: "Pushing main + tag v1.2.0"
    # @yieldreturn the block's value, answered
    # @raise [TerminalOwner::UnderSpinnerError] under a spin
    sig { abstract.type_parameters(:T).params(name: String, block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
    def spin(name, &block); end

    # One action that owns the terminal: a child with inherited stdio
    # (a `builder:` script, a publisher, `sudo`), whose lines, colors,
    # progress bars and prompts land exactly as it writes them. No
    # spinner; the name before, ✓ or ✗ after; the raise comes back out
    # as itself.
    #
    # @param name [String] in the progressive: "Packaging site-release"
    # @yieldreturn the block's value, answered
    # @raise [TerminalOwner::UnderSpinnerError] under a spin
    sig { abstract.type_parameters(:T).params(name: String, block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
    def step(name, &block); end

    # Ask yes or no at the terminal. nil when there is no terminal to
    # ask at (a pipe, CI): the caller decides what that means — a verb
    # about to do something irreversible refuses rather than assume.
    # The default is the answer offered first — no, unless the caller
    # says otherwise: every question dev asks unprompted is about
    # something it would not do unasked.
    #
    # @param question [String]
    # @param default [Boolean] the answer Enter gives
    # @return [Boolean, nil]
    # @raise [TerminalOwner::UnderSpinnerError] under a spin
    sig { abstract.params(question: String, default: T::Boolean).returns(T.nilable(T::Boolean)) }
    def confirm(question, default: false); end

    # Ask for one of several named options at the terminal, answering
    # the option picked as given. nil when there is no terminal to ask
    # at (a pipe, CI): the caller decides what that means — a verb that
    # cannot act without the pick refuses rather than guess one.
    #
    # @param question [String]
    # @param options [Array<String>] what may be picked, in the order offered; never empty
    # @return [String, nil] the option picked
    # @raise [TerminalOwner::UnderSpinnerError] under a spin
    sig { abstract.params(question: String, options: T::Array[String]).returns(T.nilable(String)) }
    def choose(question, options); end

    # One formatted line, CLI::UI's markup (`{{bold:…}}`, `{{v}}`).
    #
    # @param text [String]
    sig { abstract.params(text: String).void }
    def note(text); end

    # One line another process wrote, relayed as written: no markup is
    # read in it (a child's `{{` is its own, and cli-ui would refuse a
    # `{{word:` it does not know), and it lands under the open frame's
    # bar like a note — what a driver says for a child whose output it
    # drains through a pipe instead of handing it the terminal (dev#1152).
    #
    # @param text [String] one line, without its newline
    sig { abstract.params(text: String).void }
    def echo(text); end

    # How many cells a line may use inside the open frames: the terminal's
    # width less the frames' bars, read when asked so it follows the
    # frame depth. nil where there is no edge to wrap at — a pipe, a
    # file, a test — and a caller then wraps nothing.
    #
    # @return [Integer, nil]
    sig { abstract.returns(T.nilable(Integer)) }
    def width; end
  end

  class NoUi
    extend T::Sig
    include Ui

    # @param out [IO, StringIO, nil] where the plain lines go; nil is
    #   stdout as it stands at each write — the user's terminal. The
    #   composition root (bin/dev) is the one place that builds a NoUi with
    #   no sink; a class that speaks takes its `ui:` without a default, and
    #   a test hands it a sink it can read.
    sig { params(out: T.nilable(T.any(IO, StringIO))).void }
    def initialize(out: nil)
      @out = out
    end

    sig { override.params(command: String).void }
    def print_header(command)
      out.puts(command)
    end

    sig { override.params(destination: String, workspace: String).void }
    def print_remote_crossing(destination:, workspace:)
      out.puts("#{CROSSING_PREFIX}#{destination}, #{workspace}")
    end

    sig { override.params(question: String).returns(T.nilable(String)) }
    def ask_secret(question)
      TerminalOwner.claim!("a prompt")
      nil
    end

    sig { override.type_parameters(:T).params(title: String, block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
    def frame(title, &block)
      TerminalOwner.claim!("a frame")
      out.puts(title)
      block.call
    end

    # No spinner to animate, but the same rule: the plain tier is where
    # tests run, and a child spawned under a spin is a bug they catch.
    sig { override.type_parameters(:T).params(name: String, block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
    def spin(name, &block)
      result = TerminalOwner.spinning { block.call }
      out.puts("#{CLI::UI::Glyph::CHECK.char} #{name}")
      result
    rescue StandardError
      out.puts("#{CLI::UI::Glyph::X.char} #{name}")
      raise
    end

    sig { override.type_parameters(:T).params(name: String, block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
    def step(name, &block)
      TerminalOwner.claim!("a step")
      out.puts(name)
      result = block.call
      out.puts("#{CLI::UI::Glyph::CHECK.char} #{name}")
      result
    rescue StandardError
      out.puts("#{CLI::UI::Glyph::X.char} #{name}")
      raise
    end

    sig { override.params(question: String, default: T::Boolean).returns(T.nilable(T::Boolean)) }
    def confirm(question, default: false)
      TerminalOwner.claim!("a prompt")
      nil
    end

    sig { override.params(question: String, options: T::Array[String]).returns(T.nilable(String)) }
    def choose(question, options)
      TerminalOwner.claim!("a prompt")
      nil
    end

    sig { override.params(text: String).void }
    def note(text)
      out.puts(CLI::UI.fmt(text, enable_color: false))
    end

    sig { override.params(text: String).void }
    def echo(text)
      out.puts(text)
    end

    # A pipe or a file has no edge: nothing wraps on this tier.
    sig { override.returns(T.nilable(Integer)) }
    def width
      nil
    end

    private

    sig { returns(T.any(IO, StringIO)) }
    def out
      @out || $stdout
    end
  end
end
