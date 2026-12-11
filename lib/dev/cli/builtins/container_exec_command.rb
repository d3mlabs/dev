# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/build_container"
require "dev/cli/builtins/container_command"
require "dev/cli/flag_vocabulary"
require "dev/cli/host_rule"
require "dev/cli/project_images"
require "dev/environment_image"

module Dev
  module Cli
    module Builtins
      # `dev container exec [--preserve-env=<name>,…] [--image <name>] --
      # <command> [<arg>…]` — hand this process to a command inside the
      # checkout's persistent container: `docker exec -i`, in the mounted
      # checkout, each preserved variable named valueless on argv (docker
      # reads its value from the client's environment, so none shows on
      # argv) and left to the image's when it is unset here. Exec-replace,
      # so the command's stdin, stdout and exit status are the caller's
      # own — what a program driving the command over its pipes needs
      # (ai-flow spawning the agent inside the project's container).
      #
      # Plumbing, not a dev verb: nothing is brought up, nothing is placed
      # by the host rule, and the image's `run_env` does not ride along —
      # the command is whatever the caller names, the container the one
      # `dev up` keeps for this checkout. There is nothing to enter when
      # no image persists a container, when this host runs the image's
      # commands natively, or when the container is not running: each is
      # refused by name, `dev up` named where it is the remedy.
      class ContainerExecCommand < ContainerCommand
        extend T::Sig

        PRESERVE_ENV_FLAG = "--preserve-env"
        IMAGE_FLAG = "--image"

        # What a variable name is: what `-e NAME` names, nothing docker
        # would read as `NAME=value`.
        ENV_NAME_PATTERN = /\A[A-Za-z_][A-Za-z0-9_]*\z/

        # Nothing after `--`: the verb has no command to run.
        class NoCommandError < ArgumentError; end

        # A word before `--`: the command and its words all go after it.
        class UnexpectedArgumentError < ArgumentError; end

        # A `--preserve-env` entry that is not a variable name.
        class MalformedEnvNameError < ArgumentError; end

        # No image of the project persists a container, or the one named
        # does not: there is no container to exec into.
        class NoPersistedImageError < ArgumentError; end

        # Several images persist a container and `--image` named none.
        class AmbiguousImageError < ArgumentError; end

        # This host runs the image's commands natively: it has no container
        # of the image to enter.
        class NativeHostError < RuntimeError; end

        # The image's container is not running.
        class ContainerNotUpError < RuntimeError; end

        # @param ui [Dev::Ui] where a client resolved here speaks
        # @param container_client [Dev::BuildContainer, nil] the docker seam; resolved on first use when nil
        # @param out [IO, StringIO] unused: the verb prints nothing of its own
        # @param host_rule [Dev::Cli::HostRule] whether an image's work runs here
        # @param env [Hash{String => String}] the environment the preserved
        #   values are read from: this process's
        sig do
          params(
            ui: Dev::Ui,
            container_client: T.nilable(Dev::BuildContainer),
            out: T.any(IO, StringIO),
            host_rule: Dev::Cli::HostRule,
            env: T::Hash[String, String],
          ).void
        end
        def initialize(ui:, container_client: nil, out: $stdout, host_rule: Dev::Cli::HostRule.new, env: ENV.to_h)
          super(ui:, container_client:, out:)
          @host_rule = host_rule
          @env = env
        end

        sig { override.returns(String) }
        def desc
          "Run a command inside this checkout's persistent container, replacing this process"
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(
              PRESERVE_ENV_FLAG, takes_value: true,
              desc: "comma-separated variable names to pass into the container with this process's values; " \
                    "one unset here is left to the image's",
            ),
            Cli::Flag.new(
              IMAGE_FLAG, takes_value: true,
              desc: "the image whose container to enter, when several persist one",
            ),
          ]
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "#{FlagVocabulary::TERMINATOR} <command> [<arg>…]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new("command", desc: "the command to run in the container, in the mounted checkout"),
            Cli::Positional.new("arg", optional: true, repeated: true, desc: "its arguments, passed as given"),
          ]
        end

        # @param args [Cli::ParsedArgs] the flags, and the command after `--`
        # @param context [ExecutionContext] the project
        # @return [void] never, in production: the process is the command's
        # @raise [NoCommandError, UnexpectedArgumentError, MalformedEnvNameError]
        # @raise [NoPersistedImageError, AmbiguousImageError, ProjectImages::UnknownImageError]
        # @raise [NativeHostError, ContainerNotUpError]
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          project = context.project!
          argv = command_words(args)
          env = preserved_env(args)
          image = image_for(args, project)
          container = running_container!(image, project)
          client.exec_into(client.docker_exec_command(container, project_root: project.root, argv:, env:, interactive: true))
        end

        private

        # The command: every word after `--`, and nothing before it.
        #
        # @param args [Cli::ParsedArgs]
        # @return [Array<String>]
        # @raise [NoCommandError, UnexpectedArgumentError]
        sig { params(args: Cli::ParsedArgs).returns(T::Array[String]) }
        def command_words(args)
          stray = args.before_terminator.positionals
          unless stray.empty?
            raise UnexpectedArgumentError,
              "unexpected argument '#{stray.first}' — the command and its words go after `#{FlagVocabulary::TERMINATOR}`"
          end
          raise NoCommandError, "no command to run: name one after `#{FlagVocabulary::TERMINATOR}`" if args.trailing.empty?

          args.trailing
        end

        # The variables `--preserve-env` names that this process has, with
        # their values: what the invocation names on argv and values in its
        # env. A name unset here is not named, so the image's own value
        # (or none) stands inside — sudo's `--preserve-env` semantics.
        #
        # @param args [Cli::ParsedArgs]
        # @return [Hash{String => String}]
        # @raise [MalformedEnvNameError]
        sig { params(args: Cli::ParsedArgs).returns(T::Hash[String, String]) }
        def preserved_env(args)
          names = args.values(PRESERVE_ENV_FLAG).flat_map { |list| list.split(",") }
          names.each_with_object(T.let({}, T::Hash[String, String])) do |name, env|
            raise MalformedEnvNameError, "#{PRESERVE_ENV_FLAG}: #{name.inspect} is not a variable name" unless name.match?(ENV_NAME_PATTERN)

            value = @env[name]
            env[name] = value unless value.nil?
          end
        end

        # The image whose container to enter: the one `--image` names, else
        # the project's one persisted image — dev never guesses between
        # several, and a non-persisted image has no container to keep.
        #
        # @param args [Cli::ParsedArgs]
        # @param project [ProjectContext]
        # @return [EnvironmentImage] one that persists its container
        # @raise [NoPersistedImageError, AmbiguousImageError, ProjectImages::UnknownImageError]
        sig { params(args: Cli::ParsedArgs, project: ProjectContext).returns(EnvironmentImage) }
        def image_for(args, project)
          images = project.project_images
          named = args.value(IMAGE_FLAG)
          return persisted!(images.named(named)) if named

          persisted = images.pinned.select(&:persist)
          case persisted.size
          when 0
            raise NoPersistedImageError,
              "no image of this project persists a container (`persist` is off for: #{images.pinned.map(&:name).join(", ")}); " \
                "nothing to exec into"
          when 1
            T.must(persisted.first)
          else
            raise AmbiguousImageError,
              "#{persisted.size} images persist a container: #{persisted.map(&:name).join(", ")} — name one with #{IMAGE_FLAG}"
          end
        end

        # @param image [EnvironmentImage] the one `--image` named
        # @return [EnvironmentImage] the same, when it persists its container
        # @raise [NoPersistedImageError]
        sig { params(image: EnvironmentImage).returns(EnvironmentImage) }
        def persisted!(image)
          return image if image.persist

          raise NoPersistedImageError, "#{image.name} does not persist a container (`persist` is off); nothing to exec into"
        end

        # The image's running container for this checkout, by the name
        # `dev up` gives it — refused when this host is the image (there is
        # none) or when it is not running (`dev up` is the remedy).
        #
        # @param image [EnvironmentImage]
        # @param project [ProjectContext]
        # @return [String] the container's name
        # @raise [NativeHostError, ContainerNotUpError]
        sig { params(image: EnvironmentImage, project: ProjectContext).returns(String) }
        def running_container!(image, project)
          if @host_rule.native?(image)
            raise NativeHostError,
              "#{@host_rule.why_native(image)} — #{image.name}'s commands run here; there is no container to exec into"
          end

          name = BuildContainer.service_container_name(image.ref, project.root)
          return name if client.container_running?(name)

          raise ContainerNotUpError, "#{image.name}'s container is not up (#{name}) — `dev up` brings it up"
        end
      end
    end
  end
end
