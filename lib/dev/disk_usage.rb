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

    # How a tree's size is asked of du: one total, in KiB blocks. The
    # argv is shared with the probes made as another user (a runner dir
    # the operator cannot read is sized through `sudo -u`), which parse
    # the answer with .parse_size.
    SIZE_ARGV = T.let(%w[du -sk].freeze, T::Array[String])

    class << self
      extend T::Sig

      # The bytes a `du -sk` answer reports; nil when the output is not
      # du's (an error, an empty capture).
      #
      # @param out [String] du's stdout
      # @return [Integer, nil]
      sig { params(out: String).returns(T.nilable(Integer)) }
      def parse_size(out)
        blocks = out.split("\t").first.to_s.strip
        blocks.match?(/\A\d+\z/) ? Integer(blocks) * BLOCK : nil
      end
    end

    # @param path [Pathname] a directory
    # @return [Integer, nil] bytes under it, nil when du could not say
    sig { params(path: Pathname).returns(T.nilable(Integer)) }
    def size(path)
      out = capture(*T.unsafe(SIZE_ARGV), path.to_s)
      out.nil? ? nil : self.class.parse_size(out)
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
