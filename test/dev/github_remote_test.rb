# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/github_remote"

transform!(RSpock::AST::Transformation)
class Dev::GithubRemoteTest < Minitest::Test
  test "a GitHub remote URL names its owner/repo, #{url.strip}" do
    Expect
    Dev::GithubRemote.owner_repo(url) == "d3mlabs/fleet"

    Where
    url                                        | _
    "git@github.com:d3mlabs/fleet.git"         | nil
    "git@github.com:d3mlabs/fleet"             | nil
    "https://github.com/d3mlabs/fleet.git"     | nil
    "https://github.com/d3mlabs/fleet"         | nil
    "ssh://git@github.com/d3mlabs/fleet.git"   | nil
    "https://github.com/d3mlabs/fleet.git\n"   | nil
  end

  test "a remote that is not GitHub's is refused naming the URL: #{url}" do
    When
    Dev::GithubRemote.owner_repo(url)

    Then
    e = raises(Dev::GithubRemote::NotGithubError)
    e.message == "origin remote is not a GitHub URL: #{url}"

    Where
    url                                   | _
    "git@gitlab.com:d3mlabs/fleet.git"    | nil
    "/srv/git/fleet.git"                  | nil
    "https://github.com/d3mlabs"          | nil
  end
end
