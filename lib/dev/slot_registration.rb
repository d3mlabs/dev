# typed: strict
# frozen_string_literal: true

require "json"
require "dev/runner_role"
require "dev/runner_setup"
require "dev/value_equality"
require "dev/version"

module Dev
  # The `dev runner register` run that enrolled a slot: the checkout it
  # ran from, the repo it resolved, the flags that select the family
  # (`--org`, `--role`, `--repo`), where the role is declared and the ref
  # it was read at, the confined identity when the role has one, and the
  # dev it ran under. Written by register into each slot dir it enrolls or
  # amends (FILE, beside config.sh's `.runner`), read by `dev runner
  # status` (dev#959).
  #
  # Enrollment state stays inspected, never recorded (RunnerDiscovery):
  # a slot's scope, name and pool are config.sh's record, its role is
  # read from that pool and GitHub's labels. The registration is the one
  # thing nothing on the host or at GitHub can re-derive — which checkout
  # declared the role, under which flags — and it is exactly what a
  # remedy needs to name: `re-run \`dev runner register --role agent\`
  # from /home/jp/src/ai-flow`. The role's address, the ref read
  # (RunnerRole::Address) and the declaring project's version there name
  # the declaration the slot was enrolled against — the released contract
  # at the project's series tag — so a host is held against it wherever
  # status runs, and when the tag has since moved, status can say from
  # which version to which (RunnerFamily#declaration_drift); a role's
  # record that names no address (#role_without_address?) is the shape
  # dev wrote before it kept one, and is drift register rewrites — unless
  # the role is dev's builtin agent (#agent?), declared nowhere, whose
  # record names it as `--role agent` did and no address, as a build
  # host's names none. The
  # confined identity (`confined_as`) says the slot's work step is confined and as whom —
  # one name on every host (RunnerRole::Confinement::USER), kept in the
  # record so a job's `--check`, which holds no declaration, still knows
  # whose host facts to read, and so a record from before the rule reads
  # as the drift it is; the dev version so a red fact after a dev release
  # says which register made the host.
  class SlotRegistration < T::Struct
    extend T::Sig
    include Dev::ValueEquality::Derived

    # The record's name in a slot dir.
    FILE = ".dev-registration"

    # Absolute path of the checkout register ran in; nil when it ran in none.
    const :checkout, T.nilable(String)

    # "owner/repo" register resolved: the checkout's, or `--repo`'s.
    const :repo, String

    # Whether the family is enrolled at the repo's org: derived from the
    # role's declaration (a grouped role is), or `--org` for a build host.
    const :org, T::Boolean

    # `--role` as typed — a name, or an address; `agent` for the builtin
    # agent; nil for a build host.
    const :role, T.nilable(String)

    # Whether `--repo` named the repo (the remedy must repeat it).
    const :repo_given, T::Boolean

    # The OS user the role's confined work step runs as —
    # RunnerRole::Confinement::USER as register writes it, what the
    # service env names (JobIdentity::AGENT_USER_ENV), and on a Linux host
    # whose checkout pins an image the name the in-container identity goes
    # by; nil for a role that is not confined. A record naming another
    # user is drift `dev runner status` reports.
    const :confined_as, T.nilable(String)

    # The dev that made the registration.
    const :dev_version, String

    # Where the role is declared, `owner/repo:name` (no ref: the ref read
    # is `role_ref`); nil for a builtin, declared nowhere — and in a
    # role's record from before dev kept it (#role_without_address?).
    const :role_address, T.nilable(RunnerRole::Address), default: nil

    # The ref the declaration was read at (the project's series tag; for
    # a reference, the series the checkout's lock pins the project at; or
    # the `@ref` typed); nil when it was read from the checkout's tree.
    const :role_ref, T.nilable(String), default: nil

    # The declaring project's VERSION at the ref read
    # (RunnerRole::AddressedDeclaration#version; the tree's for a
    # declaration read from the checkout): what the slot was registered
    # against, which `dev runner status` names beside what the series
    # reads now (RunnerFamily#declaration_drift). nil for a build host, a
    # project keeping no VERSION, and a record from before it was kept —
    # which reads as an unrecorded version, not as drift.
    const :role_version, T.nilable(String), default: nil

    # The fleet that holds the slot (plans#105): the fleet repo,
    # "owner/repo", whose plan `dev runner apply` enrolled or last
    # stamped it under, and the generation — the fleet's version — of
    # that plan. Both nil for a slot a human's `register` made, which no
    # fleet declares; `dev runner status` names a slot's fleet and
    # generation per family (`fleet: d3mlabs/fleet@2.4.0`), and reads a
    # family without one on a host the fleet deployed as drift.
    const :fleet, T.nilable(String), default: nil
    const :generation, T.nilable(String), default: nil

    # The record's key for the confined identity.
    CONFINED_AS_KEY = "confined_as"

    # The verb that remakes a fleet's slot.
    APPLY = "dev runner apply"

    # The verb that remakes a fleet's management slot (dev#1208).
    JOIN = "dev runner join"

    # How a fleet record with no generation reads.
    UNRECORDED_GENERATION = "an unrecorded generation"

    class << self
      extend T::Sig

      # The registration a slot dir records; nil when the dir has none, or
      # what is there is not one (a slot enrolled before the record, or a
      # file something else wrote). A record from before the role address
      # or the role version was kept reads with none (#role_without_address?
      # for the address); one from before the confined identity's key was
      # `confined_as` reads with no identity — the address and the identity
      # are the drift status reports, and the next register rewrites the
      # record whole.
      #
      # @param runner_dir [String]
      # @return [SlotRegistration, nil]
      sig { params(runner_dir: String).returns(T.nilable(SlotRegistration)) }
      def read(runner_dir)
        record = JSON.parse(File.read(File.join(runner_dir, FILE)))
        return nil unless record.is_a?(Hash) && record["repo"].is_a?(String) && record["dev_version"].is_a?(String)

        address = record["role_address"]
        new(
          checkout: record["checkout"]&.to_s,
          repo: record.fetch("repo"),
          org: record["org"] == true,
          role: record["role"]&.to_s,
          repo_given: record["repo_given"] == true,
          confined_as: record[CONFINED_AS_KEY]&.to_s,
          dev_version: record.fetch("dev_version"),
          role_address: address.is_a?(String) ? RunnerRole::Address.parse(address) : nil,
          role_ref: record["role_ref"]&.to_s,
          role_version: record["role_version"]&.to_s,
          fleet: record["fleet"]&.to_s,
          generation: record["generation"]&.to_s,
        )
      rescue JSON::ParserError, Errno::ENOENT, Errno::EACCES, RunnerRole::Address::MalformedAddressError
        nil
      end
    end

    # The run that makes the family. For a slot a fleet holds, `dev
    # runner apply` of the fleet's plan: `register` reads no pinned role,
    # so the plan is the one way to remake it. Else the register run: the
    # flags that select it
    # and nothing that defaults from what is enrolled (`--slots`, names,
    # dirs). A role is spelled in the address form whatever `--role`
    # typed (#role_spelling), so the run reads the released declaration
    # and needs no `runner_roles:` entry in any checkout; a lane at a repo
    # other than the declaring one names its repo (`--repo`), since an
    # address alone registers the declaring project's own pool. A role's
    # scope is its declaration's, so `--org` is spelled only where it
    # decides something: a builtin's pool. A builtin's labels are not the
    # record's — GitHub's, read live — so the agent's run spells
    # `--labels` for the operator to fill, as a build host's run leaves
    # its `--labels` to the same reading. A `--repo` recorded beside
    # an org scope admitted that repo to the pool (the spelling before
    # `dev runner grant`); the family it made is the pool's, re-registered
    # without it — the access is grant's.
    #
    # @return [String]
    sig { returns(String) }
    def command
      return "#{JOIN} #{fleet} --as <name>" if management?
      return APPLY if fleet

      flags = []
      flags << "--org" if org && builtin?
      flags << "--role #{role_spelling}" if role
      flags << "--labels <labels>" if agent?
      flags << "--repo #{repo}" if names_repo?
      (["dev runner register"] + flags).join(" ")
    end

    # Whether the run enrolled a build host: `--role` named nothing, so
    # the slots are the repo's own runner (or a human's pool) — the family
    # whose `_work` tree is the build cache (RunnerWorkTree).
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def build_host?
      role.nil?
    end

    # Whether the run enrolled dev's builtin agent: `--role agent` with
    # no address to keep, the role being declared nowhere
    # (RunnerRole.agent). A record of that shape from before the builtin
    # existed named a checkout's own `agent` — a name no dev.yml may
    # declare since — and reads as the builtin.
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def agent?
      role == RunnerRole::AGENT_NAME && role_address.nil?
    end

    # Whether the run enrolled one of dev's builtins (RunnerRole#builtin?).
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def builtin?
      build_host? || agent?
    end

    # Whether the run was `dev runner join`: the slot is the fleet's
    # management slot (RunnerRole::MANAGEMENT_NAME, dev#1208), the record
    # naming the fleet it joined and a role with no address — the role is
    # declared nowhere, as a builtin's is.
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def management?
      role == RunnerRole::MANAGEMENT_NAME && role_address.nil? && !fleet.nil?
    end

    # The name of the role the run enrolled, read offline from the record
    # alone: the address's when one is kept, else `--role` as typed (a
    # bare name, or an address a record from before the address was kept
    # spells), else the build host's. The role segment of the slot's
    # family id (RunnerFamily::Id) when GitHub is not asked.
    #
    # @return [String]
    sig { returns(String) }
    def role_name
      address = role_address
      return address.name if address

      typed = role
      return RunnerRole::BUILD_HOST_NAME if typed.nil?

      RunnerRole::Address.spelled?(typed) ? RunnerRole::Address.parse(typed).name : typed
    rescue RunnerRole::Address::MalformedAddressError
      T.must(typed)
    end

    # The remedy a drifted fact names: the command and where to run it.
    # A pool's run reads nothing from a checkout — the role by its
    # address, a human's pool by its flags — so it is from any directory;
    # a role's record without an address (#role_without_address?) is the
    # exception, its name resolved by the checkout alone. A lane or a
    # build host registered from a checkout keeps the checkout: its
    # engine and image pins are the slot's (a Linux host's in-container
    # identity is read from them), and a bare build host reads its label
    # there. For a fleet's slot, the fleet's plan at the
    # generation recorded.
    #
    # @return [String]
    sig { returns(String) }
    def remedy
      return "re-run `#{command}` on this host" if management?
      return "re-run `#{command} <archive>` with #{fleet_generation}'s plan" if fleet

      place = org && !role_without_address? ? nil : checkout
      "re-run `#{command}` from #{place || "any directory"}"
    end

    # Whether the record names a role but not where it is declared: the
    # shape dev wrote before it kept the address (plans#95), when a role
    # was known by `--role` as typed and the checkout alone. Such a record
    # no longer says which declaration the slot was enrolled against, so
    # status reads no role from it and reports the slot as drift, the
    # recorded run its remedy — register rewrites the record with the
    # address. A builtin has no address to miss: a build host names no
    # role, the agent (#agent?) is declared nowhere — nor is a fleet's
    # management slot's role (#management?).
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def role_without_address?
      !builtin? && !management? && role_address.nil?
    end

    # The fleet and generation the record names, `<owner/fleet>@<generation>`;
    # nil for a slot no fleet holds. A record naming a fleet but no
    # generation — none is written — reads the generation as unrecorded.
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    def fleet_generation
      fleet && "#{fleet}@#{generation || UNRECORDED_GENERATION}"
    end

    # The record as a fleet's apply leaves it: the same run, held by the
    # fleet at the generation applied.
    #
    # @param fleet [String] the fleet repo, "owner/repo"
    # @param generation [String] the plan's generation: the fleet's version
    # @return [SlotRegistration]
    sig { params(fleet: String, generation: String).returns(SlotRegistration) }
    def held_by(fleet:, generation:)
      with(fleet: fleet, generation: generation)
    end

    # Which dev made the host, when it is not the one reading it — the
    # sentence that tells a posture change in a dev release from a host
    # that drifted on its own; nil when the two agree.
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    def registered_under
      return nil if dev_version == Dev::Version.current

      "registered under dev #{dev_version} (this is #{Dev::Version.current})"
    end

    # The record as written.
    #
    # @return [String]
    sig { returns(String) }
    def to_json
      JSON.pretty_generate(
        "checkout" => checkout, "repo" => repo, "org" => org, "role" => role, "repo_given" => repo_given,
        CONFINED_AS_KEY => confined_as, "dev_version" => dev_version,
        "role_address" => role_address&.to_s, "role_ref" => role_ref, "role_version" => role_version,
        "fleet" => fleet, "generation" => generation,
      ) + "\n"
    end

    # @return [Array] the members that constitute identity
    sig { override.returns(T::Array[T.anything]) }
    def equality_members
      [checkout, repo, org, role, repo_given, confined_as, dev_version, role_address, role_ref, role_version, fleet, generation]
    end

    # Writes a registration into a slot dir: with the operator's own
    # hands for its own enrollment, as the owner (through sudo) for
    # another user's — the runner user's on the Linux rule — the way every
    # runner-dir write goes (RunnerSetup.as_user_argv). World-readable:
    # the operator's status and a job's `--check` both read it.
    class Writer
      extend T::Sig

      # The file could not be written as the slot's owner.
      class WriteError < RuntimeError; end

      MODE = "0644"

      # @param executor [#capture, #system] the command boundary for the owner's writes
      # @param as_user [String, nil] the enrollment's owner when not the operator
      sig { params(executor: T.untyped, as_user: T.nilable(String)).void }
      def initialize(executor: RunnerSetup::Executor.new, as_user: nil)
        @exec = executor
        @as_user = as_user
      end

      # @param registration [SlotRegistration]
      # @param runner_dir [String]
      # @return [void]
      # @raise [WriteError]
      sig { params(registration: SlotRegistration, runner_dir: String).void }
      def write!(registration, runner_dir:)
        path = File.join(runner_dir, FILE)
        content = registration.to_json
        as_user = @as_user
        if as_user
          _out, err, ok = @exec.capture(*RunnerSetup.as_user_argv(as_user, ["tee", path]), stdin: content)
          raise WriteError, "could not write #{path} as #{as_user}: #{err.strip}" unless ok
          raise WriteError, "could not chmod #{path} as #{as_user}" unless @exec.system(*RunnerSetup.as_user_argv(as_user, ["chmod", MODE, path]))
        else
          File.write(path, content)
          File.chmod(Integer(MODE, 8), path)
        end
      end
    end

    private

    # How the remedy spells `--role`: as typed when it spelled an address
    # (a `@ref` typed is kept — the run was for that ref), else the
    # address the record keeps, else — a record from before dev kept one
    # (#role_without_address?) — the name as typed, which its checkout
    # resolves.
    #
    # @return [String]
    sig { returns(String) }
    def role_spelling
      typed = T.must(role)
      return typed if RunnerRole::Address.spelled?(typed)

      role_address&.to_s || typed
    end

    # Whether the run names its repo: `--repo` as typed, or a lane at a
    # repo other than the one the address declares the role in — a bare
    # `--role <address>` registers the declaring project's own pool. A
    # pinned address names a project's pin, not a repo: the pool placing
    # the role says where it lands.
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def names_repo?
      return false if org
      return true if repo_given

      address = role_address
      address.is_a?(RunnerRole::Address::AtRepo) && !address.repo.casecmp?(repo)
    end
  end
end
