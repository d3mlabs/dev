# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/credential_accessor"
require "support/recording_ui"
require "support/answering_ui"
require "stringio"

# A stand-in credential provider capturing the resolve arguments, so the
# accessor's dispatch + ENV-var derivation are tested without the real
# provider's storage behind it.
class FakeCredentials
  attr_reader :last_resolve, :stored

  def initialize(value:)
    @value = value
    @last_resolve = nil
    @stored = []
  end

  def resolve(namespace:, key:, env_var:, prompt_label:, ui:, create_url: nil)
    @last_resolve = { namespace:, key:, env_var:, prompt_label:, ui:, create_url: }
    @value
  end

  def store(namespace, key, value)
    @stored << [namespace, key, value]
  end
end unless defined?(FakeCredentials)

# Stdin with a terminal behind it, as far as the accessor can tell. Empty,
# so an accessor that read it instead of asking would store nothing.
class TtyInput < StringIO
  def tty?
    true
  end
end unless defined?(TtyInput)

transform!(RSpock::AST::Transformation)
class Dev::CredentialAccessorTest < Minitest::Test
  test "cred get resolves the namespace/key and prints the value" do
    Given "an accessor over a provider that returns a value"
    creds = FakeCredentials.new(value: "s3cr3t")
    accessor = Dev::CredentialAccessor.new(credentials: creds)
    out = StringIO.new
    ui = RecordingUi.new

    When "getting a credential"
    accessor.get(["staging", "ssh_key"], ui: ui, out: out)

    Then "the value is the whole payload, the provider was asked for that namespace/key, and handed the Ui to prompt at"
    out.string == "s3cr3t\n"
    ui.rows == []
    creds.last_resolve[:namespace] == "staging"
    creds.last_resolve[:key] == "ssh_key"
    creds.last_resolve[:ui].equal?(ui)

    Cleanup
    nil
  end

  test "cred get derives the conventional ENV override name" do
    Given "an accessor over a recording provider"
    creds = FakeCredentials.new(value: "v")
    accessor = Dev::CredentialAccessor.new(credentials: creds)

    When "getting a credential whose key has separators"
    accessor.get(["wwise", "token"], ui: RecordingUi.new, out: StringIO.new)

    Then "the env_var is the upcased namespace_key"
    creds.last_resolve[:env_var] == "WWISE_TOKEN"

    Cleanup
    nil
  end

  test "cred get with trailing arguments raises UsageError" do
    Given "an accessor"
    accessor = Dev::CredentialAccessor.new(credentials: FakeCredentials.new(value: "v"))

    When "getting with an extra argument"
    accessor.get(["staging", "ssh_key", "junk"], ui: RecordingUi.new, out: StringIO.new)

    Then
    raises Dev::CredentialAccessor::UsageError

    Cleanup
    nil
  end

  test "cred get without a key raises UsageError" do
    Given "an accessor"
    accessor = Dev::CredentialAccessor.new(credentials: FakeCredentials.new(value: "v"))

    When "getting with a namespace but no key"
    accessor.get(["staging"], ui: RecordingUi.new, out: StringIO.new)

    Then
    raises Dev::CredentialAccessor::UsageError

    Cleanup
    nil
  end

  test "cred set stores what is piped on stdin, less the one trailing newline a shell adds" do
    Given "an accessor over a recording provider and a piped value"
    creds = FakeCredentials.new(value: nil)
    accessor = Dev::CredentialAccessor.new(credentials: creds)
    ui = RecordingUi.new

    When "setting a credential from the pipe"
    accessor.set(["ai-flow", "cursor_api_key"], input: StringIO.new("s3cr3t\n"), ui: ui)

    Then "the provider stored the value as given, and the value itself was never said"
    creds.stored == [["ai-flow", "cursor_api_key", "s3cr3t"]]
    ui.rows == [[:note, "{{v}} ai-flow cursor_api_key stored", 0]]
    !ui.out_text.include?("s3cr3t")

    Cleanup
    nil
  end

  test "cred set keeps a multi-line value whole — a PEM's inner newlines and its final one" do
    Given "an accessor over a recording provider and a PEM on stdin"
    creds = FakeCredentials.new(value: nil)
    accessor = Dev::CredentialAccessor.new(credentials: creds)
    pem = "-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----\n"

    When "setting it"
    accessor.set(["ai-flow", "app/jp/private_key"], input: StringIO.new(pem), ui: RecordingUi.new)

    Then "only the shell's trailing newline is gone"
    creds.stored == [["ai-flow", "app/jp/private_key", pem.chomp]]

    Cleanup
    nil
  end

  test "cred set at a terminal asks for the value hidden instead of reading stdin" do
    Given "an accessor, a terminal on stdin, and a Ui that answers the hidden prompt"
    creds = FakeCredentials.new(value: nil)
    accessor = Dev::CredentialAccessor.new(credentials: creds)
    ui = AnsweringUi.new(secret: "typed")

    When "setting a credential interactively"
    accessor.set(["wwise", "token"], input: TtyInput.new, ui: ui)

    Then "the question named the credential and the answer was stored"
    ui.secrets_asked == ["Paste the wwise token"]
    creds.stored == [["wwise", "token", "typed"]]

    Cleanup
    nil
  end

  test "cred set with nothing on stdin raises UsageError naming the pipe, and stores nothing" do
    Given "an accessor and an empty pipe"
    creds = FakeCredentials.new(value: nil)
    accessor = Dev::CredentialAccessor.new(credentials: creds)

    When "setting from the empty pipe"
    accessor.set(["wwise", "token"], input: StringIO.new(""), ui: RecordingUi.new)

    Then
    error = raises Dev::CredentialAccessor::UsageError
    error.message.include?("stdin")
    creds.stored == []

    Cleanup
    nil
  end

  test "cred set without a key raises UsageError" do
    Given "an accessor"
    accessor = Dev::CredentialAccessor.new(credentials: FakeCredentials.new(value: nil))

    When "setting with a namespace but no key"
    accessor.set(["wwise"], input: StringIO.new("v\n"), ui: RecordingUi.new)

    Then
    raises Dev::CredentialAccessor::UsageError

    Cleanup
    nil
  end
end
