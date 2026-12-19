# typed: strict
# frozen_string_literal: true

module Dev
  # The "owner/repo" a git remote URL names on GitHub — the ssh form
  # (`git@github.com:owner/repo.git`) and the https form
  # (`https://github.com/owner/repo`), with or without `.git`. The one
  # place a checkout's origin is read as a GitHub repo, so the plan
  # workspace and the fleet builder agree on what a remote spells.
  module GithubRemote
    extend T::Sig

    # The URL is not a GitHub remote's.
    class NotGithubError < ArgumentError; end

    URL = %r{github\.com[:/](?<owner>[^/]+)/(?<repo>[^/\s]+?)(?:\.git)?\z}

    class << self
      extend T::Sig

      # @param url [String] a remote's URL, as `git remote get-url` prints it
      # @return [String] "owner/repo"
      # @raise [NotGithubError]
      sig { params(url: String).returns(String) }
      def owner_repo(url)
        match = url.strip.match(URL)
        raise NotGithubError, "origin remote is not a GitHub URL: #{url.strip}" unless match

        "#{match[:owner]}/#{match[:repo]}"
      end
    end
  end
end
