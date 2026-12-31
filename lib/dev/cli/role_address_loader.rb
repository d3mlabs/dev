# typed: strict
# frozen_string_literal: true

require "yaml"
require "dev/lifecycle/project_version"
require "dev/runner_role"
require "dev/runner_setup"
require "dev/value_equality"
require_relative "runner_role_parser"

module Dev
  module Cli
    # Loads the declaration a role address in the repo form names
    # (RunnerRole::Address::AtRepo): the declaring project's dev.yml, read
    # from its repo through gh at the address's ref — or, with none, at
    # the project's **series tag**, `v<major>` of the VERSION on its
    # default branch, the ref a caller workflow names —
    # parsed in the one `runner_roles:` grammar (RunnerRoleParser), its
    # entry of the address's name answered with the ref it was read at and
    # the project's version there (RunnerRole::AddressedDeclaration), for
    # the caller to bind. The pinned form reads from an archive instead
    # (RoleArchiveLoader); the two answer the same read.
    #
    # The series tag is where the released contract is: a host enrolled in
    # the role, or a repo granted its group, is held against what the
    # project shipped, not a working tree. A tag the project has not
    # released yet is refused naming the `@ref` that reads an unreleased
    # declaration. A reference to a reference is refused — a declaration
    # is where a shape is stated once.
    #
    # Two gh reads per address (VERSION, dev.yml), each file (RepoFile)
    # read once per loader however many addresses or callers ask for it
    # (#fetch), over the same Executor seam every runner-side gh read
    # rides (RunnerSetup::Executor), so tests hand a fake. The same read
    # answers every declaration a project makes at a ref (#declarations),
    # for a lint holding a reusable workflow's roles against the fleet.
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

      # One file of one repo at one ref — what a gh contents read is of,
      # and the key each read is remembered under. A nil ref is gh's
      # default: the repo's default branch (unlike an Address's nil ref,
      # which the loader resolves to the series tag before it reads).
      class RepoFile
        extend T::Sig
        include Dev::ValueEquality::Derived

        # The repo, "owner/repo".
        sig { returns(String) }
        attr_reader :repo

        # The file's path in the repo.
        sig { returns(String) }
        attr_reader :path

        # The ref read at; nil for the default branch.
        sig { returns(T.nilable(String)) }
        attr_reader :ref

        # @param repo [String] "owner/repo"
        # @param path [String] the file's path in the repo
        # @param ref [String, nil] the ref; nil for the default branch
        sig { params(repo: String, path: String, ref: T.nilable(String)).void }
        def initialize(repo:, path:, ref:)
          @repo = repo
          @path = path
          @ref = ref
          freeze
        end

        # The contents API's path for the file; the ref rides the query
        # string (`-f ref=`), so it needs no encoding here.
        #
        # @return [Array<String>] the `gh api` arguments naming the file
        sig { returns(T::Array[String]) }
        def api_args
          at = ref ? ["-f", "ref=#{ref}"] : []
          [*at, "repos/#{@repo}/contents/#{@path}"]
        end

        # @return [String] "owner/repo's path at ref", the file as a refusal names it
        sig { returns(String) }
        def to_s
          "#{@repo}'s #{@path} at #{@ref || "its default branch"}"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [@repo, @path, @ref]
        end
      end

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

      # @param executor [Dev::RunnerSetup::Executor] the gh CLI boundary (a fake in tests)
      # @param parser [RunnerRoleParser] the `runner_roles:` grammar
      sig { params(executor: Dev::RunnerSetup::Executor, parser: RunnerRoleParser).void }
      def initialize(executor: Dev::RunnerSetup::Executor.new, parser: RunnerRoleParser.new)
        @exec = executor
        @parser = parser
        # Each file read once per loader — its bytes, or nil when the repo
        # has none there: one declaration fetch per role address per run,
        # wherever it is asked from (register, status's roles at hand and
        # its recorded roles).
        @reads = T.let({}, T::Hash[RepoFile, T.nilable(String)])
      end

      # The declaration at the address, with the ref it was read at.
      #
      # @param address [Dev::RunnerRole::Address::AtRepo] the repo form: a pinned role is RoleArchiveLoader's
      # @return [Dev::RunnerRole::AddressedDeclaration]
      # @raise [NoSeriesError] no ref named, and the project keeps no semver VERSION on its default branch
      # @raise [QueryError] when the declaring repo's dev.yml cannot be read at the ref
      # @raise [RunnerRoleParser::RunnerRoleError] when that dev.yml's `runner_roles:` is malformed
      # @raise [NotDeclaredError] when it declares no role of the address's name
      sig { params(address: Dev::RunnerRole::Address::AtRepo).returns(Dev::RunnerRole::AddressedDeclaration) }
      def load(address)
        repo = address.repo
        version, ref = version_and_ref(address)
        entry = @parser.parse_all(runner_roles_block(read_dev_yml(address, ref)))[address.name]
        case entry
        when Dev::RunnerRole::Declaration
          Dev::RunnerRole::AddressedDeclaration.new(address: address, repo: repo, ref: ref, version: version, declaration: entry)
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

      # Every role a project declares at a ref — references excluded, as
      # a reference states no shape of its own. A project keeping no
      # dev.yml at the ref, or one with no `runner_roles:`, declares none.
      #
      # @param repo [String] the project's "owner/repo"
      # @param ref [String] the ref read at
      # @return [Array<Dev::RunnerRole::Declaration>] in declaration order
      # @raise [QueryError] on any failure but the file's absence
      # @raise [RunnerRoleParser::RunnerRoleError] when the dev.yml's `runner_roles:` is malformed
      sig { params(repo: String, ref: String).returns(T::Array[Dev::RunnerRole::Declaration]) }
      def declarations(repo:, ref:)
        text = fetch(RepoFile.new(repo: repo, path: DEV_YML, ref: ref))
        return [] if text.nil?

        @parser.parse_all(runner_roles_block(text)).values.grep(Dev::RunnerRole::Declaration)
      end

      private

      # The project's version the pins' series is taken from, and the ref
      # the dev.yml is read at. An address naming a ref reads both there.
      # One naming none reads at the series tag of the VERSION on the
      # default branch — the tag a release of that series moved — and
      # keeps that VERSION: the tag's shares its major, which is all a
      # pin reads, so the tag's own VERSION is not fetched.
      #
      # @param address [Dev::RunnerRole::Address::AtRepo]
      # @return [[String, nil], String] the version, the ref
      # @raise [NoSeriesError]
      sig { params(address: Dev::RunnerRole::Address::AtRepo).returns([T.nilable(String), String]) }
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
        text = fetch(RepoFile.new(repo: repo, path: VERSION_FILE, ref: ref))
        text && Lifecycle::ProjectVersion.parse(text)
      end

      # @param address [Dev::RunnerRole::Address::AtRepo]
      # @param ref [String] the ref the dev.yml is read at
      # @return [String] the file's bytes
      # @raise [QueryError]
      sig { params(address: Dev::RunnerRole::Address::AtRepo, ref: String).returns(String) }
      def read_dev_yml(address, ref)
        repo = address.repo
        text = fetch(RepoFile.new(repo: repo, path: DEV_YML, ref: ref))
        return text if text

        if address.ref
          raise QueryError, "#{repo} has no #{DEV_YML} at #{ref}, or the repo is not visible to this gh login"
        end

        raise QueryError,
          "#{repo} has no #{DEV_YML} at its series tag #{ref} — the tag follows the series' first release; an unreleased " \
            "declaration is read by ref (#{address}@main)"
      end

      # One gh read of a file, remembered for the loader's life — absence
      # included, so a file the repo has not got is asked for once too.
      #
      # @param file [RepoFile]
      # @return [String, nil] the file's bytes; nil when the repo has no such file at the ref (or is not visible)
      # @raise [QueryError] on any other failure, with gh's reason
      sig { params(file: RepoFile).returns(T.nilable(String)) }
      def fetch(file)
        @reads.fetch(file) do
          # T.unsafe: the splat's size is the file's to know (a ref or none).
          out, err, ok = @exec.capture(*T.unsafe(["gh", "api", "-X", "GET", "-H", RAW_CONTENT, *file.api_args]))
          raise QueryError, "could not read #{file}: #{err.strip}" if !ok && !err.include?(NOT_FOUND)

          @reads[file] = ok ? out : nil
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
