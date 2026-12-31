# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The commit at a node branch's head, as the rework derivation reads it
# (dev#1338): a pass's — dev's identity naming its requester and its
# driver (dev#1298) — or a hand's.
transform!(RSpock::AST::Transformation)
class Dev::Plan::HeadCommitTest < Minitest::Test
  HeadCommit = Dev::Plan::HeadCommit
  Requester = Dev::Plan::Requester
  DriverIdentity = Dev::Plan::DriverIdentity

  test "the trailers a pass commits under name its requester, every login mentioned, then its driver; the pass identity's email is git's" do
    Expect
    HeadCommit.trailer(requester: Requester.new(logins: ["JPDuchesne", "pat"]), driver: DriverIdentity.new(login: "d3mlabs-buildhost")) ==
      "Requested by @JPDuchesne, @pat\nDriver @d3mlabs-buildhost"
    HeadCommit::PASS_EMAIL == "dev@d3mlabs"
  end

  test "of reads GitHub's facts as #{label}" do
    Expect
    HeadCommit.of(login: login, name: name, email: email, message: message) == HeadCommit.new(author: author, pass: pass)

    Where
    label                                                                               | login        | name       | email             | message                                                                               | author              | pass
    "a pass's, by the driver it names"                                                  | nil          | "dev"      | "dev@d3mlabs"     | "dev plan build-node: x\n\nRequested by @JPDuchesne, @pat\nDriver @d3mlabs-buildhost" | "d3mlabs-buildhost" | true
    "a pass's, the driver's login as written"                                           | nil          | "dev"      | "dev@d3mlabs"     | "subject\n\nRequested by @JPDuchesne\nDriver @jpduchesne\n"                           | "jpduchesne"        | true
    "a pass's from before the driver trailer, by its one requester (one-release alias)" | nil          | "dev"      | "dev@d3mlabs"     | "dev plan build-node: x\n\nRequested by @JPDuchesne"                                  | "JPDuchesne"        | true
    "a pass's naming several requesters and no driver: nobody's pass"                   | nil          | "dev"      | "dev@d3mlabs"     | "subject\n\nRequested by @JPDuchesne, @pat"                                           | "dev"               | false
    "a hand's, by GitHub's login for the email"                                         | "JPDuchesne" | "JP"       | "jp@example.com"  | "fix"                                                                                 | "JPDuchesne"        | false
    "a hand's, by name under no login"                                                  | nil          | "Pat Hand" | "pat@example.com" | "fix"                                                                                 | "Pat Hand"          | false
    "dev's identity, no trailer: a snapshot's"                                          | nil          | "dev"      | "dev@d3mlabs"     | "snapshot"                                                                            | "dev"               | false
    "a hand's copying the trailers"                                                     | "pathand"    | "Pat"      | "pat@example.com" | "mine\n\nRequested by @JPDuchesne\nDriver @JPDuchesne"                                | "pathand"           | false
    "a trailer not on its own line"                                                     | nil          | "dev"      | "dev@d3mlabs"     | "Driver @JPDuchesne and @other"                                                       | "dev"               | false
  end

  test "pass_by? holds for a pass the identity drove, logins compared case apart; a hand's commit is nobody's pass" do
    Expect
    HeadCommit.new(author: "JPDuchesne", pass: true).pass_by?("jpduchesne")
    !HeadCommit.new(author: "other", pass: true).pass_by?("JPDuchesne")
    !HeadCommit.new(author: "JPDuchesne", pass: false).pass_by?("JPDuchesne")
  end

  test "to_h and from_h round-trip; a head commit is a value" do
    Given
    commit = HeadCommit.new(author: "JPDuchesne", pass: true)

    Expect
    commit.to_h == { "author" => "JPDuchesne", "pass" => true }
    HeadCommit.from_h(commit.to_h) == commit
    assert_value_semantics(
      commit,
      equal_to: HeadCommit.new(author: "JPDuchesne", pass: true),
      unequal_to: [HeadCommit.new(author: "JPDuchesne", pass: false), HeadCommit.new(author: "other", pass: true)],
    )
    assert_raises(KeyError) { HeadCommit.from_h({ "author" => "x" }) }.is_a?(KeyError)
  end
end
