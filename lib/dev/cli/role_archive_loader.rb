# typed: strict
# frozen_string_literal: true

require "pathname"
require "yaml"
require "dev/deps/dependency"
require "dev/fleet/role_archive_reader"
require "dev/fleet/role_source"
require "dev/lifecycle/release_tag"
require "dev/runner_role"
require "dev/value_equality"
require_relative "runner_role_parser"

module Dev
  module Cli
    # Loads the declaration a role address in the pinned form names
    # (RunnerRole::Address::Pinned) from a **roles archive**: the target a
    # project publishes beside its releases (`<project>-roles-<version>.zip`,
    # plans#105) holding one file per role, `<name>.yml`, whose document is
    # the role's mapping exactly as it sits under `runner_roles.<name>` in
    # the project's dev.yml — `labels:`, `workflows:`, `confined:`, and for
    # one release `group:` (RunnerRole#placement_notice). A consumer pins
    # the archive through its lock (`gh "d3mlabs/ai-flow", "^1", assets:
    # "ai-flow-roles-*.zip"`), the gh integration unpacks it into the
    # store, and this loader reads the role's file from that tree, in the
    # one `runner_roles:` grammar (RunnerRoleParser), answering the same
    # read a dev.yml gives (RunnerRole::AddressedDeclaration): the
    # declaration, the address with the version pinned, and the repo and
    # version the role binds to — the pin's, since the archive spells
    # neither. Nothing is asked of GitHub: the pin's facts are the lock's.
    #
    # A file the archive has not got is refused naming the archive; a
    # file that is a reference (`from:`) is refused, since an archive
    # publishes declarations alone; a pin that is not a gh pin from a
    # repo, or one of another name than the address's project, is refused
    # — the address is read from the pin it names.
    #
    # The fleet builder reads pool roles through this as its archive
    # reader (Fleet::RoleArchiveReader): what the archive refuses is a
    # role the fleet cannot read (Fleet::RoleSource::RoleError).
    #
    # Stateless: reusable across archives, inputs arrive as method arguments.
    class RoleArchiveLoader
      extend T::Sig
      include Dev::Fleet::RoleArchiveReader
      include Dev::ValueEquality::Derived

      # The archive's tree holds no file for the role.
      class NotPublishedError < Dev::Fleet::RoleSource::RoleError; end

      # The role's file is not one declaration: a reference, or not a mapping.
      class NotADeclarationError < Dev::Fleet::RoleSource::RoleError; end

      # The pin handed in is not the project the address names, or is not
      # a gh pin carrying the repo it came from — so it binds no role.
      class PinMismatchError < ArgumentError; end

      # One role's file: `<name>.yml` at the archive's root.
      ROLE_FILE_EXTENSION = ".yml"

      # @param parser [RunnerRoleParser] the `runner_roles:` grammar
      sig { params(parser: RunnerRoleParser).void }
      def initialize(parser: RunnerRoleParser.new)
        @parser = parser
      end

      # The grammar is the loader's only collaborator; two loaders over it are one.
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@parser]
      end

      # The declaration at the address, read from the archive's tree.
      #
      # @param address [Dev::RunnerRole::Address::Pinned] the role, in the project the pin names
      # @param tree [Pathname] the archive as the gh integration unpacked it
      # @param pin [Dev::Deps::Dependency] the lock's gh pin of the project, whose repo and version the role binds to
      # @return [Dev::RunnerRole::AddressedDeclaration] its address carrying the version pinned
      # @raise [PinMismatchError] when the pin is not the address's project, or not a gh pin from a repo
      # @raise [NotPublishedError] when the archive holds no file for the role
      # @raise [NotADeclarationError] when the role's file is not one declaration
      # @raise [RunnerRoleParser::RunnerRoleError] when the file's mapping is malformed
      sig { override.params(address: Dev::RunnerRole::Address::Pinned, tree: Pathname, pin: Deps::Dependency).returns(Dev::RunnerRole::AddressedDeclaration) }
      def read(address, tree:, pin:)
        repo = repo_of(address, pin)
        version = version_of(pin)
        entry = @parser.parse_all({ address.name => role_document(address, tree, pin) }).fetch(address.name)
        case entry
        when Dev::RunnerRole::Declaration
          Dev::RunnerRole::AddressedDeclaration.new(address: address.at(version), repo: repo, ref: version, version: version, declaration: entry)
        when Dev::RunnerRole::Reference
          raise NotADeclarationError,
            "#{role_file(address, tree)} references another project's role (from #{entry.declaring_repo}) — a roles archive " \
              "publishes declarations alone; the role is #{entry.address}'s to publish"
        else
          # simplecov:disable — the grammar answers a declaration or a reference for a key it was given; T.absurd keeps the proof.
          T.absurd(entry)
          # simplecov:enable
        end
      end

      private

      # The repo the role binds to: the pin's, once the pin is the
      # address's project and a gh pin that names one.
      #
      # @param address [Dev::RunnerRole::Address::Pinned]
      # @param pin [Dev::Deps::Dependency]
      # @return [String] "owner/repo"
      # @raise [PinMismatchError]
      sig { params(address: Dev::RunnerRole::Address::Pinned, pin: Deps::Dependency).returns(String) }
      def repo_of(address, pin)
        unless pin.name == address.project
          raise PinMismatchError,
            "runner role '#{address.name}' is addressed in #{address.project}'s roles archive, but the pin handed in is " \
              "#{pin.name}'s — a pinned role is read from the pin its address names"
        end

        repo = pin.metadata[Dev::RunnerRole::PIN_REPO_KEY]
        unless pin.integration == Dev::RunnerRole::PIN_INTEGRATION && repo.is_a?(String) && !repo.empty?
          raise PinMismatchError,
            "#{address.project} is pinned through #{pin.integration}, not as a gh release of its repo — a roles archive is a " \
              "release asset (`gh \"owner/#{address.project}\", \"^1\", assets: \"#{address.project}-roles-*.zip\"` in " \
              "dependencies.rb), and the role binds to the repo the pin names"
        end

        repo
      end

      # The version the role is read at: the pin's, as the project's
      # VERSION spells it — a gh pin's version is the release's tag,
      # `v1.3.0` or `1.3.0`.
      #
      # @param pin [Dev::Deps::Dependency]
      # @return [String]
      sig { params(pin: Deps::Dependency).returns(String) }
      def version_of(pin)
        pin.version.to_s.delete_prefix(Lifecycle::ReleaseTag::PREFIX)
      end

      # @param address [Dev::RunnerRole::Address::Pinned]
      # @param tree [Pathname]
      # @param pin [Dev::Deps::Dependency]
      # @return [Object] the file's document as YAML delivered it
      # @raise [NotPublishedError] when the archive has no file for the role
      # @raise [NotADeclarationError] when the document is not a mapping
      sig { params(address: Dev::RunnerRole::Address::Pinned, tree: Pathname, pin: Deps::Dependency).returns(T.untyped) }
      def role_document(address, tree, pin)
        file = role_file(address, tree)
        unless file.file?
          raise NotPublishedError,
            "#{address.project}'s roles archive at #{pin.version} publishes no runner role '#{address.name}' (no #{file.basename} " \
              "in #{tree}) — it publishes: #{published(tree)}"
        end

        document = YAML.safe_load(file.read)
        return document if document.is_a?(Hash)

        raise NotADeclarationError,
          "#{file} is not a runner role — one role's mapping (labels:, workflows:, confined:), as its dev.yml declares it"
      end

      # @param address [Dev::RunnerRole::Address::Pinned]
      # @param tree [Pathname]
      # @return [Pathname] `<tree>/<name>.yml`
      sig { params(address: Dev::RunnerRole::Address::Pinned, tree: Pathname).returns(Pathname) }
      def role_file(address, tree)
        tree.join("#{address.name}#{ROLE_FILE_EXTENSION}")
      end

      # @param tree [Pathname]
      # @return [String] the roles the archive holds files for, or that it holds none
      sig { params(tree: Pathname).returns(String) }
      def published(tree)
        return "no role (is #{tree} the unpacked archive?)" unless tree.directory?

        files = tree.children.select { |child| child.file? && child.extname == ROLE_FILE_EXTENSION }
        return "no role (is #{tree} the unpacked archive?)" if files.empty?

        files.map { |file| file.basename(ROLE_FILE_EXTENSION).to_s }.sort.join(", ")
      end
    end
  end
end
