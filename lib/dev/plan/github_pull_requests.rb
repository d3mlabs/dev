# typed: strict
# frozen_string_literal: true

require "json"
require_relative "command_line"

module Dev
  module Plan
    # GitHub Pull Requests API access for a node's pass, via the
    # authenticated `gh` CLI (GithubIssues' boundary, one class per
    # resource): the PR it opens, the reviewer it requests, and what it
    # reads off a dependency's PR — the summary and the diff the brief
    # splices. JSON payloads go through `--input -` so bodies never hit
    # argv.
    class GithubPullRequests
      extend T::Sig

      class Error < RuntimeError; end

      # A PR URL that is not one: `https://github.com/<owner>/<repo>/pull/<n>`
      # is what the store reads off GitHub and the only shape this reads.
      class MalformedUrlError < RuntimeError; end

      PULL_URL = %r{\Ahttps://github\.com/(?<owner_repo>[^/]+/[^/]+)/pull/(?<number>\d+)\z}
      DIFF_ACCEPT = "Accept: application/vnd.github.diff"

      # A pull request as the pass sees it: its number and page, its head
      # and the base it targets — what a rework rebases onto (dev#1333) —
      # the title and body a dependency's summary is read from, and
      # whether it merged — what `apply-workflows` refuses on (dev#1181).
      class Detail < T::Struct
        const :number, Integer
        const :html_url, String
        const :head, String
        const :base, String
        const :title, String
        const :body, String
        const :merged, T::Boolean
      end

      # @param executor [Dev::Plan::CommandLine] CLI boundary (injectable for tests)
      sig { params(executor: T.untyped).void }
      def initialize(executor: CommandLine.new)
        @executor = executor
      end

      # The open PR whose head is `head`, if one exists — what makes a
      # re-run of a pass idempotent (the same branch, the PR refreshed).
      #
      # @param owner_repo [String] "owner/repo"
      # @param head [String] the head branch
      # @return [Detail, nil]
      # @raise [Error] when the list can't be fetched
      sig { params(owner_repo: String, head: String).returns(T.nilable(Detail)) }
      def find_open(owner_repo, head:)
        owner = owner_repo.split("/").fetch(0)
        out = gh_api("repos/#{owner_repo}/pulls?state=open&head=#{owner}:#{head}")
        first = T.cast(JSON.parse(out), T::Array[T::Hash[String, T.untyped]]).first
        first && to_detail(first)
      rescue JSON::ParserError, KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # Open a pull request.
      #
      # @param owner_repo [String] "owner/repo"
      # @param head [String] the head branch
      # @param base [String] the base branch
      # @param title [String]
      # @param body [String]
      # @return [Detail] the PR as created
      # @raise [Error] when creation fails
      sig { params(owner_repo: String, head: String, base: String, title: String, body: String).returns(Detail) }
      def open(owner_repo, head:, base:, title:, body:)
        payload = JSON.generate({ title: title, body: body, head: head, base: base })
        to_detail(JSON.parse(gh_api("repos/#{owner_repo}/pulls", method: "POST", input: payload)))
      rescue JSON::ParserError, KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # Replace a PR's body — a re-run's fresh stamp on the PR it found open.
      #
      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param body [String]
      # @return [void]
      # @raise [Error] when the write fails
      sig { params(owner_repo: String, number: Integer, body: String).void }
      def update_body(owner_repo, number, body:)
        gh_api("repos/#{owner_repo}/pulls/#{number}", method: "PATCH", input: JSON.generate({ body: body }))
      end

      # Request a review from the given logins — the one GitHub event a
      # node's pass makes toward its requester (plans#104, *notification is
      # the surface's*).
      #
      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param logins [Array<String>]
      # @return [void]
      # @raise [Error] when the request is refused (a login that cannot review,
      #   the PR's own author)
      sig { params(owner_repo: String, number: Integer, logins: T::Array[String]).void }
      def request_reviewers(owner_repo, number, logins:)
        payload = JSON.generate({ reviewers: logins })
        gh_api("repos/#{owner_repo}/pulls/#{number}/requested_reviewers", method: "POST", input: payload)
      end

      # A PR by its page URL.
      #
      # @param url [String] `https://github.com/<owner>/<repo>/pull/<n>`
      # @return [Detail]
      # @raise [MalformedUrlError] a URL of another shape
      # @raise [Error] when the PR can't be read
      sig { params(url: String).returns(Detail) }
      def fetch(url)
        owner_repo, number = parse_url(url)
        to_detail(JSON.parse(gh_api("repos/#{owner_repo}/pulls/#{number}")))
      rescue JSON::ParserError, KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # A PR's unified diff, as GitHub renders it.
      #
      # @param url [String] `https://github.com/<owner>/<repo>/pull/<n>`
      # @return [String]
      # @raise [MalformedUrlError] a URL of another shape
      # @raise [Error] when the diff can't be read
      sig { params(url: String).returns(String) }
      def diff(url)
        owner_repo, number = parse_url(url)
        gh_api("repos/#{owner_repo}/pulls/#{number}", headers: [DIFF_ACCEPT])
      end

      private

      # @param url [String]
      # @return [Array(String, Integer)] "owner/repo" and the PR number
      # @raise [MalformedUrlError]
      sig { params(url: String).returns([String, Integer]) }
      def parse_url(url)
        match = PULL_URL.match(url)
        raise MalformedUrlError, "not a pull request URL: #{url}" unless match

        [T.must(match[:owner_repo]), Integer(T.must(match[:number]))]
      end

      # @param data [Hash] a pull request object
      # @return [Detail]
      # @raise [KeyError] when a field is missing
      sig { params(data: T::Hash[String, T.untyped]).returns(Detail) }
      def to_detail(data)
        Detail.new(
          number: Integer(data.fetch("number")),
          html_url: data.fetch("html_url").to_s,
          head: data.fetch("head").fetch("ref").to_s,
          base: data.fetch("base").fetch("ref").to_s,
          title: data.fetch("title").to_s,
          body: data["body"].to_s,
          # `merged_at` is on the list objects too, where `merged` is not.
          merged: !data["merged_at"].nil?,
        )
      end

      # @param path [String] API path
      # @param method [String, nil] HTTP method (nil = GET)
      # @param input [String, nil] JSON payload piped to stdin
      # @param headers [Array<String>] extra `-H` headers
      # @return [String] response body
      # @raise [Error] on any gh failure
      sig { params(path: String, method: T.nilable(String), input: T.nilable(String), headers: T::Array[String]).returns(String) }
      def gh_api(path, method: nil, input: nil, headers: [])
        argv = ["gh", "api"]
        argv += ["-X", method] if method
        headers.each { |header| argv += ["-H", header] }
        argv += ["--input", "-"] if input
        argv << path
        out, err, ok = @executor.capture(*argv, stdin: input)
        return out if ok

        raise Error, "gh CLI not found — install it with: brew install gh" if err.include?("No such file")
        raise Error, "gh is not authenticated — run: gh auth login" if err.include?("gh auth login")

        raise Error, "gh api #{path} failed: #{err.strip}"
      end
    end
  end
end
