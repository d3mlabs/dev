# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../skills/channel"
require_relative "../skills/layout"
require_relative "lockfile"
require_relative "artifact_store"
require_relative "tree_integrations"

module Dev
  module Deps
    # One installed package as a skills producer: its lock-resolved name,
    # its version, and the root of its installed tree.
    class PackageRoot < T::Struct
      const :name, String
      const :version, T.nilable(String)
      const :path, Pathname
    end

    # The skills shipped inside the packages one integration installs, as a
    # skills channel (dev#250, dev#1026).
    #
    # A package's skill is part of what installing that package means —
    # installing rspock without its skill would be an incomplete install,
    # exactly like installing it without its executables — and a package
    # states its skills one way whatever channel brought it: skills/<name>/
    # SKILL.md at its root. So the channel is the same for every
    # integration; what differs is only where a pin's installed tree is,
    # and that is the `roots` collaborator's answer: bundler's resolved
    # paths for the gem set (GemSkills), the store's published tree for a
    # pin a tree integration placed (.tree_channels). Each skill lands
    # project-scoped as .agents/skills/dev/<integration>/<package>/<skill>
    # (the dev-managed, self-ignoring subtree of an agent-neutral dir; see
    # Skills::Layout), and rides the same staleness story as any dependency
    # change: the lock moves, the `dev up` nag fires, the install refreshes
    # the links.
    #
    # This class owns *what* the package skills are. Placing and pruning the
    # links is the materializer's.
    class PackageSkills
      extend T::Sig
      include Skills::Channel

      SKILLS_SUBDIR = "skills"

      Roots = T.type_alias { T.proc.returns(T::Array[PackageRoot]) }

      sig { override.returns(String) }
      attr_reader :name

      sig { override.returns(Pathname) }
      attr_reader :root

      class << self
        extend T::Sig

        # One channel per tree integration the lock pins, in the tree
        # integrations' order: each over the pins of that lock section whose
        # tree this store holds. A pin held in an environment this machine is
        # not has no tree here and declares nothing — the answer `dev deps
        # path` gives.
        #
        # @param project_root [Pathname, String] repo root (where the links land)
        # @param lockfile [Lockfile] the project's lock
        # @param store [ArtifactStore] where the integrations publish trees
        # @return [Array<PackageSkills>]
        sig { params(project_root: T.any(Pathname, String), lockfile: Lockfile, store: ArtifactStore).returns(T::Array[PackageSkills]) }
        def tree_channels(project_root:, lockfile:, store:)
          root = Skills::Layout.project_root(project_root)
          TREE_INTEGRATIONS.filter_map do |integration, placed_by|
            pins = lockfile.of(integration)
            next if pins.empty?

            roots = lambda do
              pins.filter_map do |pin|
                tree = store.tree(placed_by.tree_key(pin))
                PackageRoot.new(name: pin.name, version: pin.version, path: tree) if tree
              end
            end
            new(name: integration.to_s, root: root, roots: roots)
          end
        end
      end

      # @param name [String] the channel's short name — the lock section whose
      #   packages these are, and the first segment of every link
      # @param root [Pathname, String] where the links land
      # @param roots [Proc] the installed packages, asked once per `entries`
      sig { params(name: String, root: T.any(Pathname, String), roots: Roots).void }
      def initialize(name:, root:, roots:)
        @name = name
        @root = T.let(Pathname(root), Pathname)
        @roots = roots
      end

      # A lockfile's set differs per project.
      sig { override.returns(T::Boolean) }
      def project_scoped?
        true
      end

      # One entry per skills/*/SKILL.md found in an installed package's tree.
      # A package that resolves under the temp dir is still declared — the
      # installer declines to link it, and declaring it keeps a durable link
      # minted earlier from being pruned.
      sig { override.returns(T::Array[Skills::Entry]) }
      def entries
        @roots.call.flat_map do |package|
          Skills::Layout.skill_dirs(package.path / SKILLS_SUBDIR).map do |skill_dir|
            Skills::Entry.new(
              link_name: Skills::Layout.channel_link(@name, package.name, skill_dir.basename.to_s),
              source: skill_dir,
              package: package.name,
              version: package.version,
            )
          end
        end
      end
    end
  end
end
