# typed: strict
# frozen_string_literal: true

require "dev/ini_file"
require_relative "value_equality"

module Dev
  # The user's `%USERPROFILE%\.wslconfig` — WSL2's VM-wide settings — as an
  # editable value. dev only cares about three keys: `[wsl2] processors` and
  # `memory`, and `[experimental] autoMemoryReclaim` (WSL reads it there and
  # only there — under `[wsl2]` it warns "Unknown key" and ignores it, which
  # is what the first real box had). Everything else in the file is
  # preserved byte for byte (see IniFile). `with` is the one way in.
  class WslConfig
    extend T::Sig
    include Dev::ValueEquality::Derived

    # A `memory=` value WSL itself would reject (it wants `<n>GB`, `<n>MB`, …).
    class MalformedValueError < RuntimeError; end

    SECTION = "wsl2"
    EXPERIMENTAL_SECTION = "experimental"
    MEMORY_PATTERN = /\A(\d+)\s*(GB|MB|TB)\z/i
    MIB_PER_GIB = 1024

    class << self
      extend T::Sig

      # @param text [String] the file's content ("" for a missing file)
      # @return [WslConfig]
      # @raise [MalformedValueError] when `memory=` is not a size WSL accepts
      sig { params(text: String).returns(WslConfig) }
      def parse(text)
        new(IniFile.parse(text))
      end

      # A memory size as WSL spells it (`48GB`, `512MB`, `1TB`), in whole
      # GiB rounded up — the one grammar for `.wslconfig`'s `memory=` and
      # for the same fact declared elsewhere (a fleet host's `wsl_memory:`).
      #
      # @param value [String] the size as written
      # @return [Integer] whole GiB, rounded up
      # @raise [MalformedValueError] when the size is not one WSL accepts
      sig { params(value: String).returns(Integer) }
      def parse_memory(value)
        match = MEMORY_PATTERN.match(value.strip)
        raise MalformedValueError, "`#{value}` is not a memory size WSL accepts — a size like 8GB or 512MB" if match.nil?

        amount = Integer(T.must(match[1]))
        case T.must(match[2]).upcase
        when "GB" then amount
        when "TB" then amount * 1024
        else (amount.to_f / MIB_PER_GIB).ceil
        end
      end
    end

    # @param ini [IniFile]
    # @raise [MalformedValueError] when `memory=` is not a size WSL accepts
    sig { params(ini: IniFile).void }
    def initialize(ini)
      @ini = ini
      @memory_gib = T.let(memory_of(ini.value(SECTION, "memory")), T.nilable(Integer))
    end

    # @return [Integer, nil] `[wsl2] processors`
    sig { returns(T.nilable(Integer)) }
    def processors
      @ini.value(SECTION, "processors")&.to_i
    end

    # @return [Integer, nil] `[wsl2] memory`, in whole GiB (rounded up)
    sig { returns(T.nilable(Integer)) }
    attr_reader :memory_gib

    # @return [String, nil] `[experimental] autoMemoryReclaim`
    sig { returns(T.nilable(String)) }
    def auto_memory_reclaim
      @ini.value(EXPERIMENTAL_SECTION, "autoMemoryReclaim")
    end

    # A copy with the given keys set. Nil fields are left as they are.
    #
    # @param processors [Integer, nil]
    # @param memory_gib [Integer, nil]
    # @param auto_memory_reclaim [String, nil]
    # @return [WslConfig]
    sig do
      params(processors: T.nilable(Integer), memory_gib: T.nilable(Integer), auto_memory_reclaim: T.nilable(String))
        .returns(WslConfig)
    end
    def with(processors: nil, memory_gib: nil, auto_memory_reclaim: nil)
      ini = @ini
      ini = ini.set(SECTION, "processors", processors.to_s) if processors
      ini = ini.set(SECTION, "memory", "#{memory_gib}GB") if memory_gib
      ini = ini.set(EXPERIMENTAL_SECTION, "autoMemoryReclaim", auto_memory_reclaim) if auto_memory_reclaim
      self.class.new(ini)
    end

    # @return [String] the file content
    sig { returns(String) }
    def render
      @ini.render
    end

    # @return [Array] the members that constitute identity
    sig { override.returns(T::Array[T.anything]) }
    def equality_members
      [render]
    end

    private

    # @param value [String, nil] raw `memory=` value; nil when the file sets none
    # @return [Integer, nil] whole GiB, rounded up
    # @raise [MalformedValueError]
    sig { params(value: T.nilable(String)).returns(T.nilable(Integer)) }
    def memory_of(value)
      return nil if value.nil?

      self.class.parse_memory(value)
    rescue MalformedValueError
      raise MalformedValueError, ".wslconfig has `memory=#{value}`; WSL wants a size like 8GB or 512MB"
    end
  end
end
