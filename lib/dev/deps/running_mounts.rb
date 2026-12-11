# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../container_engine"

module Dev
  module Deps
    # What the running containers of the invoking user's engine hold: the
    # host paths they mount, each with the container's name, and the image
    # refs they run. Read live, once per call; an engine that does not
    # answer reads as nothing running, so a gc or a status degrades
    # instead of raising.
    class RunningMounts
      extend T::Sig

      INSPECT_FORMAT = '{{$name := .Name}}{{range .Mounts}}{{$name}}\t{{.Source}}\n{{end}}'

      # @param engine [Dev::ContainerEngine]
      sig { params(engine: Dev::ContainerEngine).void }
      def initialize(engine:)
        @engine = engine
      end

      # @return [Hash{String => String}] absolute host path mounted → the
      #   name of a running container mounting it
      sig { returns(T::Hash[String, String]) }
      def sources
        ids = @engine.capture(["ps", "-q"]).split("\n").map(&:strip).reject(&:empty?)
        return {} if ids.empty?

        @engine.capture(["inspect", "--format", INSPECT_FORMAT, *ids]).each_line.with_object({}) do |line, sources|
          name, source = line.chomp.split("\t", 2)
          next if name.nil? || source.nil? || source.empty?

          sources[source] = name.delete_prefix("/")
        end
      end

      # @return [Set<String>] the image refs the running containers run
      sig { returns(T::Set[String]) }
      def image_refs
        Set.new(@engine.capture(["ps", "--format", "{{.Image}}"]).split("\n").map(&:strip).reject(&:empty?))
      end
    end
  end
end
