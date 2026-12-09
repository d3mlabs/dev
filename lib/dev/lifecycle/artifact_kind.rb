# typed: strict
# frozen_string_literal: true

module Dev
  module Lifecycle
    # What a packager writes and a publisher takes, named so the two sides
    # of a channel are matched when the project loads (dev#552), not at
    # the first `dev deploy`. A packager of dev's own produces one kind;
    # a script's, or a bare `as-is`, is unknown until it runs, and only
    # the publisher's runtime check sees it. A publisher that takes any
    # file (a forge release's asset) declares no kinds at all.
    class ArtifactKind < T::Enum
      extend T::Sig

      enums do
        # A zip or tar tree: what `packager: archive` writes, and what an
        # install unpacks.
        Archive = new("archive")
        # A `.gem`: what `gem build` writes and `gem push` takes.
        Gem = new("gem")
        # A `docker save` tarball: what a registry push takes.
        Image = new("image")
      end

      # The kind with the file it is, as a refusal names it.
      #
      # @return [String]
      sig { returns(String) }
      def to_s
        case self
        when Archive then "archive (.zip or .tar)"
        when Gem then "gem (.gem)"
        when Image then "image (a `docker save` tarball)"
        else
          # simplecov:disable — the enum is closed; T.absurd keeps the static proof.
          T.absurd(self)
          # simplecov:enable
        end
      end

      # The built-in packager that writes this kind, as `packager:` names
      # it; nil when dev has none and only a script or an `as-is` does.
      #
      # @return [String, nil]
      sig { returns(T.nilable(String)) }
      def built_in_packager
        case self
        when Archive then "archive"
        when Gem then "rubygem"
        when Image then nil
        else
          # simplecov:disable — the enum is closed; T.absurd keeps the static proof.
          T.absurd(self)
          # simplecov:enable
        end
      end

      # The kind with its article, for a sentence naming what a target packages.
      #
      # @return [String] "an archive", "a gem", "an image"
      sig { returns(String) }
      def with_article
        word = serialize
        "#{word.start_with?("a", "e", "i", "o", "u") ? "an" : "a"} #{word}"
      end
    end
  end
end
