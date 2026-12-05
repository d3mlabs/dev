# typed: strict
# frozen_string_literal: true

require "open3"
require_relative "declarations"
require_relative "git_remote"
require_relative "package"
require_relative "package_address"
require_relative "package_version"
require_relative "repository"

module Dev
  module Deps
    # Reports git-hosted dependencies: the discrete universe is the remote's
    # refs, the continuous space is its commit SHAs.
    #
    # find enumerates every tag and branch head via one `git ls-remote` call —
    # each version is the resolved full SHA carrying the ref it resolved from
    # as a fact, which is what GitScheme's tag/branch matching selects on.
    # Commit SHAs are unreachable by enumeration (`ls-remote` lists refs,
    # never reachable commits), so a commit pin arrives as the declaration's
    # revision and is lifted by at — pure, no network: a full SHA is
    # self-certifying as an address, and existence surfaces at fetch time.
    # Git SHAs are identifiers, not integrity hashes — digest is nil; the
    # SHA is each version's source, the one reference a checkout of exactly
    # that tree takes.
    class GitRepository < Repository
      extend T::Sig

      class RefResolutionError < PackageNotFoundError; end

      # Report a git dependency's universe: every tag and branch head,
      # resolved to full SHAs.
      #
      # @param id [PackageAddress] coordinate is the GitRemote
      # @return [Package] one version per ref, the ref riding as a fact
      # @raise [RefResolutionError] if the remote's refs cannot be listed
      sig { override.params(id: PackageAddress).returns(Package) }
      def find(id)
        repo_url = T.cast(id.coordinate, GitRemote).url
        refs = enumerate_refs(repo_url)
        raise RefResolutionError, "no refs listable for #{id.name} at #{repo_url}" if refs.empty?

        Package.new(
          id: id,
          versions: refs.map do |ref, sha|
            PackageVersion.new(
              version: sha,
              source: sha,
              metadata: { "repo" => repo_url, "ref" => ref },
              # A checked-out source tree carries no manifest dev reads;
              # consumers declare what they need alongside it.
              declarations: Declarations::Resolved.new([]),
            )
          end,
        )
      end

      # @param pin [Dependency] a pin of a git repository
      # @return [PackageAddress] the repository it was resolved from
      sig { override.params(pin: Dependency).returns(PackageAddress) }
      def address_of(pin)
        PackageAddress.new(integration: pin.integration, name: pin.name, coordinate: GitRemote.new(url: pin.metadata.fetch("repo").to_s))
      end

      # Lift a commit SHA into a version. Pure — no network: the SHA is the
      # version, the author already chose it, and a bad address surfaces at
      # fetch time exactly like a force-pushed ref would.
      #
      # @param id [PackageAddress] coordinate is the GitRemote
      # @param revision [String] full 40-char commit SHA (DSL-validated)
      # @return [PackageVersion]
      sig { override.params(id: PackageAddress, revision: String).returns(PackageVersion) }
      def at(id, revision)
        PackageVersion.new(
          version: revision,
          source: revision,
          metadata: { "repo" => T.cast(id.coordinate, GitRemote).url },
          declarations: Declarations::Resolved.new([]),
        )
      end

      private

      # List every tag and branch head with its commit SHA, in one call.
      #
      # Annotated tags list twice — the tag object and a peeled "<ref>^{}"
      # line pointing at the commit; the peeled SHA wins, because the commit
      # is what a checkout materializes.
      #
      # @param repo [String] git remote URL
      # @return [Hash{String => String}] ref name (unprefixed) -> full SHA
      # @raise [RefResolutionError] if ls-remote fails
      sig { params(repo: String).returns(T::Hash[String, String]) }
      def enumerate_refs(repo)
        out, err, status = Open3.capture3("git", "ls-remote", "--tags", "--heads", repo)
        raise RefResolutionError, "git ls-remote failed for #{repo}: #{err}" unless status.success?

        out.lines.each_with_object({}) do |line, refs|
          sha, refname = line.split
          next unless sha && refname

          peeled = refname.end_with?("^{}")
          name = refname.delete_suffix("^{}").sub(%r{\Arefs/(tags|heads)/}, "")
          refs[name] = sha if peeled || !refs.key?(name)
        end
      end
    end
  end
end
