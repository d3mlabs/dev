# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::CheckoutsTest < Minitest::Test
  # The driver's checkout and a `dev clone` layout holding one other repo,
  # its owner and name cased as the filesystem has them. Returns [checkouts, dir].
  def build_env(dir, origin_repo: "d3mlabs/demo")
    project = Pathname(dir) / "repo"
    FileUtils.mkdir_p(project)
    search_root = Pathname(dir) / "src"
    FileUtils.mkdir_p(search_root / "github.com" / "D3MLabs" / "Other" / ".git")
    FileUtils.mkdir_p(search_root / "github.com" / "D3MLabs" / "no-git")
    Dev::Plan::Checkouts.new(
      project_root: project, origin_repo: origin_repo, repository_locks: Dev::Plan::LockDir.new(dir: Pathname(dir) / "repos"), search_root: search_root,
    )
  end

  test "locate answers #{label}" do
    Given
    dir = Dir.mktmpdir("dev-plan-checkouts-")
    checkouts = build_env(dir)

    Expect
    checkouts.locate(owner_repo) == (expected && Pathname(dir) / expected)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                                  | owner_repo          | expected
    "the driver's own checkout for its origin"             | "d3mlabs/demo"      | "repo"
    "the origin matched as GitHub does, case apart"        | "D3MLabs/Demo"      | "repo"
    "the cloned checkout under the search root"            | "d3mlabs/other"     | "src/github.com/D3MLabs/Other"
    "nothing for a directory that is no checkout"          | "d3mlabs/no-git"    | nil
    "nothing for a repo never cloned"                      | "d3mlabs/absent"    | nil
    "nothing for an owner never cloned"                    | "nobody/other"      | nil
    "nothing for a malformed name"                         | "demo"              | nil
  end

  test "a driver whose checkout has no origin still finds cloned repos" do
    Given
    dir = Dir.mktmpdir("dev-plan-checkouts-")
    checkouts = build_env(dir, origin_repo: nil)

    Expect
    checkouts.locate("d3mlabs/other") == Pathname(dir) / "src/github.com/D3MLabs/Other"
    checkouts.locate("d3mlabs/demo").nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "checkout is the located checkout as a node's passes use it, rooted there; nil where locate finds nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-checkouts-")
    checkouts = build_env(dir)

    Expect
    checkouts.checkout("d3mlabs/other").is_a?(Dev::Plan::NodeCheckout)
    checkouts.checkout("d3mlabs/other").root == Pathname(dir) / "src/github.com/D3MLabs/Other"
    checkouts.checkout("d3mlabs/demo").root == Pathname(dir) / "repo"
    checkouts.checkout("d3mlabs/absent").nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the search root is $DEV_CD_ROOT when set, else ~/src" do
    Expect
    Dev::Plan::Checkouts.default_search_root(env: { "DEV_CD_ROOT" => "/var/tmp/code" }) == Pathname("/var/tmp/code")
    Dev::Plan::Checkouts.default_search_root(env: { "DEV_CD_ROOT" => "" }) == Pathname(Dir.home) / "src"
    Dev::Plan::Checkouts.default_search_root(env: {}) == Pathname(Dir.home) / "src"
  end
end
