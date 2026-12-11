# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/ui"

module Dev
  # Accessor over the Credentials provider, surfaced as `dev cred get` and
  # `dev cred set` (the leaves of the `cred` group call the public verbs
  # here).
  #
  # Mirrors Dev::Deps::Accessor (`dev deps path`): it exposes an internal
  # resolution detail — here the ENV → keychain → file → prompt fallback chain —
  # to shell consumers (e.g. stage.sh) so they never reimplement credential
  # lookup or hardcode a storage backend. The payload is the value alone;
  # the prompt a first-time miss raises is the Ui's, and a
  # non-interactive miss raises the provider's MissingCredentialError, whose
  # message points at `gh secret set`.
  #
  # `set` is the write half for a consumer that holds the value already (a
  # tool that minted it, a script): the value arrives on stdin — never on
  # the command line, where `ps` and shell history would keep it — or,
  # when stdin is a terminal, through the Ui's hidden prompt. The stored
  # value is then what `get` and `resolve_run_env` answer.
  #
  # Credentials is injected (defaulting to the real provider) so tests can
  # exercise dispatch without the real storage behind it.
  class CredentialAccessor
    extend T::Sig

    class UsageError < StandardError; end

    USAGE = "usage: dev cred get <namespace> <key>"
    SET_USAGE = "usage: dev cred set <namespace> <key> < value-file  (or at a terminal: answer the hidden prompt)"

    # @param credentials [#resolve, #store] credential provider (default: Dev::Credentials)
    sig { params(credentials: T.untyped).void }
    def initialize(credentials: nil)
      @credentials = T.let(credentials || Dev::Credentials, T.untyped)
    end

    # `dev cred set <namespace> <key>`: store the value read from stdin.
    #
    # A pipe is read whole, less the one trailing newline a shell's
    # `echo` or a text editor leaves (a PEM's own line structure is kept);
    # a terminal is never read — the Ui asks for the value with input
    # hidden instead.
    #
    # @param args [Array<String>] argv after "set" — exactly a namespace and key
    # @param input [IO, StringIO] stdin: the value, or a terminal to ask at
    # @param ui [Ui] the terminal the hidden prompt goes through, and the stored note
    # @raise [UsageError] without exactly a namespace and key, or with no value to store
    sig { params(args: T::Array[String], input: T.any(IO, StringIO), ui: Ui).void }
    def set(args, input:, ui:)
      namespace, key, *extra = args
      raise UsageError, SET_USAGE unless namespace && key && extra.empty?

      value = input.tty? ? ui.ask_secret("Paste the #{namespace} #{key}") : input.read&.chomp
      raise UsageError, "no value for #{namespace} #{key}: pipe it on stdin\n#{SET_USAGE}" if value.nil? || value.empty?

      @credentials.store(namespace, key, value)
      ui.note("{{v}} #{namespace} #{key} stored")
    end

    # `dev cred get <namespace> <key>`: print the resolved value.
    #
    # @param args [Array<String>] argv after "get" — exactly a namespace and key
    # @param ui [Ui] the terminal a first-time miss is onboarded at
    # @param out  [IO, StringIO] output stream
    # @raise [UsageError] without exactly a namespace and key
    sig { params(args: T::Array[String], ui: Ui, out: T.any(IO, StringIO)).void }
    def get(args, ui:, out: $stdout)
      namespace, key, *extra = args
      raise UsageError, USAGE unless namespace && key && extra.empty?

      out.puts @credentials.resolve(
        namespace: namespace,
        key: key,
        env_var: default_env_var(namespace, key),
        prompt_label: "#{namespace} #{key}",
        ui: ui,
      )
    end

    private

    # Conventional ENV override name for a credential, so `NAMESPACE_KEY=…`
    # overrides the stored value (matching how build_args use the arg name).
    #
    # @param namespace [String]
    # @param key [String]
    # @return [String]
    sig { params(namespace: String, key: String).returns(String) }
    def default_env_var(namespace, key)
      "#{namespace}_#{key}".upcase.gsub(/[^A-Z0-9]+/, "_")
    end
  end
end
