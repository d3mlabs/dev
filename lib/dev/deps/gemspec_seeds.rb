# typed: strict
# frozen_string_literal: true

require "open3"
require "pathname"
require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # What an authored gemspec's identity lines start from (dev#941): the
    # author and email from the repository's git config, the homepage from
    # its origin, the license from a LICENSE file whose first words name
    # one. Seeds, not facts: written once into a gemspec dev authors, and
    # the author's to change. Anything the repository cannot tell is empty
    # and renders no line.
    class GemspecSeeds < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      const :authors, T::Array[String], default: []
      const :email, T::Array[String], default: []
      const :homepage, T.nilable(String), default: nil
      const :license, T.nilable(String), default: nil

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [authors, email, homepage, license]
      end

      # Reads the seeds from a project's repository.
      class Reader
        extend T::Sig

        LICENSE_FILE = "LICENSE"
        # The licenses a LICENSE file's opening names unambiguously, to
        # their SPDX identifiers. Anything else is the author's to state.
        LICENSES = T.let(
          [
            [/\bMIT License\b/i, "MIT"],
            [/\bApache License\b.*\bVersion 2\.0\b/im, "Apache-2.0"],
          ].freeze,
          T::Array[[Regexp, String]],
        )
        # The lines of a LICENSE file read for its name: the title and the
        # version line under it, not the body.
        LICENSE_HEAD = 4
        # A git remote's url as a browsable one: `git@host:org/repo.git`
        # and `https://host/org/repo.git` both to `https://host/org/repo`.
        SSH_REMOTE = %r{\Agit@([^:]+):(.+)\z}

        # @param project_root [Pathname] the repository
        sig { params(project_root: Pathname).void }
        def initialize(project_root:)
          @project_root = project_root
        end

        # @return [GemspecSeeds]
        sig { returns(GemspecSeeds) }
        def read
          name = git("config", "user.name")
          email = git("config", "user.email")
          GemspecSeeds.new(
            authors: [name].compact,
            email: [email].compact,
            homepage: homepage(git("remote", "get-url", "origin")),
            license: license,
          )
        end

        private

        # @param args [Array<String>] git's argv
        # @return [String, nil] stdout stripped, nil when git has no answer
        sig { params(args: String).returns(T.nilable(String)) }
        def git(*args)
          # T.unsafe: Sorbet accepts a splat only of statically sized arrays.
          out, _err, status = T.unsafe(Open3).capture3("git", *args, chdir: @project_root.to_s)
          value = out.strip
          status.success? && !value.empty? ? value : nil
        rescue Errno::ENOENT
          nil
        end

        # @param remote [String, nil] origin's url
        # @return [String, nil]
        sig { params(remote: T.nilable(String)).returns(T.nilable(String)) }
        def homepage(remote)
          return nil if remote.nil?

          url = remote.match(SSH_REMOTE) { |m| "https://#{m[1]}/#{m[2]}" } || remote
          url.delete_suffix(".git")
        end

        # @return [String, nil] the SPDX identifier the LICENSE file's head names
        sig { returns(T.nilable(String)) }
        def license
          path = @project_root / LICENSE_FILE
          return nil unless path.file?

          head = path.readlines.first(LICENSE_HEAD).join
          LICENSES.find { |pattern, _id| head.match?(pattern) }&.last
        end
      end
    end
  end
end
