# typed: false
# frozen_string_literal: true

require "json"
require "pathname"
require "dev/lifecycle"

# A scripted stand-in for Dev::Lifecycle::Gh — the one true boundary of the
# deployment ledger, the forge behind it not reproducible in a temp dir.
# Answers are registered per argv prefix and consumed in order; every call
# is recorded (argv and the body piped to stdin) so a test asserts what
# dev asked the forge, not just what it got back. An argv nothing answers
# raises, so a test that forgot a step fails loudly instead of passing on
# nil. What an answered `release upload` attached is kept and served to
# `release download`, as the forge keeps it: a test of a deploy after a
# release reads back the bytes the release put up.
class FakeGh < Dev::Lifecycle::Gh
  Call = Struct.new(:argv, :stdin, keyword_init: true)

  attr_reader :calls

  DOWNLOAD = ["release", "download"].freeze
  UPLOAD = ["release", "upload"].freeze
  RUN_DOWNLOAD = ["run", "download"].freeze

  def initialize(root: Pathname("/nonexistent/checkout"))
    super(root:)
    @answers = []
    @assets = Hash.new { |hash, tag| hash[tag] = {} }
    @artifacts = {}
    @calls = []
  end

  # The assets a tag's release serves to `gh release download`: each
  # `--pattern` asked for is written under `--dir` with these bytes, as gh
  # would; a pattern naming none is gh's refusal.
  #
  # @param tag [String] the tag's name (`v1.2.0`)
  # @param assets [Hash{String => String}] asset name → bytes
  # @return [FakeGh] self
  def serves(tag, assets)
    @assets[tag].merge!(assets)
    self
  end

  # The workflow artifact a run serves to `gh run download --name`: its
  # files are written under `--dir` with these bytes, and a file already
  # there is gh's refusal — gh extracts and never overwrites. A run with
  # no artifact registered falls back to the scripted answers.
  #
  # @param run_id [Integer]
  # @param name [String] the artifact's name
  # @param files [Hash{String => String}] file name → bytes
  # @return [FakeGh] self
  def carries(run_id, name, files)
    @artifacts[[run_id.to_s, name]] = files
    self
  end

  # @param prefix [Array<String>] the leading words of an argv this answers
  # @param stdout [String, Hash, Array] what gh prints (objects are JSON-encoded)
  # @return [FakeGh] self, for chaining
  def answers(prefix, with:)
    @answers << [prefix, with.is_a?(String) ? with : JSON.generate(with), nil]
    self
  end

  # @param prefix [Array<String>]
  # @param stderr [String] gh's complaint
  # @return [FakeGh] self
  def refuses(prefix, with:)
    @answers << [prefix, nil, with]
    self
  end

  # The repo gh resolves for the checkout, the first thing the ledger asks.
  def resolving(repo)
    answers(["repo", "view"], with: "#{repo}\n")
  end

  def capture(argv, stdin: nil)
    @calls << Call.new(argv:, stdin:)
    return download(argv) if argv.first(DOWNLOAD.size) == DOWNLOAD
    return run_download(argv) if argv.first(RUN_DOWNLOAD.size) == RUN_DOWNLOAD && @artifacts.key?(artifact_key(argv))

    out = answer(argv)
    attach(argv) if argv.first(UPLOAD.size) == UPLOAD
    out
  end

  # The assets a tag's release holds, as uploaded: name → bytes.
  #
  # @param tag [String]
  # @return [Hash{String => String}]
  def assets(tag)
    @assets[tag].dup
  end

  # The downloads asked of each tag so far, as asset names in argv order.
  #
  # @param tag [String]
  # @return [Array<Array<String>>] one entry per `gh release download` call
  def downloaded(tag)
    @calls.select { |call| call.argv.first(DOWNLOAD.size + 1) == DOWNLOAD + [tag] }
      .map { |call| call.argv.each_cons(2).filter_map { |flag, value| value if flag == "--pattern" } }
  end

  # A streamed gh (`run watch`) consumes its scripted answer the same way;
  # what it would have printed goes nowhere, as the operator's terminal is
  # not under test.
  def stream(argv)
    capture(argv)
    nil
  end

  # The bodies dev posted, parsed, in call order.
  def posted
    @calls.select { |call| call.stdin }.map { |call| JSON.parse(call.stdin) }
  end

  # The API paths dev called, in order (the `repo view` excluded).
  def paths
    @calls.select { |call| call.argv.first == "api" }.map { |call| call.argv.last }
  end

  private

  # The scripted answer to an argv, consumed; a refusal raises as gh's
  # failure does.
  #
  # @param argv [Array<String>]
  # @return [String] what gh prints
  def answer(argv)
    index = @answers.index { |prefix, _out, _err| argv.first(prefix.size) == prefix }
    raise "FakeGh: nothing answers gh #{argv.join(" ")}" if index.nil?

    _prefix, out, err = @answers.delete_at(index)
    raise Dev::Lifecycle::Gh::CommandFailedError, "gh #{argv.join(" ")} failed in #{root}: #{err}" if err

    out
  end

  # `gh release upload <tag> <file>… --clobber`: keep each file's bytes
  # under its name, replacing an asset of the same name, as the forge does.
  #
  # @param argv [Array<String>]
  # @return [void]
  def attach(argv)
    files = argv.drop(UPLOAD.size + 1).reject { |word| word.start_with?("--") }
    serves(argv.fetch(UPLOAD.size), files.to_h { |file| [File.basename(file), File.binread(file)] })
  end

  # `gh release download <tag> --dir D --clobber --pattern P…`: write each
  # served asset the patterns name into D, or refuse as gh does for a tag
  # with no release or a pattern matching no asset.
  #
  # @param argv [Array<String>]
  # @return [String] what gh prints: nothing
  def download(argv)
    tag = argv.fetch(2)
    raise Dev::Lifecycle::Gh::CommandFailedError, "gh #{argv.join(" ")} failed in #{root}: release not found" unless @assets.key?(tag)

    dir = Pathname(argv.fetch(argv.index("--dir") + 1))
    patterns = argv.each_cons(2).filter_map { |flag, value| value if flag == "--pattern" }
    patterns.each do |pattern|
      # The real gh matches a glob; dev escapes each name to match itself,
      # so the escape is undone to find the asset.
      name = pattern.gsub(/\\(.)/, '\1')
      bytes = @assets[tag][name]
      raise Dev::Lifecycle::Gh::CommandFailedError, "gh #{argv.join(" ")} failed in #{root}: no assets match the file pattern" if bytes.nil?

      (dir / name).binwrite(bytes)
    end
    ""
  end

  # `gh run download <id> --name N --dir D`: write the artifact's files
  # into D, refusing as gh does when one is already there.
  #
  # @param argv [Array<String>]
  # @return [String] what gh prints: nothing
  def run_download(argv)
    dir = Pathname(argv.fetch(argv.index("--dir") + 1))
    @artifacts.fetch(artifact_key(argv)).each do |name, bytes|
      if (dir / name).exist?
        raise Dev::Lifecycle::Gh::CommandFailedError,
          "gh #{argv.join(" ")} failed in #{root}: error extracting \"#{name}\": openat #{name}: file exists"
      end

      (dir / name).binwrite(bytes)
    end
    ""
  end

  # @param argv [Array<String>] a `run download` argv
  # @return [Array(String, String)] the run id and the `--name`
  def artifact_key(argv)
    [argv.fetch(RUN_DOWNLOAD.size), argv.fetch(argv.index("--name") + 1)]
  end
end
