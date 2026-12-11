# typed: strict
# frozen_string_literal: true

require "digest"
require "fileutils"
require "pathname"
require "shellwords"
require "dev/platform"
require "dev/shadowenv_path"
require_relative "asset_pattern"
require_relative "brew_integration"
require_relative "bundler_integration"
require_relative "integration"
require_relative "keg_exec"
require_relative "self_contained_tree"

module Dev
  module Deps
    # Lifecycle handler for GitHub dependencies (gh integration).
    #
    # Materializes each dep into an immutable version-keyed subdir of the store's
    # tree for its repo (~/.dev/gh/<owner>/<repo>/<tag>/, see Integration's
    # version-keyed layout), so
    # distinct locked tags coexist, branch switches never reinstall, and concurrent
    # jobs never overwrite a directory another is mounting. Two shapes:
    #
    # Prebuilt release assets (declared with assets:):
    #   1. Skip when the marker file already records the locked tag (idempotent)
    #   2. Expand the asset pattern for this host (AssetPattern: `{os}` and
    #      `{arch}` filled from the platform, a plain glob as written) and
    #      download what it selects via `gh release download` into a staging dir
    #   3. Verify each selected asset's SHA256 against the digest locked at
    #      resolve time — the lock holds every asset of the tag, so each host
    #      verifies its own against the digest locked for it
    #   4. Extract by extension (a zip, a .tar.gz, or a .tar.zst — split parts
    #      concatenated; a single-file archive lands as <tree>/<file>) and publish
    #
    # A platform-keyed pattern (one with a placeholder) publishes a
    # platform-keyed tree — `~/.dev/gh/<owner>/<repo>/<platform>/<tag>/`
    # (TreeKey#platform) — so a Mac and the container it mounts the data
    # root into each hold the build that runs on them. The platform is the
    # installing process's (Dev::Platform.current), injectable for a test.
    #
    # A source tree (declared with no assets:) — the only shape a commit
    # pin (sha:) can take, since a bare commit publishes no release to
    # download assets from:
    #   1. Skip when the marker file already records the locked version (idempotent)
    #   2. Fetch the version's source tarball via `gh api .../tarball/<tag-or-sha>`
    #      (auth'd, follows the codeload redirect so private/Epic-gated repos work)
    #   3. Extract and publish the tree as-is. Anything that transforms it
    #      is a dev.yml target with a `builder:` whose `deps:` names the pin.
    #
    # A tree, never a blob: artifacts here are multi-gigabyte, so a second
    # copy as a cached archive would double disk usage. The store's
    # published tree plus its marker file is the cache.
    #
    # Nothing else is written under the tree base: consumers locate the
    # version dir through `dev deps path <name>`, so an install is a
    # pure read once the marker matches, and a read-only shared tree stays
    # usable.
    #
    # A tree that ships a `bin/` is a tool, and after installing, the
    # project shadowenv gets it on PATH, the same activation a brew keg
    # gets. Only when the integration knows its project.
    #
    # A tree that carries its own `dependencies.rb` and `deps.lock` is
    # installed self-contained (SelfContainedTree): before the tree
    # publishes, its pinned Ruby is installed as a keg through brew, its
    # gems are vendored into the tree under that keg's bundler — unless the
    # release shipped them vendored already — and one `bin/` launcher per
    # `exe/` runs the executable under the keg's Ruby, which selects the
    # vendored gems itself. The dependencies are the tree's: they touch no
    # project gem home, export nothing, and go when the tree is reclaimed.
    # Only the keg is shared, as brew shares every keg.
    class GhIntegration < Integration
      extend T::Sig

      class DownloadError < StandardError; end
      class IntegrityError < StandardError; end
      class ExtractionError < StandardError; end
      class UnsupportedArchiveError < StandardError; end
      class NoMatchingAssetsError < StandardError; end
      # The install said a dep's tree is in place, yet the store hands out
      # no tree for it at activation: there is nothing to put on PATH, and
      # an activation of nothing would read as success (dev#963).
      class InstalledTreeUnreadableError < StandardError; end

      MARKER_FILE = ".dev-gh-release"
      # Same rank as brew's: tools, after the project Ruby, before llvm/xcode.
      LISP_FILENAME = "515_gh.lisp"

      class << self
        extend T::Sig

        # A gh tree lives at `~/.dev/gh/<owner>/<repo>/<version>`: the repo
        # slug the lock records is the identity, the tag — or the commit SHA
        # of a sha: pin — the version. A platform-keyed asset pattern places
        # it under this process's platform ({.tree_key_on}): the tree a
        # host built from its own asset is that host's, and `dev deps path`
        # and `dev cache gc` on each side see their own.
        #
        # @param dep [Dependency] a locked gh dependency
        # @return [TreeKey]
        sig { override.params(dep: Dependency).returns(TreeKey) }
        def tree_key(dep)
          tree_key_on(dep, platform: Platform.current)
        end

        # The placement rule with the platform named: {.tree_key} on a
        # platform of the caller's choosing. The platform enters the key
        # only for a pattern that names it; every other pin's key is as it
        # was before patterns could.
        #
        # @param dep [Dependency] a locked gh dependency
        # @param platform [String] a Dev::Platform key, e.g. "linux-x86_64"
        # @return [TreeKey]
        sig { params(dep: Dependency, platform: String).returns(TreeKey) }
        def tree_key_on(dep, platform:)
          keyed = AssetPattern.from_lock(dep.metadata)&.platform_keyed?
          TreeKey.new(
            base: tree_base(dep.metadata.fetch("repo")),
            version: dep.version,
            marker: MARKER_FILE,
            platform: keyed ? platform : nil,
          )
        end

        # The base every version of one repo's trees sits under — what a
        # listing of installed versions is keyed by.
        #
        # @param repo [String] "owner/repo"
        # @return [String]
        sig { params(repo: String).returns(String) }
        def tree_base(repo)
          "#{Integration::TREES_ROOT}/gh/#{repo}"
        end
      end

      # @param repository [Repository, nil]
      # @param store [ArtifactStore, nil]
      # @param project_root [String, Pathname, nil] repo root, where the
      #   shadowenv activation file is written; nil for no project
      # @param brew [BrewIntegration, nil] what installs a tool tree's locked
      #   Ruby keg; nil for a brew of no project — the keg activates in no
      #   shadowenv and is retained for no one, the tree runs it by path
      # @param platform [String] the installing host's Dev::Platform key —
      #   what a platform-keyed asset pattern expands for, and the tree is
      #   placed under; this process's unless a test says otherwise
      # @param ui [Ui] what the install says its work through
      sig do
        params(
          repository: T.nilable(Repository),
          store: T.nilable(ArtifactStore), ui: Ui,
          project_root: T.nilable(T.any(String, Pathname)),
          brew: T.nilable(BrewIntegration),
          platform: String,
        ).void
      end
      def initialize(repository:, store:, ui:, project_root: nil, brew: nil, platform: Platform.current)
        super(repository: repository, store: store, ui: ui)
        @project_root = T.let(project_root && Pathname(project_root), T.nilable(Pathname))
        @brew = T.let(brew || BrewIntegration.new(repository: nil, store:, ui:), BrewIntegration)
        @platform = platform
      end

      # Install all gh dependencies, then activate what installed — even
      # when something else failed, so a half-installed project runs what
      # it has and the aggregate error says what it does not.
      #
      # @param dependencies [Array<Dependency>] gh deps to install
      # @raise [PartialInstallError] if any dep fails; the rest were attempted
      sig { params(dependencies: T::Array[Dependency]).void }
      def install_all(dependencies)
        failures = collect_failures(dependencies) { |dep| install(dep) }
        failed = failures.map(&:first)
        activate!(dependencies.reject { |dep| failed.include?(dep.name) })
        raise PartialInstallError, failures if failures.any?
      end

      private

      sig { returns(T.nilable(Pathname)) }
      attr_reader :project_root

      # The placement rule on this integration's platform — the same key
      # {.tree_key} answers in production, where both read this process's.
      #
      # @param dep [Dependency]
      # @return [TreeKey]
      sig { params(dep: Dependency).returns(TreeKey) }
      def tree_key(dep)
        self.class.tree_key_on(dep, platform: @platform)
      end

      # Put each published tree's `bin` on the project PATH through
      # shadowenv. A tree without one contributes nothing; the provide record
      # still names every tree so the file reads as the lock does. A dep
      # whose tree the store does not hand out is refused, not activated as
      # nothing: the install just said it was in place.
      #
      # @param installed [Array<Dependency>] the deps that installed
      # @return [void]
      # @raise [InstalledTreeUnreadableError] if an installed dep's tree does not read as published
      sig { params(installed: T::Array[Dependency]).void }
      def activate!(installed)
        root = project_root
        return unless root

        activated = installed.map { |dep| "#{dep.name}@#{dep.version}" }.sort.join(" ")
        bins = installed.filter_map { |dep| tree_bin(dep) }
        written = ShadowenvPath.setup!(project_root: root, filename: LISP_FILENAME, provide: ["gh", activated], paths: bins)
        @ui.note("{{v}} activated #{bins.size} tree bin(s) on the project PATH (.shadowenv.d/#{LISP_FILENAME})") if written
      end

      # @param dep [Dependency] an installed dep
      # @return [String, nil] the published tree's `bin`, when it has one
      # @raise [InstalledTreeUnreadableError] if the store hands out no tree for the dep
      sig { params(dep: Dependency).returns(T.nilable(String)) }
      def tree_bin(dep)
        bin = installed_tree(dep) / "bin"
        bin.directory? ? bin.to_s : nil
      end

      # The tree the store hands out for a dep the install reported in
      # place.
      #
      # @param dep [Dependency] an installed dep
      # @return [Pathname] the published tree
      # @raise [InstalledTreeUnreadableError] if the store hands out none
      sig { params(dep: Dependency).returns(Pathname) }
      def installed_tree(dep)
        key = tree_key(dep)
        store!.tree(key) || raise(
          InstalledTreeUnreadableError,
          "#{dep.name}@#{dep.version} installed, but #{store!.tree_path(key)} does not read as its tree " \
          "(no #{MARKER_FILE} recording #{dep.version}) — nothing to put on the project PATH",
        )
      end

      # Say so when the version dir exists without being a publication of
      # the version — a half-written tree, another dev's marker — before
      # the store replaces it: the reinstall it costs should not pass as a
      # first install.
      #
      # @param label [String] "name@version", for the Ui
      # @param key [TreeKey] the dep's tree, which {ArtifactStore#tree} did not hand out
      # @return [void]
      sig { params(label: String, key: TreeKey).void }
      def note_stale_tree(label, key)
        path = store!.tree_path(key)
        return unless path.exist?

        @ui.note("{{!}} #{label}: #{path} is not a publication of #{key.version} (no #{MARKER_FILE} recording it) — replacing it")
      end

      # Dispatch on the declared materialization: an asset pattern means the
      # prebuilt shape, none means the source tree. The pin's "assets" fact
      # list can be present either way (the tag's release publishes what it
      # publishes); what the declaration MEANT is the pattern.
      #
      # @param dep [Dependency]
      sig { params(dep: Dependency).void }
      def install(dep)
        pattern = AssetPattern.from_lock(dep.metadata)
        pattern ? install_prebuilt(dep, pattern) : install_from_source(dep)
      end

      # An installed tree is a fact. A missing one: a warning first when
      # its path holds something that is not it; then two steps — `gh
      # release download` and the extraction pipeline each run with the
      # terminal — with the digest check, in-process, under a spin between
      # them; then the fact of where it landed. The pattern is expanded
      # once, for this host, and the same glob drives the download and the
      # verification.
      #
      # @param dep [Dependency]
      # @param pattern [AssetPattern] the pin's asset pattern
      sig { params(dep: Dependency, pattern: AssetPattern).void }
      def install_prebuilt(dep, pattern)
        key = tree_key(dep)
        label = "#{dep.name}@#{dep.version}"
        if (installed = store!.tree(key))
          @ui.note("{{v}} #{label} is installed at #{installed}")
          return
        end

        note_stale_tree(label, key)
        glob = pattern.expand(platform: @platform)
        published = store!.publish_tree(key) do |staging|
          archives_dir = staging / "archives"
          extracted_dir = staging / "extracted"
          FileUtils.mkdir_p(archives_dir)
          FileUtils.mkdir_p(extracted_dir)

          @ui.step("Downloading #{label} from #{dep.metadata["repo"]}") { download_assets(dep, glob, archives_dir) }
          @ui.spin("Verifying #{label}") { verify_assets(dep, glob, archives_dir) }
          @ui.step("Extracting #{label}") { extract_archives(archives_dir, extracted_dir) }
          converge_self_contained(label, extracted_dir)
          extracted_dir
        end
        @ui.note("{{v}} #{label} installed at #{published}")
      end

      # An installed tree is a fact. A missing one: a warning first when
      # its path holds something that is not it; a step for the fetch
      # (`gh api` and tar run with the terminal), then the source tree
      # published as-is, then the fact of where it landed.
      #
      # @param dep [Dependency]
      sig { params(dep: Dependency).void }
      def install_from_source(dep)
        key = tree_key(dep)
        label = "#{dep.name}@#{dep.version}"
        if (installed = store!.tree(key))
          @ui.note("{{v}} #{label} is installed at #{installed}")
          return
        end

        note_stale_tree(label, key)
        published = store!.publish_tree(key) do |staging|
          source_dir = staging / "source"
          archive_path = staging / "source.tar.gz"
          FileUtils.mkdir_p(source_dir)

          @ui.step("Fetching #{label} source from #{dep.metadata["repo"]}") do
            download_source(dep, archive_path)
            extract_source(archive_path, source_dir)
          end

          converge_self_contained(label, source_dir)
          source_dir
        end
        @ui.note("{{v}} #{label} installed at #{published}")
      end

      # Converge a self-contained tree's dependencies into the staging
      # tree, before it publishes: the keg its lock pins, through brew
      # (which speaks for itself on the Ui); its gems into the tree under
      # that keg's bundler, a spin — unless the release vendored them, a
      # fact; then the launchers. A tree carrying no manifest and lock is a
      # plain asset and nothing here runs.
      #
      # @param label [String] "name@version", for the Ui
      # @param root [Pathname] the staging tree about to publish
      # @return [void]
      # @raise [SelfContainedTree::GemBundle::NoRubyPinError] if the tree's lock pins no Ruby
      # @raise [BrewIntegration::KegNotFoundError] if brew left no keg at the locked version
      # @raise [SelfContainedTree::GemBundle::VendorError] if `bundle install` fails
      # @raise [SelfContainedTree::LauncherCollisionError] if the tree's own bin/ carries an exe's name
      sig { params(label: String, root: Pathname).void }
      def converge_self_contained(label, root)
        return unless SelfContainedTree.carried_by?(root)

        tree = SelfContainedTree.new(root:)
        bundle = tree.gem_bundle
        ruby = bundle.pinned_ruby
        @brew.install_all([ruby])
        keg = @brew.keg(ruby)
        if bundle.vendored?
          @ui.note("{{v}} #{label} ships its gems vendored")
        else
          @ui.spin("Vendoring #{label}'s gems under #{keg.basename}") do
            bundle.vendor!(exec: KegExec.new(keg:), cache: store!.tool_cache(BundlerIntegration::TOOL))
          end
        end
        bundle.binstub!(ruby: keg / "bin" / "ruby")
        @ui.note("{{v}} #{label} is self-contained: ruby #{ruby.version}, #{tree.executables.size} launcher(s) in bin/")
      end

      # Fetch the version's source tarball into archive_path. Uses `gh api
      # .../tarball/<ref>` rather than a bare codeload URL so the request carries
      # gh's auth token and follows the redirect — required for private/Epic-gated
      # repos. The endpoint resolves any ref, so the locked version is passed as
      # written: a tag, or the commit SHA of a sha: pin — for which this fetch is
      # also the existence check (GitHub answers 404 for a commit the repo does
      # not have, and that surfaces here as a DownloadError). The gh CLI is
      # this integration's boundary: the spawn is `Kernel.system`'s, by name,
      # so a test states it as an interaction.
      #
      # @param dep [Dependency]
      # @param archive_path [Pathname] destination .tar.gz
      # @raise [DownloadError] if the fetch fails — including a sha: pin whose
      #   commit the repo does not have
      sig { params(dep: Dependency, archive_path: Pathname).void }
      def download_source(dep, archive_path)
        success = Kernel.system(
          "gh", "api", "repos/#{dep.metadata["repo"]}/tarball/#{dep.version}",
          out: archive_path.to_s,
        )
        return if success

        raise DownloadError,
          "gh api tarball failed for #{dep.metadata["repo"]}@#{dep.version}"
      end

      # Extract a GitHub source tarball into source_dir, stripping the single
      # top-level "<repo>-<sha>/" directory GitHub wraps archives in so the tree
      # root (e.g. Setup.sh) lands directly in source_dir.
      #
      # @param archive_path [Pathname]
      # @param source_dir [Pathname]
      # @raise [ExtractionError] if tar fails
      sig { params(archive_path: Pathname, source_dir: Pathname).void }
      def extract_source(archive_path, source_dir)
        success = system(
          "tar", "-xzf", archive_path.to_s, "-C", source_dir.to_s, "--strip-components=1"
        )
        return if success

        raise ExtractionError, "source extraction failed for #{archive_path}"
      end

      # Download the release assets a glob selects. Isolated so tests can
      # stub the gh CLI boundary.
      #
      # @param dep [Dependency]
      # @param glob [String] the asset pattern, expanded for this host
      # @param archives_dir [Pathname] destination for downloaded assets
      # @raise [DownloadError] if gh release download fails
      sig { params(dep: Dependency, glob: String, archives_dir: Pathname).void }
      def download_assets(dep, glob, archives_dir)
        success = system(
          "gh", "release", "download", dep.version,
          "--repo", dep.metadata["repo"],
          "--pattern", glob,
          "--dir", archives_dir.to_s,
        )
        return if success

        raise DownloadError,
          "gh release download failed for #{dep.metadata["repo"]}@#{dep.version}"
      end

      # Verify downloaded files against the digests locked at resolve time.
      # Assets locked without a digest (older releases) are skipped.
      #
      # Only glob-matched assets are verified: the lock records every asset
      # the release publishes (facts), while the expanded pattern says which
      # of them this host materializes — the same selection `gh release
      # download --pattern` applied to the download.
      #
      # @param dep [Dependency]
      # @param glob [String] the asset pattern, expanded for this host
      # @param archives_dir [Pathname]
      # @raise [DownloadError] if a locked asset is missing from the download
      # @raise [IntegrityError] if a digest does not match
      sig { params(dep: Dependency, glob: String, archives_dir: Pathname).void }
      def verify_assets(dep, glob, archives_dir)
        matching_assets(dep, glob).each do |asset|
          path = archives_dir / asset["name"]
          raise DownloadError, "expected asset #{asset["name"]} was not downloaded" unless path.file?

          expected = asset["sha256"]
          next unless expected

          actual = Digest::SHA256.file(path).hexdigest
          next if actual == expected

          raise IntegrityError,
            "SHA256 mismatch for #{asset["name"]}: expected #{expected}, got #{actual}"
        end
      end

      # The locked assets a glob selects.
      #
      # @param dep [Dependency]
      # @param glob [String] the asset pattern, expanded for this host
      # @return [Array<Hash>] matching locked asset entries
      # @raise [NoMatchingAssetsError] if the glob selects nothing — the tag's
      #   release publishes no matching asset (none for this platform, under
      #   a pattern that names it), or the tag has no release
      sig { params(dep: Dependency, glob: String).returns(T::Array[T::Hash[String, T.untyped]]) }
      def matching_assets(dep, glob)
        matching = (dep.metadata["assets"] || []).select { |asset| File.fnmatch(glob, asset["name"]) }
        return matching unless matching.empty?

        raise NoMatchingAssetsError,
          "no locked assets matching #{glob.inspect} for #{dep.metadata["repo"]}@#{dep.version} " \
          "(assets: #{dep.metadata[AssetPattern::PATTERN_KEY].inspect} on #{@platform}) " \
          "— check the assets: pattern, or run dev deps update"
      end

      # Extract all downloaded archives into extracted_dir, each by its
      # extension: a zip, a gzip tarball, or a zstd tarball — the forms the
      # archive packager writes plus the one most third-party releases ship.
      # Split zstd tarballs (name.tar.zst.00, .01, ...) are grouped by base
      # name and concatenated in part order before decompression. Every
      # extractor keeps the modes the packager wrote, so a prebuilt binary
      # at an archive's root comes out executable at <tree>/<file>.
      #
      # @param archives_dir [Pathname]
      # @param extracted_dir [Pathname]
      # @raise [UnsupportedArchiveError] for an archive in none of the three forms
      # @raise [ExtractionError] if an extractor fails
      sig { params(archives_dir: Pathname, extracted_dir: Pathname).void }
      def extract_archives(archives_dir, extracted_dir)
        groups = archives_dir.children.select(&:file?).group_by { |path| archive_base_name(path) }
        groups.each do |base_name, parts|
          if base_name.end_with?(".zip")
            extract_zip(T.must(parts.first), extracted_dir)
          elsif base_name.end_with?(".tar.gz")
            extract_gzip_tarball(T.must(parts.first), extracted_dir)
          elsif base_name.end_with?(".tar.zst")
            extract_zstd_tarball(base_name, parts.sort, extracted_dir)
          else
            raise UnsupportedArchiveError,
              "unsupported archive #{base_name} — only .zip, .tar.gz or .tar.zst[.NN] is supported"
          end
        end
      end

      # Unzip one asset into dest_dir, keeping symlinks as the packager
      # wrote them.
      #
      # @param archive [Pathname]
      # @param dest_dir [Pathname]
      # @raise [ExtractionError] if unzip fails
      sig { params(archive: Pathname, dest_dir: Pathname).void }
      def extract_zip(archive, dest_dir)
        return if system("unzip", "-q", "-o", archive.to_s, "-d", dest_dir.to_s)

        raise ExtractionError, "extraction failed for #{archive.basename}"
      end

      # Untar one gzip tarball into dest_dir.
      #
      # @param archive [Pathname]
      # @param dest_dir [Pathname]
      # @raise [ExtractionError] if tar fails
      sig { params(archive: Pathname, dest_dir: Pathname).void }
      def extract_gzip_tarball(archive, dest_dir)
        return if system("tar", "-xzf", archive.to_s, "-C", dest_dir.to_s)

        raise ExtractionError, "extraction failed for #{archive.basename}"
      end

      # Strip a numeric split suffix: "x.tar.zst.01" → "x.tar.zst".
      #
      # @param path [Pathname]
      # @return [String]
      sig { params(path: Pathname).returns(String) }
      def archive_base_name(path)
        path.basename.to_s.sub(/\.\d+\z/, "")
      end

      # Decompress a (possibly split) zstd tarball into dest_dir via
      # `cat parts | zstd -d | tar -x` — the same pipeline the Satisfactory
      # modding docs prescribe for the engine archives.
      #
      # @param base_name [String] logical archive name (for error messages)
      # @param parts [Array<Pathname>] archive parts in concatenation order
      # @param dest_dir [Pathname] extraction destination
      # @raise [ExtractionError] if the pipeline fails
      sig { params(base_name: String, parts: T::Array[Pathname], dest_dir: Pathname).void }
      def extract_zstd_tarball(base_name, parts, dest_dir)
        pipeline = "cat #{parts.map(&:to_s).shelljoin} | zstd -d | " \
                   "tar -xf - -C #{dest_dir.to_s.shellescape}"
        success = system("sh", "-c", pipeline)
        return if success

        raise ExtractionError, "extraction failed for #{base_name}"
      end
    end
  end
end
