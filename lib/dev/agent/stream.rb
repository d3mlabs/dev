# typed: strict
# frozen_string_literal: true

require "json"
require "stringio"
require_relative "cli_error"
require_relative "model_selection"
require_relative "permission_policy"
require_relative "run_result"

module Dev
  module Agent
    # Where a run's events go. Two renderings of the same events: the
    # NDJSON stream `--json` asks for (JsonStream) — every `session/update`
    # passed through, dev's own events interleaved, a `schema` field on
    # each line — and the terminal's (TextStream): progress on stderr, the
    # agent's final text alone on stdout, so a shell may capture it. The
    # rendering of an update into a panel or a terminal line is the
    # caller's (build-node's, ai-flow's); the stream carries the facts.
    module Stream
      extend T::Sig
      extend T::Helpers
      interface!

      # The first event: the provider, the model as resolved, the session
      # asked to resume, if any.
      #
      # @param provider [String] the catalogue name
      # @param model [ModelSelection]
      # @param resume [String, nil]
      sig { abstract.params(provider: String, model: ModelSelection, resume: T.nilable(String)).void }
      def start(provider:, model:, resume:); end

      # A `session/update` notification's params, as the agent sent them.
      #
      # @param params [Hash]
      sig { abstract.params(params: T::Hash[String, T.untyped]).void }
      def update(params); end

      # A permission request decided.
      #
      # @param decision [PermissionPolicy::Decision]
      sig { abstract.params(decision: PermissionPolicy::Decision).void }
      def decision(decision); end

      # A turn the CLI ended on a transport error, about to be resumed.
      #
      # @param failure [CliError] the line the turn ended on
      # @param attempt [Integer] which resume this is, 1-based
      # @param backoff_seconds [Integer] the wait before it
      sig { abstract.params(failure: CliError, attempt: Integer, backoff_seconds: Integer).void }
      def resume(failure:, attempt:, backoff_seconds:); end

      # A fact worth a line that is none of the above: a model default
      # passed over, a session that could not be loaded.
      #
      # @param text [String]
      sig { abstract.params(text: String).void }
      def notice(text); end

      # The run's end, completed or not.
      #
      # @param result [RunResult]
      sig { abstract.params(result: RunResult).void }
      def finish(result); end
    end

    # `--json`: one JSON object per line, each carrying SCHEMA.
    class JsonStream
      extend T::Sig
      include Stream

      # The stream's schema, on every line: a reader checks it before
      # reading anything else, and a change to the shape bumps it.
      SCHEMA = "dev.agent.stream/1"

      # @param out [IO, StringIO] where the lines go
      sig { params(out: T.any(IO, StringIO)).void }
      def initialize(out:)
        @out = out
      end

      sig { override.params(provider: String, model: ModelSelection, resume: T.nilable(String)).void }
      def start(provider:, model:, resume:)
        emit("start", "provider" => provider, "model" => model.id, "model_source" => model.source.serialize, "resume" => resume)
      end

      sig { override.params(params: T::Hash[String, T.untyped]).void }
      def update(params)
        emit("update", "update" => params)
      end

      sig { override.params(decision: PermissionPolicy::Decision).void }
      def decision(decision)
        emit("decision", "kind" => decision.kind, "title" => decision.title, "decision" => decision.word)
      end

      sig { override.params(failure: CliError, attempt: Integer, backoff_seconds: Integer).void }
      def resume(failure:, attempt:, backoff_seconds:)
        emit("resume", "attempt" => attempt, "error" => failure.to_s, "backoff_seconds" => backoff_seconds)
      end

      sig { override.params(text: String).void }
      def notice(text)
        emit("notice", "text" => text)
      end

      sig { override.params(result: RunResult).void }
      def finish(result)
        emit(
          "end",
          "session" => result.session_id, "stop_reason" => result.stop_reason, "model" => result.model,
          "resumes" => result.resumes.length, "text" => result.text,
        )
      end

      private

      # @param event [String]
      # @param fields [Hash]
      # @return [void]
      sig { params(event: String, fields: T::Hash[String, T.untyped]).void }
      def emit(event, fields)
        @out.puts(JSON.generate({ "schema" => SCHEMA, "event" => event }.merge(fields)))
        @out.flush
      end
    end

    # The terminal's: progress lines on err as they happen, the agent's
    # final text alone on out once the run ends.
    class TextStream
      extend T::Sig
      include Stream

      # The progress prefix: the verb speaking.
      PREFIX = "dev agent:"

      # @param out [IO, StringIO] the final text's sink
      # @param err [IO, StringIO] the progress lines' sink
      sig { params(out: T.any(IO, StringIO), err: T.any(IO, StringIO)).void }
      def initialize(out:, err:)
        @out = out
        @err = err
        # The line last printed per toolCallId — a later title for the
        # same call gets its own line only when it says something new.
        @tool_titles = T.let({}, T::Hash[String, String])
      end

      sig { override.params(provider: String, model: ModelSelection, resume: T.nilable(String)).void }
      def start(provider:, model:, resume:)
        line = "#{PREFIX} provider #{provider}, model #{model.label}"
        line += ", resuming session #{resume}" if resume
        @err.puts(line)
      end

      # One concise line per tool call; message chunks accumulate silently
      # (they are stream fragments — the final text carries them whole).
      # Unknown update kinds print nothing: protocol additions never break
      # a run.
      sig { override.params(params: T::Hash[String, T.untyped]).void }
      def update(params)
        update = T.let(params["update"] || {}, T::Hash[String, T.untyped])
        case update["sessionUpdate"]
        when "tool_call", "tool_call_update"
          id = update["toolCallId"].to_s
          title = truncate(update["title"].to_s)
          title = update["kind"].to_s if title.empty? && update["sessionUpdate"] == "tool_call"
          return if title.empty? || @tool_titles[id] == title

          @tool_titles[id] = title
          @err.puts("#{PREFIX} → #{title}")
        end
      end

      sig { override.params(decision: PermissionPolicy::Decision).void }
      def decision(decision)
        kind = decision.kind.empty? ? "tool" : decision.kind
        @err.puts("#{PREFIX} permission: #{decision.word} #{kind} (#{truncate(decision.title)})")
      end

      sig { override.params(failure: CliError, attempt: Integer, backoff_seconds: Integer).void }
      def resume(failure:, attempt:, backoff_seconds:)
        @err.puts("#{PREFIX} transport error (#{failure}) — resuming the turn in-session (resume #{attempt}) in #{backoff_seconds}s")
      end

      sig { override.params(text: String).void }
      def notice(text)
        @err.puts("#{PREFIX} #{text}")
      end

      sig { override.params(result: RunResult).void }
      def finish(result)
        @err.puts("#{PREFIX} session #{result.session_id}, stop #{result.stop_reason}, model #{result.model || "unreported"}, #{result.resumes.length} resume(s)")
        @out.puts(result.text) unless result.text.empty?
        @out.flush
      end

      private

      # @param text [String]
      # @param max [Integer]
      # @return [String] at most ~120 chars, ellipsized
      sig { params(text: String, max: Integer).returns(String) }
      def truncate(text, max = 120)
        text.length > max ? "#{text[0, max - 1]}…" : text
      end
    end
  end
end
