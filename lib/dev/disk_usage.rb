# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "open3"
require "pathname"

module Dev
  # What the filesystem says about space: how much a directory holds and
  # how full the filesystem under it is. Read through `du` and `df`, the
  # one way that answers on every host dev runs on; a tool that fails
  # answers nothing, and the report says so rather than stopping.
  class DiskUsage
    extend T::Sig

    # The filesystem a path is on.
    class Filesystem < T::Struct
      const :device, String
      const :used_bytes, Integer
      const :free_bytes, Integer
    end

    BLOCK = 1024

    # @param path [Pathname] a directory
    # @return [Integer, nil] bytes under it, nil when du could not say
    sig { params(path: Pathname).returns(T.nilable(Integer)) }
    def size(path)
      out = capture("du", "-sk", path.to_s)
      return nil if out.nil?

      blocks = out.split("\t").first.to_s.strip
      blocks.match?(/\A\d+\z/) ? Integer(blocks) * BLOCK : nil
    end

    # @param path [Pathname] a directory
    # @return [Filesystem, nil] nil when df could not say
    sig { params(path: Pathname).returns(T.nilable(Filesystem)) }
    def filesystem(path)
      out = capture("df", "-Pk", path.to_s)
      return nil if out.nil?

      fields = out.lines[1].to_s.split
      return nil if fields.size < 4

      Filesystem.new(device: T.must(fields[0]), used_bytes: Integer(T.must(fields[2])) * BLOCK, free_bytes: Integer(T.must(fields[3])) * BLOCK)
    rescue ArgumentError
      nil
    end

    private

    # @param argv [Array<String>]
    # @return [String, nil] stdout on success
    sig { params(argv: String).returns(T.nilable(String)) }
    def capture(*argv)
      out, _err, status = Open3.capture3(*T.unsafe(argv))
      status.success? ? out : nil
    rescue SystemCallError
      nil
    end
  end
end
