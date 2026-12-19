# typed: false
# frozen_string_literal: true

require "test_helper"
require "open3"
require "pathname"
require "tmpdir"
require "support/fleet_fixtures"
require "dev/fleet/plan"
require "dev/fleet/plan_archive"
require "dev/lifecycle/unpacker"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::PlanArchiveTest < Minitest::Test
  include FleetFixtures

  ARCHIVE = Dev::Fleet::PlanArchive

  def setup
    @root = Pathname.new(Dir.mktmpdir)
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  # The stage `dev build fleet` fills: a directory holding `plan.yml`.
  #
  # @return [Pathname] the stage
  def stage(plan = fleet_plan)
    dir = @root / "stage"
    dir.mkpath
    (dir / Dev::Fleet::Plan::FILE_NAME).write(plan.render)
    dir
  end

  # The release archive `dev release` ships: the stage zipped, as the
  # `archive` packager writes it.
  #
  # @return [Pathname] the zip
  def zipped(plan = fleet_plan)
    dir = stage(plan)
    zip = @root / "fleet-2.4.0.zip"
    _out, err, status = Open3.capture3("zip", "-q", "-r", zip.to_s, ".", chdir: dir.to_s)
    raise "zip failed: #{err}" unless status.success?

    zip
  end

  test "the plan is read from the release archive, unpacked into a directory of its own and left as it was" do
    Given
    zip = zipped

    When
    plan = ARCHIVE.new.read(zip)

    Then
    plan == fleet_plan
    plan.generation.to_s == "d3mlabs/fleet@2.4.0"
    zip.file?
    @root.children.map { |child| child.basename.to_s }.sort == ["fleet-2.4.0.zip", "stage"]
  end

  test "the plan is read from the stage directory" do
    Expect
    ARCHIVE.new.read(stage) == fleet_plan
  end

  test "the plan is read from the plan.yml itself" do
    Expect
    ARCHIVE.new.read(stage / "plan.yml") == fleet_plan
  end

  test "a path that does not exist is refused naming what the argument can be" do
    When
    ARCHIVE.new.read(@root / "nowhere.zip")

    Then
    e = raises(ARCHIVE::NoPlanError)
    e.message == "no plan at #{@root}/nowhere.zip: name the fleet's release archive, its stage, or its plan.yml"
  end

  test "a directory without a plan.yml is refused" do
    Given
    (@root / "empty").mkpath

    When
    ARCHIVE.new.read(@root / "empty")

    Then
    e = raises(ARCHIVE::NoPlanError)
    e.message == "no plan.yml in #{@root}/empty: not a fleet's archive or stage"
  end

  test "an archive holding no plan.yml is refused" do
    Given "a zip of something else"
    dir = @root / "other"
    dir.mkpath
    (dir / "README").write("not a fleet\n")
    zip = @root / "other.zip"
    Open3.capture3("zip", "-q", "-r", zip.to_s, ".", chdir: dir.to_s)

    When
    ARCHIVE.new.read(zip)

    Then
    e = raises(ARCHIVE::NoPlanError)
    e.message.start_with?("no plan.yml in ")
    e.message.end_with?("/plan: not a fleet's archive or stage")
  end

  test "a file that is neither a plan nor an archive dev packs is the unpacker's refusal" do
    Given
    (@root / "plan.7z").write("")

    When
    ARCHIVE.new.read(@root / "plan.7z")

    Then
    raises(Dev::Lifecycle::Unpacker::UnknownArchiveFormatError)
  end

  test "a plan of a schema this dev does not read is refused as the plan refuses it, naming `dev up`" do
    Given
    dir = @root / "newer"
    dir.mkpath
    (dir / "plan.yml").write("schema: 2\ngeneration: {}\n")

    When
    ARCHIVE.new.read(dir)

    Then
    e = raises(Dev::Fleet::Plan::UnknownSchemaError)
    e.message == "the plan is schema 2, and this dev reads schema 1 — a newer dev wrote it; run `dev up` on this host"
  end
end
