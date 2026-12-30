# typed: false
# frozen_string_literal: true

# What a recording executor keeps of a `sudo install -m <mode> <staged>
# <destination>` step: the staged copy's content, by destination, read as
# the step runs — `install` copies the file, and PrivilegedSteps removes
# the staged copy once the step has run, so a test reads the content here
# and never the path after the fact.
module RecordedInstalls
  # @return [Hash{String => String}] the content installed, by destination path
  def installed
    @installed ||= {}
  end

  # Record the step's content when the argv is a file install (`install
  # -m <mode> <staged> <destination>`; `install -m <mode> -d <dir>` makes
  # a directory and stages nothing).
  #
  # @param cmd [Array<String>] the argv as run
  # @return [void]
  def record_install(cmd)
    return unless cmd.first(3) == %w[sudo install -m] && cmd.size == 6 && cmd.fetch(4) != "-d"

    installed[cmd.fetch(5)] = File.read(cmd.fetch(4))
    nil
  end
end
