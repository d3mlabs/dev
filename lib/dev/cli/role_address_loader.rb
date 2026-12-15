# typed: strict
# frozen_string_literal: true

require "yaml"
require "dev/lifecycle/project_version"
require "dev/runner_role"
require "dev/runner_setup"
require_relative "runner_role_parser"

module Dev
  module Cli
    # Loads the declaration a role address names (RunnerRole::Address):
    # the declaring project's dev.yml, read from its repo through gh at the
    # address's ref — or, with none, at the project's **series tag**,
    # `v<major>` of the VERSION on its default branch, the ref the role's
    # group pins its workflows at — parsed in the one `runner_roles:`
    # grammar (RunnerRoleParser), its entry of the address's name answered
    # with the ref it was read at and the project's version there
    # (RunnerRole::AddressedDeclaration), for the caller to bind.
    #
    # The series tag is where the released contract is: a host enrolled in
    # the role, or a repo granted its group, is held against what the
    # project shipped, not a working tree. A tag the project has not
    # released yet is refused naming the `@ref` that reads an unreleased
    # declaration. A reference to a reference is refused — a declaration
    # is where a shape is stated once.
    #
    # Two gh reads per address (VERSION, dev.yml), each file read once per
    # loader however many addresses or callers ask for it (#fetch), over
    # the same Executor seam every runner-side gh read rides
    # (RunnerSetup::Executor), so tests hand a fake.
    class RoleAddressLoader
      extend T::Sig

      # gh could not read a file of the declaring repo at the ref — not
      # there, not visible to this login, or gh refused.
      class QueryError < RuntimeError; end

      # The declaring project keeps no semver VERSION on its default
      # branch, so it has no series tag to read the role at.
      class NoSeriesError < RuntimeError; end

      # The declaring project's dev.yml at the ref states no declaration
      # of the role's name: none, or a reference in its turn.
      class NotDeclaredError < RuntimeError; end

      # The declaring project's file the role is read from.
      DEV_YML = "dev.yml"

      # The file the series tag is taken from.
      VERSION_FILE = Lifecycle::ProjectVersion::FILE_NAME

      # The contents API's media type for the file's bytes, not its JSON envelope.
      RAW_CONTENT = "Accept: application/vnd.github.raw"

      # The key of the block the declaration lives under.
      RUNNER_ROLES_KEY = "runner_roles"

      # What gh says of a file or ref that is not there.
      NOT_FOUND = "HTTP 404"

      # A gh read's answer: stdout, stderr, success.
      Read = T.type_alias { [String, String, T::Boolean] }

      # @param executor [#capture] the gh CLI boundary (injectable for tests)
      # @param parser [RunnerRoleParser] the `runner_roles:` grammar
      sig { params(executor: T.untyped, parser: RunnerRoleParser).void }
      def initialize(executor: Dev::RunnerSetup::Executor.new, parser: RunnerRoleParser.new)
        @exec = executor
        @parser = parser
        # Each file of each repo at each ref, read once per loader: one
        # declaration fetch per role address per run, wherever it is asked
        # from (register, status's roles at hand and its recorded roles).
        @reads = T.let({}, T::Hash[[String, String, T.nilable(String)], Read])
      end

      # The declaration at the address, with the ref it was read at.
      #
      # @param address [Dev::RunnerRole::Address]
      # @return [Dev::RunnerRole::AddressedDeclaration]
      # @raise [NoSeriesError] no ref named, and the project keeps no semver VERSION on its default branch
      # @raise [QueryError] when the declaring repo's dev.yml cannot be read at the ref
      # @raise [RunnerRoleParser::RunnerRoleError] when that dev.yml's `runner_roles:` is malformed
      # @raise [NotDeclaredError] when it declares no role of the address's name
      sig { params(address: Dev::RunnerRole::Address).returns(Dev::RunnerRole::AddressedDeclaration) }
      def load(address)
        repo = address.repo
        version, ref = version_and_ref(address)
        entry = @parser.parse_all(runner_roles_block(read_dev_yml(address, ref)))[address.name]
        case entry
        when Dev::RunnerRole::Declaration
          Dev::RunnerRole::AddressedDeclaration.new(address: address, ref: ref, version: version, declaration: entry)
        when Dev::RunnerRole::Reference
          raise NotDeclaredError,
            "runner role '#{address.name}' is not declared by #{repo}: its #{DEV_YML} at #{ref} references it in turn " \
              "(from #{entry.declaring_repo}) — address the project that declares the role: #{entry.address}"
        else
          raise NotDeclaredError,
            "#{repo}'s #{DEV_YML} at #{ref} declares no runner role '#{address.name}' — check the name against its " \
              "`#{RUNNER_ROLES_KEY}:`#{" at that ref" if address.ref}"
        end
      end

      private

      # The project's version the pins' series is taken from, and the ref
      # the dev.yml is read at. An address naming a ref reads both there.
      # One naming none reads at the series tag of the VERSION on the
      # default branch — the tag a release of that series moved — and
      # keeps that VERSION: the tag's shares its major, which is all a
      # pin reads, so the tag's own VERSION is not fetched.
      #
      # @param address [Dev::RunnerRole::Address]
      # @return [[String, nil], String] the version, the ref
      # @raise [NoSeriesError]
      sig { params(address: Dev::RunnerRole::Address).returns([T.nilable(String), String]) }
      def version_and_ref(address)
        ref = address.ref
        return [read_version(address.repo, ref), ref] if ref

        version = read_version(address.repo, nil)
        if version.nil?
          raise NoSeriesError,
            "#{address.repo} keeps no #{VERSION_FILE} on its default branch (or the repo is not visible to this gh login), " \
              "so it has no series tag to read runner role '#{address.name}' at — name the ref: #{address}@<ref>"
        end

        [version, Lifecycle::ProjectVersion.series_tag(version)]
      rescue Lifecycle::ProjectVersion::NotSemverError => e
        raise NoSeriesError,
          "#{address.repo}'s #{VERSION_FILE} on its default branch names no series (#{e.message}), so there is no series tag " \
            "to read runner role '#{address.name}' at — name the ref: #{address}@<ref>"
      end

      # @param repo [String] the declaring project's "owner/repo"
      # @param ref [String, nil] the ref; nil for the default branch
      # @return [String, nil] the VERSION's first line; nil when the project keeps none there
      # @raise [QueryError] on any failure but the file's absence
      sig { params(repo: String, ref: T.nilable(String)).returns(T.nilable(String)) }
      def read_version(repo, ref)
        out, err, ok = fetch(repo, VERSION_FILE, ref)
        return Lifecycle::ProjectVersion.parse(out) if ok
        return nil if err.include?(NOT_FOUND)

        raise QueryError, "could not read #{repo}'s #{VERSION_FILE} at #{ref || "its default branch"}: #{err.strip}"
      end

      # @param address [Dev::RunnerRole::Address]
      # @param ref [String] the ref the dev.yml is read at
      # @return [String] the file's bytes
      # @raise [QueryError]
      sig { params(address: Dev::RunnerRole::Address, ref: String).returns(String) }
      def read_dev_yml(address, ref)
        repo = address.repo
        out, err, ok = fetch(repo, DEV_YML, ref)
        return out if ok

        if err.include?(NOT_FOUND)
          if address.ref
            raise QueryError, "#{repo} has no #{DEV_YML} at #{ref}, or the repo is not visible to this gh login"
          end

          raise QueryError,
            "#{repo} has no #{DEV_YML} at its series tag #{ref} — the tag follows the series' first release; an unreleased " \
              "declaration is read by ref (#{address}@main)"
        end

        raise QueryError, "could not read #{repo}'s #{DEV_YML} at #{ref}: #{err.strip}"
      end

      # One gh read of a file at a ref, remembered for the loader's life.
      #
      # @param repo [String]
      # @param path [String] the file in the repo
      # @param ref [String, nil] nil for the default branch
      # @return [Read]
      sig { params(repo: String, path: String, ref: T.nilable(String)).returns(Read) }
      def fetch(repo, path, ref)
        @reads[[repo, path, ref]] ||= begin
          # `-f` on a GET rides the query string, so the ref needs no encoding here.
          at = ref ? ["-f", "ref=#{ref}"] : []
          out, err, ok = @exec.capture("gh", "api", "-X", "GET", "-H", RAW_CONTENT, *at, "repos/#{repo}/contents/#{path}")
          [out, err, ok]
        end
      end

      # @param text [String] a dev.yml's bytes
      # @return [Object, nil] its `runner_roles:` value as YAML delivered it; nil when the document is not a mapping
      sig { params(text: String).returns(T.untyped) }
      def runner_roles_block(text)
        yaml = YAML.safe_load(text)
        yaml.is_a?(Hash) ? yaml[RUNNER_ROLES_KEY] : nil
      end
    end
  end
end
