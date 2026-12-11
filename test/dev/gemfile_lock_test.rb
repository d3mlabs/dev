# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/gemfile_lock"

transform!(RSpock::AST::Transformation)
class Dev::GemfileLockTest < Minitest::Test
  # dev's own lock shape: the project's gem under `remote: .` with its
  # dependencies six spaces in, a sibling gem at the same number that must
  # never be touched, and bundler's CHECKSUMS section naming every gem a
  # second time — the path gem without a digest.
  LOCK = <<~LOCK
    PATH
      remote: .
      specs:
        dev (1.1.0)
          cli-ui (~> 2.0)
          sorbet-runtime (~> 0.6)

    GEM
      remote: https://rubygems.org/
      specs:
        other (1.1.0)
        cli-ui (2.7.0)

    CHECKSUMS
      cli-ui (2.7.0) sha256=e36147f2e8088796b996f0560f577bd1599f2b6aa3c374fe09fff59af5589c35
      dev (1.1.0)
      other (1.1.0) sha256=0000000000000000000000000000000000000000000000000000000000000000
  LOCK

  NO_PATH_SECTION = LOCK.sub(/\APATH.*?\n\n/m, "")
  NO_CHECKSUMS = LOCK.sub(/\n\nCHECKSUMS\n.*\z/m, "\n")

  # Gem mode's shapes (dev#941): two gems at the root sharing one PATH
  # block, a nested gem under its own `remote: gems/b`, and a sibling
  # checkout at `../x` that is not the project's.
  MANY = <<~LOCK
    PATH
      remote: .
      specs:
        ast_transform (1.1.0)
          parser (~> 3.0)
        rspock (1.1.0)
          ast_transform (= 1.1.0)

    PATH
      remote: gems/b
      specs:
        b (1.1.0)

    PATH
      remote: ../x
      specs:
        x (1.1.0)

    GEM
      remote: https://rubygems.org/
      specs:
        parser (3.3.0)

    CHECKSUMS
      ast_transform (1.1.0)
      b (1.1.0)
      parser (3.3.0) sha256=e36147f2e8088796b996f0560f577bd1599f2b6aa3c374fe09fff59af5589c35
      rspock (1.1.0)
      x (1.1.0)
  LOCK

  OWN = Dev::GemfileLock::OwnGem

  test "the own gems are the specs under every PATH block inside the project — `remote: .` or a nested directory, never a sibling checkout — each with its version: #{what}" do
    Expect
    Dev::GemfileLock.new(text).own_gems == gems

    Where
    what                    | text            | gems
    "one gem at the root"   | LOCK            | [OWN.new(name: "dev", version: "1.1.0")]
    "without CHECKSUMS"     | NO_CHECKSUMS    | [OWN.new(name: "dev", version: "1.1.0")]
    "no path gem"           | NO_PATH_SECTION | []
    "two at the root, one nested, a sibling" | MANY | [OWN.new(name: "ast_transform", version: "1.1.0"), OWN.new(name: "rspock", version: "1.1.0"), OWN.new(name: "b", version: "1.1.0")]
  end

  test "own_version is the own gems' version, the project's one VERSION mirrored; nil without an own gem" do
    Expect
    Dev::GemfileLock.new(text).own_version == version

    Where
    text            | version
    LOCK            | "1.1.0"
    MANY            | "1.1.0"
    NO_PATH_SECTION | nil
  end

  test "with_own_version moves every own gem at the version from: its spec line and its CHECKSUMS entry, and nothing else — #{what}" do
    Expect "the own gems' lines moved where present; a dependency's constraint, a sibling checkout's and a remote gem's at the same number did not"
    Dev::GemfileLock.new(text).with_own_version("1.2.0", from: "1.1.0") == expected

    Where
    what                 | text         | expected
    "bundler ≥ 2.6"      | LOCK         | LOCK.gsub("dev (1.1.0)", "dev (1.2.0)")
    "without CHECKSUMS"  | NO_CHECKSUMS | NO_CHECKSUMS.gsub("dev (1.1.0)", "dev (1.2.0)")
    "gem mode's shapes"  | MANY         | MANY.gsub(/^(    |  )(ast_transform|rspock|b) \(1\.1\.0\)$/) { "#{$1}#{$2} (1.2.0)" }
  end

  test "with_own_version on a lock with no own gem at that version is refused: there is nothing of the project's to move — #{what}" do
    When
    Dev::GemfileLock.new(text).with_own_version("1.2.0", from:)

    Then
    raises(Dev::GemfileLock::NoOwnGemError)

    Where
    what                 | text            | from
    "no path gem"        | NO_PATH_SECTION | "1.1.0"
    "another version"    | LOCK            | "1.0.0"
  end

  test "without_own_version is the same text for two locks that differ only in the own gems' versions (dev#527): #{what}" do
    Expect
    Dev::GemfileLock.new(text).without_own_version == Dev::GemfileLock.new(bumped).without_own_version

    Where
    what                | text | bumped
    "one gem"           | LOCK | LOCK.gsub("dev (1.1.0)", "dev (1.2.0)")
    "gem mode's shapes" | MANY | MANY.gsub(/^(    |  )(ast_transform|rspock|b) \(1\.1\.0\)$/) { "#{$1}#{$2} (1.2.0)" }
  end

  test "without_own_version still tells two locks apart that differ anywhere else — #{what}" do
    Expect
    Dev::GemfileLock.new(LOCK).without_own_version != Dev::GemfileLock.new(changed).without_own_version

    Where
    what                                  | changed
    "a sibling gem at the same number"    | LOCK.sub("other (1.1.0)\n    cli-ui", "other (1.2.0)\n    cli-ui")
    "a dependency of the own gem"         | LOCK.sub("cli-ui (~> 2.0)", "cli-ui (~> 3.0)")
    "a locked gem's version"              | LOCK.gsub("cli-ui (2.7.0)", "cli-ui (2.8.0)")
    "the own gem renamed"                 | LOCK.gsub("dev (1.1.0)", "dev2 (1.1.0)")
  end

  test "without_own_version still tells a sibling checkout's version apart: it is not the project's" do
    Expect
    Dev::GemfileLock.new(MANY).without_own_version != Dev::GemfileLock.new(MANY.sub("x (1.1.0)\n\nGEM", "x (1.2.0)\n\nGEM")).without_own_version
  end

  test "without_own_version of a lock with no own gem is the lock" do
    Expect
    Dev::GemfileLock.new(NO_PATH_SECTION).without_own_version == NO_PATH_SECTION
  end
end
