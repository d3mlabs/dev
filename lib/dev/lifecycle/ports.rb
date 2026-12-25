# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/deps/shadowenv_exec"
require "dev/deps/toolchain_exec"
require "dev/fleet/builder"
require "dev/fleet/github_repository_visibility"
require "dev/fleet/no_lock_roles"
require "dev/fleet/planner"
require "dev/fleet/repository_visibility"
require "dev/fleet/role_source"
require_relative "archive"
require_relative "as_is_packager"
require_relative "builder"
require_relative "builder_spec"
require_relative "channel"
require_relative "checkout_builder"
require_relative "launcher"
require_relative "launcher_spec"
require_relative "none_packager"
require_relative "packager"
require_relative "packager_spec"
require_relative "peer_placement"
require_relative "publisher"
require_relative "publisher_spec"
require_relative "rubygem_packager"
require_relative "script_builder"
require_relative "script_launcher"
require_relative "script_packager"
require_relative "script_publisher"
require_relative "shell"
require_relative "target_declaration"
require_relative "vendored_packager"

module Dev
  module Lifecycle
    # Turns a target's and a channel's declarations into their ports for
    # this checkout: a `builder:` script becomes a ScriptBuilder, `builder:
    # fleet` the fleet builder over the lock's roles, and no `builder:` the
    # CheckoutBuilder, a target's `run:` a ScriptLauncher, a
    # `packager:` script a ScriptPackager, a channel's `run:` a
    # ScriptPublisher, a channel naming an integration the publisher the
    # lock contributed under that name. The one place the sealed specs are
    # matched.
    #
    # The project root, the shell, the project's toolchain seam, the lock's
    # publishers, the peer placement a script publisher stages peers with,
    # the fleet builder's role source and visibility port, and the checkout
    # builder are fixed for a checkout and so are constructor-owned; the
    # target is per call.
    class Ports
      extend T::Sig

      # A channel names an integration publisher the table does not hold.
      # The composition root binds every channel's reference against the
      # lock before the tree exists (ChannelBinder), so reaching this is a
      # dev wiring bug, not a dev.yml error.
      class UnknownPublisherError < StandardError; end

      # A launcher was asked of a target declaring no `run:`. The verb
      # refuses such a target by name before anything is placed
      # (TargetDeclaration#runnable?), so reaching this is a dev wiring bug, not a
      # dev.yml error.
      class NoLauncherDeclaredError < StandardError; end

      # @param project_root [Pathname] where the script forms run
      # @param shell [Shell] the process boundary the script forms and the archive share
      # @param publishers [Hash{String => Publisher}] the publishers the
      #   lock contributes, by channel name
      # @param toolchain_exec [Deps::ToolchainExec] the project's Ruby, which
      #   a vendored archive installs the tree's gems under
      # @param peer_placement [PeerPlacement] what a script publisher
      #   places a shipment's peers with; one placing nothing unless the
      #   composition root hands the lock's layouts
      # @param roles [Dev::Fleet::RoleSource] where the fleet builder reads
      #   a pool's `role:`; one reading nothing unless the composition root
      #   hands the lock's (Dev::Fleet::LockedRoles)
      # @param repositories [Dev::Fleet::RepositoryVisibility] who tells the
      #   fleet builder whether a repo is public
      sig do
        params(
          project_root: Pathname,
          shell: Shell,
          publishers: T::Hash[String, Publisher],
          toolchain_exec: Deps::ToolchainExec,
          peer_placement: PeerPlacement,
          roles: Dev::Fleet::RoleSource,
          repositories: Dev::Fleet::RepositoryVisibility,
        ).void
      end
      def initialize(project_root:, shell: Shell.new, publishers: {},
        toolchain_exec: Deps::ShadowenvExec.new(project_root: project_root), peer_placement: PeerPlacement.new(layouts: {}),
        roles: Dev::Fleet::NoLockRoles.new, repositories: Dev::Fleet::GithubRepositoryVisibility.new)
        @project_root = project_root
        @shell = shell
        @publishers = publishers
        @toolchain_exec = toolchain_exec
        @peer_placement = peer_placement
        @checkout_builder = T.let(CheckoutBuilder.new(project_root: project_root), CheckoutBuilder)
        @planner = T.let(Dev::Fleet::Planner.new(roles: roles, repositories: repositories), Dev::Fleet::Planner)
      end

      # The target's builder: its `builder:` script, the fleet builder for
      # `builder: fleet`, or the identity builder — the checkout's tracked
      # files — when it declares none.
      #
      # @param declaration [TargetDeclaration]
      # @return [Builder]
      sig { params(declaration: TargetDeclaration).returns(Builder) }
      def builder_for(declaration)
        spec = declaration.builder
        case spec
        when nil then @checkout_builder
        when BuilderSpec::Script then ScriptBuilder.new(command: spec.command, project_root: @project_root, shell: @shell)
        when BuilderSpec::Fleet then Dev::Fleet::Builder.new(project_root: @project_root, pools: spec.pools, planner: @planner)
        else
          # simplecov:disable — the sealed spec has no other variant;
          # T.absurd keeps the static proof.
          T.absurd(spec)
          # simplecov:enable
        end
      end

      # The target's launcher: its `run:` command. No identity form — a
      # target declaring none is not runnable, and the verb says so first.
      #
      # @param declaration [TargetDeclaration]
      # @return [Launcher]
      # @raise [NoLauncherDeclaredError]
      sig { params(declaration: TargetDeclaration).returns(Launcher) }
      def launcher_for(declaration)
        spec = declaration.launcher
        case spec
        when nil
          raise NoLauncherDeclaredError, "target '#{declaration}' declares no `run:`; the verb checks TargetDeclaration#runnable? before asking"
        when LauncherSpec::Script then ScriptLauncher.new(command: spec.command, project_root: @project_root, shell: @shell)
        else
          # simplecov:disable — the sealed spec has no other variant yet;
          # T.absurd keeps the static proof.
          T.absurd(spec)
          # simplecov:enable
        end
      end

      # The target's packager — a NonePackager for `packager: none`, which
      # a caller checks with TargetDeclaration#packageable? before reaching for it; an
      # archive with `vendor: true` is the Archive behind a VendoredPackager.
      #
      # @param declaration [TargetDeclaration]
      # @return [Packager]
      sig { params(declaration: TargetDeclaration).returns(Packager) }
      def packager_for(declaration)
        spec = declaration.packager
        case spec
        when PackagerSpec::Script then ScriptPackager.new(command: spec.command, project_root: @project_root, shell: @shell)
        when PackagerSpec::Archive then archive_packager(spec)
        when PackagerSpec::AsIs then AsIsPackager.new
        when PackagerSpec::Rubygem then RubygemPackager.new(name: spec.name, root: spec.root, shell: @shell)
        when PackagerSpec::None then NonePackager.new
        else
          # simplecov:disable — the sealed spec has no other variant yet;
          # T.absurd keeps the static proof.
          T.absurd(spec)
          # simplecov:enable
        end
      end

      # The channel's protocol.
      #
      # @param channel [Channel]
      # @return [Publisher]
      # @raise [UnknownPublisherError]
      sig { params(channel: Channel).returns(Publisher) }
      def publisher_for(channel)
        spec = channel.publisher
        case spec
        when PublisherSpec::Script
          ScriptPublisher.new(command: spec.command, project_root: @project_root, peers: @peer_placement, shell: @shell)
        when PublisherSpec::Integration
          @publishers.fetch(spec.name) do
            contributed = @publishers.empty? ? "none" : @publishers.keys.join(", ")
            raise UnknownPublisherError,
              "channel '#{channel}' names the #{spec.name} publisher, which the lock did not contribute " \
                "(it contributes: #{contributed})"
          end
        else
          # simplecov:disable — the sealed spec has no other variant;
          # T.absurd keeps the static proof.
          T.absurd(spec)
          # simplecov:enable
        end
      end

      private

      # @param spec [PackagerSpec::Archive]
      # @return [Packager] the Archive in the declared form, vendoring first when asked
      sig { params(spec: PackagerSpec::Archive).returns(Packager) }
      def archive_packager(spec)
        archive = Archive.new(form: spec.form, files: spec.files, shell: @shell)
        return archive unless spec.vendor

        VendoredPackager.new(packager: archive, exec: @toolchain_exec)
      end
    end
  end
end
