# typed: false
# frozen_string_literal: true

# How a fake child ended, as a `Process::Status`: a value only the kernel
# makes, so each is one captured from a shell that ended that way — by
# the exit code, or by the interrupt — once per run, then handed to every
# fake that ends so (dev#1271).
module CapturedStatus
  class << self
    # @param code [Integer, :interrupted] the exit code, or the end by SIGINT
    # @return [Process::Status]
    def of(code)
      @statuses ||= {}
      @statuses[code] ||= begin
        script = code == :interrupted ? "kill -INT $$" : "exit #{code}"
        Process.wait2(Process.spawn("sh", "-c", script, in: File::NULL, out: File::NULL, err: File::NULL)).fetch(1)
      end
    end
  end
end unless defined?(CapturedStatus)
