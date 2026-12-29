# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/lifecycle/channel"
require "dev/lifecycle/gh"
require "dev/lifecycle/git_state"
require "dev/lifecycle/github_releases"
require "dev/lifecycle/head_strategy"
require "dev/lifecycle/publisher"
require "dev/lifecycle/receipt"
require "dev/lifecycle/release_tag"
require "dev/lifecycle/shipment"
require "dev/lifecycle/track"
require "dev/lifecycle/unpacker"
require_relative "formula_file"
require_relative "formula_render"
require_relative "tap"
require_relative "tap_clone"

module Dev
  module Deps
    # The write side of the brew integration: the `deploy brew` channel a
    # project gets by pinning a formula from a tap. One target, one
    # formula, named alike: for each shipment, the formula
    # `Formula/<target>.rb` of the tap gets `url` = that build's release
    # asset and `sha256` = the digest `release.json` records, and the
    # rewritten formulas are committed and pushed together.
    #
    # A formula's **regions** (FormulaFile::Region) are rendered from the
    # shipment by FormulaRender, each when the formula carries its markers
    # (dev#914, dev#917): `# dev:deps` gets the `depends_on` edges and
    # `# dev:resources` the vendored gems, both from what the build
    # installs at a destination (its release entry's `deps`, so the
    # formula says what the release said, not what the deploying host's
    # lock says); `# dev:install` gets the tree whole into
    # `libexec/<target>`, the carried pins' sidecar when the shipment
    # carries any (dev#916), the gems vendored into libexec when the build
    # installs any, and one `bin.install_symlink` per executable in the
    # archive's `bin/`. The archive is unpacked into the channel's scratch
    # to be read. What is outside the markers is the author's and is left
    # byte for byte; a formula without a region's markers keeps that part
    # as written.
    #
    # Releases only: a formula points at a release asset by tag, so a
    # working artifact from the store is refused; the channel is reached
    # with `dev deploy brew --release <version>`. A formula the tap has
    # none of is authored whole (FormulaRender#whole) — class, `desc`,
    # `homepage`, the stable spec, the three regions — and is thereafter
    # the author's to edit outside its markers.
    #
    # The destination is the channel's `tap:` option (`brew: { tap:
    # owner/repo }` under the channel in dev.yml) or, absent, the one tap
    # the lock pins formulae from — where a project pins from and where it
    # publishes to are two facts, and only the second is the channel's
    # (dev#919). The publisher writes to its own clone of the tap in the
    # channel's scratch (TapClone), never to the brew prefix's tap. The
    # asset urls are the forge's own answer. The receipt is the tap's
    # commit, and its hint the upgrade line the operator runs next.
    #
    # Separate from BrewRepository, the read side: `brew info` and git over
    # a clone share nothing, so the two change for different reasons.
    #
    # The channel's head is pointed: a formula's stable `url`/`sha256` is
    # the pointer `brew install <formula>` follows, and this publisher is
    # what moves it — to the release's asset on a deploy, back to a
    # previous release's when that release is deployed again.
    class BrewPublisher
      extend T::Sig
      include Lifecycle::Publisher

      # A shipment from the store: a formula cannot point at a working artifact.
      class WorkingArtifactError < RuntimeError; end

      # No `tap:` option, and the lock pins no formula from a tap.
      class NoTapError < RuntimeError; end

      # No `tap:` option, and the lock pins formulae from several taps.
      class AmbiguousTapError < RuntimeError; end

      # A `tap:` option that is not an `owner/repo` string.
      class InvalidTapOptionError < ArgumentError; end

      # The channel's name: the integration's.
      CHANNEL = "brew"

      # The channel option naming the destination tap.
      TAP_OPTION = "tap"
      # How the option is spelled in a fix.
      TAP_OPTION_FIX = T.let("#{CHANNEL}: { #{TAP_OPTION}: owner/repo }".freeze, String)
      TAP_NAME = %r{\A[^/\s]+/[^/\s]+\z}

      # Where a shipment's archive is unpacked to be read, under the scratch.
      ARCHIVES_DIR = "archives"

      # Builds the clone of a tap at a directory in the scratch.
      TapCloneFactory = T.type_alias { T.proc.params(tap: Tap, dir: Pathname).returns(TapClone) }
      # The production factory: dev's own clone over real git.
      DEFAULT_TAP_CLONES = T.let(->(tap, dir) { TapClone.new(tap:, dir:) }, TapCloneFactory)

      # @param project_root [Pathname] the checkout `gh` resolves the release's repo from
      # @param taps [Array<Tap>] the taps the lock pins formulae from (Registry.publishers' context)
      # @param releases [Lifecycle::GithubReleases] the release archive the asset urls are read from
      # @param unpacker [Lifecycle::Unpacker] what opens an archive so its install can be rendered
      # @param render [FormulaRender] what a region reads as
      # @param tap_clones [TapCloneFactory] builds the clone the formulas
      #   are written in; injected so a test publishes over a scripted clone
      sig do
        params(
          project_root: Pathname, taps: T::Array[Tap], releases: Lifecycle::GithubReleases, unpacker: Lifecycle::Unpacker, render: FormulaRender,
          tap_clones: TapCloneFactory,
        ).void
      end
      def initialize(project_root:, taps:, releases: Lifecycle::GithubReleases.new(gh: Lifecycle::Gh.new(root: project_root)),
        unpacker: Lifecycle::Unpacker.new, render: FormulaRender.new, tap_clones: DEFAULT_TAP_CLONES)
        @project_root = project_root
        @taps = taps
        @releases = releases
        @unpacker = unpacker
        @render = render
        @tap_clones = tap_clones
      end

      # Point each shipment's formula at its release asset, render the
      # regions of each that opts in, author each the tap has none of,
      # commit and push.
      #
      # @param shipments [Array<Lifecycle::Shipment>] a release's archives, in the channel's accept order
      # @param channel [Lifecycle::Channel]
      # @param track [Lifecycle::Track] what the refusal of a working artifact names
      # @param scratch [Pathname] where the tap's clone lives
      # @return [Lifecycle::Receipt] the tap's commit and the formulas it moved, or that nothing moved; the upgrade line as its hint
      # @raise [WorkingArtifactError]
      # @raise [NoTapError]
      # @raise [AmbiguousTapError]
      # @raise [InvalidTapOptionError]
      # @raise [FormulaFile::NoStableSpecError]
      # @raise [FormulaFile::UnterminatedRegionError]
      # @raise [FormulaRender::MissingGemDigestError]
      # @raise [Lifecycle::Unpacker::UnpackFailedError] and its siblings, for an archive that opts in
      # @raise [Lifecycle::GithubReleases::Error] an asset the release does not carry, a refused read
      # @raise [Lifecycle::Git::CommandFailedError] the tap unreachable, or a push it refuses
      sig do
        override.params(shipments: T::Array[Lifecycle::Shipment], channel: Lifecycle::Channel, track: Lifecycle::Track, scratch: Pathname)
          .returns(Lifecycle::Receipt)
      end
      def publish(shipments, channel:, track:, scratch:)
        tag = release_tag(shipments, channel:, track:)
        tap = destination(channel)
        clone = @tap_clones.call(tap, clone_dir(scratch, tap))
        clone.sync!

        formulas = shipments.map { |shipment| clone.formula(shipment.name) }
        rewritten = shipments.zip(formulas).filter_map { |shipment, formula| point(T.must(formula), shipment, tag, scratch) }
        names = shipments.map(&:name).join(", ")
        hint = upgrade_hint(tap, formulas)
        return Lifecycle::Receipt.new(summary: "#{tap.name} already points at #{tag}: #{names}", hint:) if rewritten.empty?

        clone.commit!(message: "#{rewritten.map(&:name).join(", ")}: #{tag.version}", files: rewritten)
        clone.push!
        Lifecycle::Receipt.new(summary: "#{tap.name}@#{clone.head[0, Lifecycle::GitState::SHORT_SHA_LENGTH]}: #{rewritten.map(&:name).join(", ")} → #{tag}", hint:)
      end

      # Pointed: the formula's stable spec is the pointer.
      sig { override.returns(Lifecycle::HeadStrategy) }
      def head_strategy
        Lifecycle::HeadStrategy::Pointed
      end

      # An archive: the formula's `url` is unpacked by brew.
      sig { override.returns(T.nilable(T::Array[Lifecycle::ArtifactKind])) }
      def takes
        [Lifecycle::ArtifactKind::Archive]
      end

      # The declaration as `dev help` renders it.
      sig { returns(String) }
      def to_s
        CHANNEL
      end

      private

      # What the operator runs next: the shipments' formulas, fully
      # qualified, after a `brew update` that fetches the push. Roots only,
      # since brew upgrades an outdated dependency along with its dependent:
      # a formula another shipment's formula `depends_on` is left out.
      #
      # @param tap [Tap]
      # @param formulas [Array<FormulaFile>] the shipments' formulas, in the channel's order
      # @return [String]
      sig { params(tap: Tap, formulas: T::Array[FormulaFile]).returns(String) }
      def upgrade_hint(tap, formulas)
        depended_on = formulas.flat_map(&:dependencies)
        roots = formulas.reject { |formula| depended_on.include?(formula.name) }
        "To update locally: brew update && brew upgrade #{roots.map { |formula| "#{tap.name}/#{formula.name}" }.join(" ")}"
      end

      # The tag the shipments are a release of.
      #
      # @param shipments [Array<Lifecycle::Shipment>] non-empty, as the verb selects
      # @param channel [Lifecycle::Channel]
      # @param track [Lifecycle::Track]
      # @return [Lifecycle::ReleaseTag]
      # @raise [WorkingArtifactError]
      sig { params(shipments: T::Array[Lifecycle::Shipment], channel: Lifecycle::Channel, track: Lifecycle::Track).returns(Lifecycle::ReleaseTag) }
      def release_tag(shipments, channel:, track:)
        shipment = T.must(shipments.first)
        provenance = shipment.provenance
        case provenance
        when Lifecycle::Provenance::Release then provenance.tag
        when Lifecycle::Provenance::Store
          raise WorkingArtifactError,
            "deploy #{channel} received #{shipment} from the store (the #{track} track): a formula points at a release asset, " \
              "never at a working artifact — cut one with `dev release <version>`, then `dev deploy #{channel} --release <version>`"
        else
          # simplecov:disable — the sealed provenance has no other variant;
          # T.absurd keeps the static proof.
          T.absurd(provenance)
          # simplecov:enable
        end
      end

      # The channel's `tap:`, or the one tap the lock pins from. A named
      # tap the lock also pins from is taken as the lock has it (its url,
      # for a local tap); one the lock does not pin from is reached by
      # name.
      #
      # @param channel [Lifecycle::Channel]
      # @return [Tap]
      # @raise [NoTapError]
      # @raise [AmbiguousTapError]
      # @raise [InvalidTapOptionError]
      sig { params(channel: Lifecycle::Channel).returns(Tap) }
      def destination(channel)
        named = named_tap(channel)
        return @taps.find { |tap| tap.name == named } || Tap.new(name: named) unless named.nil?

        case @taps.length
        when 1 then T.must(@taps.first)
        when 0
          raise NoTapError,
            "deploy #{CHANNEL} publishes to the channel's tap, and this channel names none: this lock pins formulae from no tap, " \
              "so name the destination under the channel in dev.yml (`#{TAP_OPTION_FIX}`)"
        else
          raise AmbiguousTapError,
            "deploy #{CHANNEL} publishes to the channel's tap, and this channel names none: this lock pins formulae from " \
              "#{@taps.length} (#{@taps.map(&:name).join(", ")}), so name the destination under the channel in dev.yml " \
              "(`#{TAP_OPTION_FIX}`)"
        end
      end

      # The `tap:` option's value, when the channel carries one.
      #
      # @param channel [Lifecycle::Channel]
      # @return [String, nil]
      # @raise [InvalidTapOptionError]
      sig { params(channel: Lifecycle::Channel).returns(T.nilable(String)) }
      def named_tap(channel)
        raw = channel.options[TAP_OPTION]
        return nil if raw.nil?
        return raw if raw.is_a?(String) && TAP_NAME.match?(raw)

        raise InvalidTapOptionError,
          "channel 'deploy #{channel}': `#{TAP_OPTION_FIX}` names the tap the formulas are published to, got #{raw.inspect}"
      end

      # Where the tap's clone lives in the scratch: brew's own layout,
      # `<user>/homebrew-<repo>`.
      #
      # @param scratch [Pathname]
      # @param tap [Tap]
      # @return [Pathname]
      sig { params(scratch: Pathname, tap: Tap).returns(Pathname) }
      def clone_dir(scratch, tap)
        user, repo = tap.name.split("/", 2)
        scratch / T.must(user) / "homebrew-#{repo}"
      end

      # Point a formula at a shipment's asset and render each region it
      # carries, each when it does not already read so; author the
      # formula whole when the tap has none.
      #
      # @param formula [FormulaFile]
      # @param shipment [Lifecycle::Shipment] its archive's name is the asset's
      # @param tag [Lifecycle::ReleaseTag]
      # @param scratch [Pathname]
      # @return [FormulaFile, nil] the formula when it was written
      # @raise [FormulaFile::NoStableSpecError]
      # @raise [FormulaFile::UnterminatedRegionError]
      # @raise [FormulaRender::MissingGemDigestError]
      # @raise [Lifecycle::Unpacker::UnpackFailedError] and its siblings
      # @raise [Lifecycle::GithubReleases::Error]
      sig do
        params(formula: FormulaFile, shipment: Lifecycle::Shipment, tag: Lifecycle::ReleaseTag, scratch: Pathname)
          .returns(T.nilable(FormulaFile))
      end
      def point(formula, shipment, tag, scratch)
        url = @releases.asset_url(tag, shipment.archive.basename.to_s)
        spec = FormulaFile::StableSpec.new(url:, sha256: shipment.archive_sha256)
        return author(formula, shipment, spec, scratch) unless formula.exist?

        current = FormulaFile::Region.values.to_h { |region| [region, formula.region(region)] }
        rendered = current.to_h { |region, lines| [region, lines.nil? ? nil : render(region, shipment, scratch)] }
        return nil if formula.stable_spec == spec && current == rendered

        formula.write_stable_spec(spec) unless formula.stable_spec == spec
        rendered.each { |region, lines| formula.write_region(region, lines) unless lines.nil? || current.fetch(region) == lines }
        formula
      end

      # A formula the tap has none of, written whole with every region.
      #
      # @param formula [FormulaFile] the file to be
      # @param shipment [Lifecycle::Shipment]
      # @param spec [FormulaFile::StableSpec]
      # @param scratch [Pathname]
      # @return [FormulaFile]
      # @raise [FormulaRender::MissingGemDigestError]
      # @raise [Lifecycle::Unpacker::UnpackFailedError] and its siblings
      sig { params(formula: FormulaFile, shipment: Lifecycle::Shipment, spec: FormulaFile::StableSpec, scratch: Pathname).returns(FormulaFile) }
      def author(formula, shipment, spec, scratch)
        formula.write(@render.whole(
          shipment.name, desc: shipment.target.declaration.desc, spec:,
          deps: render(FormulaFile::Region::Deps, shipment, scratch),
          resources: render(FormulaFile::Region::Resources, shipment, scratch),
          install: render(FormulaFile::Region::Install, shipment, scratch),
        ))
        formula
      end

      # One region's lines for a shipment.
      #
      # @param region [FormulaFile::Region]
      # @param shipment [Lifecycle::Shipment]
      # @param scratch [Pathname]
      # @return [Array<String>] unindented
      # @raise [FormulaRender::MissingGemDigestError]
      # @raise [Lifecycle::Unpacker::UnpackFailedError] and its siblings
      sig { params(region: FormulaFile::Region, shipment: Lifecycle::Shipment, scratch: Pathname).returns(T::Array[String]) }
      def render(region, shipment, scratch)
        case region
        when FormulaFile::Region::Deps then @render.deps(shipment.name, shipment.deps)
        when FormulaFile::Region::Resources then @render.resources(shipment.name, shipment.deps)
        when FormulaFile::Region::Install
          tree = @unpacker.unpack(shipment.archive, into: scratch / ARCHIVES_DIR / shipment.archive.basename(".*").to_s)
          @render.install(shipment.name, tree, carries: shipment.carries, deps: shipment.deps)
        else
          # simplecov:disable — the enum has no other member; T.absurd keeps the static proof.
          T.absurd(region)
          # simplecov:enable
        end
      end
    end
  end
end
