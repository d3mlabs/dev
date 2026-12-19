# typed: strict
# frozen_string_literal: true

require "pathname"
require "tmpdir"
require "dev/lifecycle/unpacker"
require_relative "plan"

module Dev
  module Fleet
    # Reads the plan a `dev runner plan`/`apply` argument names: the
    # fleet's release archive as `dev release` ships it (a zip or tar the
    # `archive` packager wrote, holding `plan.yml`), the stage directory
    # `dev build fleet` fills, or the `plan.yml` itself. The archive is
    # unpacked into a directory of its own for the read and never
    # altered; what `Plan.parse` refuses — a schema this dev does not
    # know, a malformed document — surfaces as is.
    class PlanArchive
      extend T::Sig

      # The argument names nothing readable: no such path, or a directory
      # without a `plan.yml`.
      class NoPlanError < RuntimeError; end

      # @param unpacker [Lifecycle::Unpacker] extracts the archive forms
      sig { params(unpacker: Lifecycle::Unpacker).void }
      def initialize(unpacker: Lifecycle::Unpacker.new)
        @unpacker = unpacker
      end

      # @param path [Pathname] an archive, a stage directory, or a `plan.yml`
      # @return [Plan]
      # @raise [NoPlanError]
      # @raise [Plan::UnknownSchemaError] a plan a newer dev wrote
      # @raise [Plan::MalformedPlanError]
      # @raise [Lifecycle::Unpacker::UnknownArchiveFormatError] a file that is neither a plan nor an archive dev packs
      # @raise [Lifecycle::Unpacker::UnpackFailedError]
      sig { params(path: Pathname).returns(Plan) }
      def read(path)
        Plan.parse(plan_text(path))
      end

      private

      # @param path [Pathname]
      # @return [String] the `plan.yml` bytes
      # @raise [NoPlanError]
      sig { params(path: Pathname).returns(String) }
      def plan_text(path)
        raise NoPlanError, "no plan at #{path}: name the fleet's release archive, its stage, or its #{Plan::FILE_NAME}" unless path.exist?
        return plan_in(path).read if path.directory?
        return path.read if path.basename.to_s == Plan::FILE_NAME

        Dir.mktmpdir("fleet-plan-") do |dir|
          plan_in(@unpacker.unpack(path, into: Pathname.new(dir) / "plan")).read
        end
      end

      # @param dir [Pathname]
      # @return [Pathname] the `plan.yml` in the directory
      # @raise [NoPlanError]
      sig { params(dir: Pathname).returns(Pathname) }
      def plan_in(dir)
        file = dir / Plan::FILE_NAME
        return file if file.file?

        raise NoPlanError, "no #{Plan::FILE_NAME} in #{dir}: not a fleet's archive or stage"
      end
    end
  end
end
