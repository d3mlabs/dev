# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/catalogue"
require "dev/version"
require "pathname"
require "yaml"

# The one place a vendor is named is the catalogue (dev#1073): dev's
# code drives "the provider", whatever the deployment names. A vendor
# name leaking into lib/ is the start of a branch on one, and this test
# is the gate. Two spellings are not a vendor's and are excused: the
# `.cursor/` directory tree (a path convention the IDE owns, which the
# plan, skills and learnings features write under) and the English
# noun in "the cursor" (shell completion's word under it). The IDE's
# own name is capitalized and the catalogue key is not, so the match is
# case-sensitive.
transform!(RSpock::AST::Transformation)
class Dev::Agent::VendorNeutralityTest < Minitest::Test
  LIB = Pathname(Dev::Version::ROOT) / "lib"

  test "no catalogue vendor name, nor any vendor's executable, appears in lib/ outside the catalogue file" do
    Given "the catalogue's names and the executables its rows start"
    rows = YAML.safe_load(Dev::Agent::Catalogue::SHIPPED_PATH.read)
    words = rows.keys + rows.values.map { |row| row.fetch("command").first }
    patterns = words.uniq.map { |word| /(?<![\w.\/-])#{Regexp.escape(word)}(?![\w-])/ }

    When "every Ruby file under lib/ is read, the excused spellings set aside"
    offenders = LIB.glob("**/*.rb").flat_map do |file|
      file.each_line.with_index(1).filter_map do |line, number|
        cleaned = line.gsub(%r{\.cursor(?=/|\b)}, "").gsub(/\bthe cursor\b/, "")
        hit = patterns.find { |pattern| cleaned.match?(pattern) }
        hit && "#{file.relative_path_from(LIB)}:#{number}: #{line.strip}"
      end
    end

    Then
    words.size >= 5
    offenders == []
  end
end
