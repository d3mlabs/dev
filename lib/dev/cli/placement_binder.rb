# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"
require "dev/platform"
require_relative "command"
require_relative "project_images"
require_relative "target_placement"

module Dev
  module Cli
    # The composition root's step between parsing dev.yml and assembling the
    # command tree: every `environment:` reference bound against
    # the lock into its Placement — each ProjectCommand's, the tree's shape
    # untouched (#bind), each target's, one per platform it declares
    # (#bind_targets), and each channel's protocol
    # (#bind_channels). Binding here, before
    # CommandRepository#assemble, is what makes an unknown or ambiguous name
    # fail at load — `dev help` included — instead of when the command runs,
    # and what lets the usage printer say where each command runs without a
    # second resolution.
    #
    # Whether the environment a build is placed in can produce the build's
    # platform is not checked here. An image produces what the project
    # placed in it — the toolchain rows in its block — and that claim is
    # proven by the build, not by a list the image declares. The host
    # produces the platform this machine is, which depends on which
    # machine loads the dev.yml, so it is not a load-time refusal either —
    # it rides the TargetPlacement for the verb that asks. Nothing is
    # inferred: dev never searches the pins for an image that could do it.
    #
    # The binding itself is ProjectImages#bind (reference → placement); this
    # class only walks the parsed tree and the targets with the path or name
    # each message carries.
    class PlacementBinder
      extend T::Sig

      # A node that is neither a ProjectCommand nor a CommandGroup reached
      # the binder. The parser emits only those two, so this is a wiring bug.
      class NotAProjectNodeError < StandardError; end

      # @param images [Dev::Cli::ProjectImages] the lock's images, the binding's
      #   other half
      # @param host_os [String] this machine's OS (Dev::Platform.os) — what
      #   `environment: host` produces, via Lifecycle::Platform.for_host_os
      sig { params(images: ProjectImages, host_os: String).void }
      def initialize(images:, host_os: Platform.os)
        @images = images
        @host_platform = T.let(Lifecycle::Platform.for_host_os(host_os), Lifecycle::Platform)
      end

      # Bind every runnable node of the parsed tree, in declaration order.
      #
      # @param commands [Hash{String => ProjectNode}] the parsed dev.yml tree
      # @return [Hash{String => ProjectNode}] the same tree, every
      #   ProjectCommand carrying its Placement
      # @raise [ProjectImages::UnknownImageError] a command names an image the lock does not pin
      # @raise [ProjectImages::AmbiguousEnvironmentImageError] a command names none among several
      sig { params(commands: T::Hash[String, ProjectNode]).returns(T::Hash[String, ProjectNode]) }
      def bind(commands)
        commands.to_h { |name, node| [name, bind_node(node, [name])] }
      end

      # Bind every target's environment, one placement per declared platform
      # (one, under nil, for a target with none). In declaration order.
      #
      # @param targets [Hash{String => Lifecycle::TargetDeclaration}] the parsed `targets:`
      # @return [Hash{String => TargetPlacement}]
      # @raise [ProjectImages::UnknownImageError] a target names an image the lock does not pin
      # @raise [ProjectImages::AmbiguousEnvironmentImageError] a target names none among several
      sig { params(targets: T::Hash[String, Lifecycle::TargetDeclaration]).returns(T::Hash[String, TargetPlacement]) }
      def bind_targets(targets)
        targets.to_h { |name, declaration| [name, bind_target(declaration)] }
      end

      # Bind every channel's protocol environment — a script channel's
      # `run:` is placed as a command's body is; an
      # integration's publisher is dev's own code and runs where dev runs,
      # so it is placed on the host without a reference to bind.
      # In declaration order.
      #
      # @param channels [Hash{String => Lifecycle::Channel}] the parsed channels
      # @return [Hash{String => Placement}] by channel name
      # @raise [ProjectImages::UnknownImageError] a channel names an image the lock does not pin
      # @raise [ProjectImages::AmbiguousEnvironmentImageError] a channel names none among several
      sig { params(channels: T::Hash[String, Lifecycle::Channel]).returns(T::Hash[String, Placement]) }
      def bind_channels(channels)
        channels.to_h do |name, channel|
          spec = channel.publisher
          placement = case spec
          when Lifecycle::PublisherSpec::Script then @images.bind(spec.environment, subject: "deploy #{name}")
          when Lifecycle::PublisherSpec::Integration then Placement::Host.new
          else
            # simplecov:disable — the sealed spec has no other variant;
            # T.absurd keeps the static proof.
            T.absurd(spec)
            # simplecov:enable
          end
          [name, placement]
        end
      end

      private

      # @param node [Command] a parsed project node
      # @param path [Array<String>] its path from the root, for messages
      # @return [ProjectNode]
      # @raise [NotAProjectNodeError]
      sig { params(node: Command, path: T::Array[String]).returns(ProjectNode) }
      def bind_node(node, path)
        children = node.children.to_h { |name, child| [name, T.let(bind_node(child, path + [name]), Command)] }
        case node
        when ProjectCommand
          node.with_placement(@images.bind(node.environment, subject: path.join(" "))).with_children(children)
        when CommandGroup
          CommandGroup.new(path: node.path, desc: node.desc, category: node.category, children:, hidden: node.hidden?)
        else
          raise NotAProjectNodeError, "command '#{path.join(" ")}': a #{node.class.name} is not a parsed project node"
        end
      end

      # @param declaration [Lifecycle::TargetDeclaration]
      # @return [TargetPlacement]
      sig { params(declaration: Lifecycle::TargetDeclaration).returns(TargetPlacement) }
      def bind_target(declaration)
        platform_axis = declaration.platforms? ? declaration.platforms : [nil]
        placements = platform_axis.to_h do |platform|
          subject = [declaration.name, platform&.serialize].compact.join("-")
          [platform, @images.bind(declaration.environment_for(platform), subject:)]
        end
        TargetPlacement.new(declaration:, placements:, host_platform: @host_platform)
      end
    end
  end
end
