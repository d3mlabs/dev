# typed: strict
# frozen_string_literal: true

require "pathname"
require "sorbet-runtime"
require "dev/lifecycle/manifest"
require_relative "environment"
require_relative "formula_file"
require_relative "tap_name"

module Dev
  module Deps
    # What `dev deploy brew` writes into a formula's regions
    # (FormulaFile::Region), rendered from the shipment: the `depends_on`
    # edges and the vendored `resource` blocks from what the build installs
    # at a destination (its release entry's `deps`), the install from the
    # archive itself. And the whole formula, for a target the tap has none
    # for yet: the class, `desc`, `homepage`, the stable spec and the three
    # regions, with nothing of the author's until the author adds it.
    #
    # A formula pin — brew's, or an interpreter's, which is a formula
    # underneath — becomes `depends_on "<tap>/<name>@<suffix>"`, the tap
    # dropped for homebrew/core, the suffix the lock's `version_suffix`.
    # Where the lock holds the pin decides the block: universal or on both
    # hosts, the edge is unconditional; on one host, it is inside
    # `on_macos`/`on_linux`; only in an image, it is no edge — a formula
    # installs on a host. A gem becomes a `resource` at rubygems' download
    # url with the lock's checksum. Other integrations' pins are not
    # brew's to install and render nothing.
    class FormulaRender
      extend T::Sig

      # A gem the lock holds without a checksum: brew needs the sha256 to vendor it.
      class MissingGemDigestError < RuntimeError; end

      # The integrations whose pins are formulae.
      FORMULA_INTEGRATIONS = T.let(%i[brew ruby python].freeze, T::Array[Symbol])
      # The integration whose pins are gems.
      GEM_INTEGRATION = :bundler
      # The tap a bare formula name resolves in.
      CORE_TAP = "homebrew/core"
      # Where a published gem downloads from.
      RUBYGEMS_DOWNLOADS = "https://rubygems.org/downloads"
      # The lock's checksum prefix, dropped for brew's bare hex.
      DIGEST_PREFIX = /\Asha256=/i
      # The sidecar heredoc's terminator.
      SIDECAR_HEREDOC = "JSON"
      # The pointer the install region writes beside the tree, to the pinned
      # Ruby's executable; bin/dev's sh half execs it when it is there.
      RUBY_POINTER = "ruby"

      class << self
        extend T::Sig

        # The formula's class, as brew derives it from the name
        # (Formulary.class_s): capitalized, each `-`/`_`/`.`-separated part
        # upcased at its first letter, `+` as `x`, `@` as `AT`.
        #
        # @param name [String] the formula's name
        # @return [String]
        sig { params(name: String).returns(String) }
        def class_name(name)
          class_s = name.capitalize
          class_s = class_s.gsub(/[-_.\s]([a-zA-Z0-9])/) { T.must(Regexp.last_match(1)).upcase }
          class_s = class_s.tr("+", "x")
          class_s.sub(/(.)@(\d)/, "\\1AT\\2")
        end
      end

      # The `depends_on` region.
      #
      # @param name [String] the target, for the header
      # @param deps [Array<Lifecycle::Manifest::Release::Export>] what the build installs
      # @return [Array<String>] unindented
      sig { params(name: String, deps: T::Array[Lifecycle::Manifest::Release::Export]).returns(T::Array[String]) }
      def deps(name, deps)
        universal = []
        by_host = Hash.new { |hash, key| hash[key] = [] }
        deps.select { |export| FORMULA_INTEGRATIONS.include?(export.address.integration) }.each do |export|
          line = "depends_on \"#{formula_name(export)}\""
          hosts = hosts_of(export)
          case hosts
          when nil then universal << line
          when [] then next
          else by_host[T.must(hosts.first)] << line
          end
        end
        lines = [entry_header(name), *universal]
        { darwin: "on_macos", linux: "on_linux" }.each do |os, block|
          next unless by_host.key?(os)

          lines.concat(["", "#{block} do", *by_host.fetch(os).map { |line| "  #{line}" }, "end"])
        end
        lines
      end

      # The `resource` region: one block per gem the build installs.
      #
      # @param name [String] the target, for the header
      # @param deps [Array<Lifecycle::Manifest::Release::Export>] what the build installs
      # @return [Array<String>] unindented
      # @raise [MissingGemDigestError]
      sig { params(name: String, deps: T::Array[Lifecycle::Manifest::Release::Export]).returns(T::Array[String]) }
      def resources(name, deps)
        blocks = gems(deps).map do |gem|
          digest = gem.digest
          if digest.nil?
            raise MissingGemDigestError,
              "gem #{gem.address.name} #{gem.version} has no checksum in the lock, and a formula vendors a gem by its sha256 — " \
                "run `dev deps update` to record one"
          end

          [
            "resource \"#{gem.address.name}\" do",
            "  url \"#{RUBYGEMS_DOWNLOADS}/#{gem.address.name}-#{gem.version}.gem\"",
            "  sha256 \"#{digest.sub(DIGEST_PREFIX, "")}\"",
            "end",
          ]
        end
        [entry_header(name), *blocks.flat_map.with_index { |block, index| index.zero? ? block : ["", *block] }]
      end

      # The install region, read from the archive's tree: the tree whole
      # into `libexec/<target>`; when the build pins its Ruby, `ruby` beside
      # the tree — a symlink to the pinned keg's, which the tree's shim
      # execs (dev#938); the carried pins' sidecar at its root when the
      # shipment carries any; the gems vendored into libexec when the build
      # installs any — with the pinned keg's `gem`, so an extension links
      # the Ruby the pointer runs; then the executables of `bin/`, sorted,
      # symlinked onto brew's bin — none when there are none.
      #
      # @param name [String] the target, the installed tree's directory under libexec
      # @param tree [Pathname] the archive, unpacked
      # @param carries [Lifecycle::Manifest::Release::CarriedExports]
      # @param deps [Array<Lifecycle::Manifest::Release::Export>] what the build installs
      # @return [Array<String>] unindented
      sig do
        params(
          name: String,
          tree: Pathname,
          carries: Lifecycle::Manifest::Release::CarriedExports,
          deps: T::Array[Lifecycle::Manifest::Release::Export],
        ).returns(T::Array[String])
      end
      def install(name, tree, carries:, deps:)
        executables = (tree / "bin").glob("*").select(&:file?).map { |path| path.basename.to_s }.sort
        ruby = ruby_of(deps)
        lines = [
          "# rendered by `dev deploy brew` from the #{name} archive — hand edits are overwritten",
          "(libexec/\"#{name}\").install Dir[\"*\"]",
        ]
        lines << "(libexec/\"#{name}/#{RUBY_POINTER}\").make_symlink #{keg_bin(ruby)}/\"ruby\"" if ruby
        lines.concat(sidecar(name, carries)) unless carries.empty?
        lines.concat(vendoring(ruby)) unless gems(deps).empty?
        lines << "bin.install_symlink #{executables.map { |executable| "libexec/\"#{name}/bin/#{executable}\"" }.join(", ")}" unless executables.empty?
        lines
      end

      # A whole formula for a target the tap carries none for.
      #
      # @param name [String] the target
      # @param desc [String] the target's description
      # @param spec [FormulaFile::StableSpec] the release asset
      # @param deps [Array<String>] the deps region, unindented
      # @param resources [Array<String>] the resources region, unindented
      # @param install [Array<String>] the install region, unindented
      # @return [String] the file
      sig do
        params(
          name: String,
          desc: String,
          spec: FormulaFile::StableSpec,
          deps: T::Array[String],
          resources: T::Array[String],
          install: T::Array[String],
        ).returns(String)
      end
      def whole(name, desc:, spec:, deps:, resources:, install:)
        region = ->(kind, lines, indent) { [kind.open_marker, *lines, FormulaFile::CLOSE_MARKER].map { |line| line.empty? ? line : "#{indent}#{line}" } }
        lines = [
          "# #{name}: authored by `dev deploy brew` from the #{name} release. The regions",
          "# between a `# dev:…` marker and its `# dev:end` are rewritten on every deploy",
          "# that moves this formula; what is outside them is yours to edit.",
          "class #{self.class.class_name(name)} < Formula",
          "  desc #{desc.inspect}",
          "  homepage \"#{homepage(spec)}\"",
          "  url \"#{spec.url}\"",
          "  sha256 \"#{spec.sha256}\"",
          "",
          *region.call(FormulaFile::Region::Deps, deps, "  "),
          "",
          *region.call(FormulaFile::Region::Resources, resources, "  "),
          "",
          "  def install",
          *region.call(FormulaFile::Region::Install, install, "    "),
          "  end",
          "end",
        ]
        "#{lines.join("\n")}\n"
      end

      private

      # @param name [String]
      # @return [String] the header of a region rendered from the release entry
      sig { params(name: String).returns(String) }
      def entry_header(name)
        "# rendered by `dev deploy brew` from the #{name} release entry — hand edits are overwritten"
      end

      # @param deps [Array<Lifecycle::Manifest::Release::Export>]
      # @return [Array<Lifecycle::Manifest::Release::Export>] the gems among them
      sig { params(deps: T::Array[Lifecycle::Manifest::Release::Export]).returns(T::Array[Lifecycle::Manifest::Release::Export]) }
      def gems(deps)
        deps.select { |export| export.address.integration == GEM_INTEGRATION }
      end

      # The formula a pin names, as brew resolves it: tap-qualified unless
      # core, versioned by the lock's suffix unless the name already is.
      #
      # @param export [Lifecycle::Manifest::Release::Export] a formula pin
      # @return [String]
      sig { params(export: Lifecycle::Manifest::Release::Export).returns(String) }
      def formula_name(export)
        name = export.address.name
        suffix = export.metadata&.dig("version_suffix")
        name = "#{name}@#{suffix}" if suffix && !name.include?("@")
        coordinate = export.address.coordinate
        tap = coordinate.is_a?(TapName) ? coordinate.name : nil
        tap.nil? || tap == CORE_TAP ? name : "#{tap}/#{name}"
      end

      # The hosts the lock holds a pin on: nil for a universal pin, or one
      # held on every host; the one OS for a pin held on one host; empty
      # for a pin held in images alone.
      #
      # @param export [Lifecycle::Manifest::Release::Export]
      # @return [Array<Symbol>, nil]
      sig { params(export: Lifecycle::Manifest::Release::Export).returns(T.nilable(T::Array[Symbol])) }
      def hosts_of(export)
        held = Environment.deserialize(export.metadata || {})
        return nil if held.nil?

        hosts = held.grep(Environment::Host).map(&:os).sort
        hosts.length == Environment::Host::OSES.length ? nil : hosts
      end

      # The sidecar's write: the document as a squiggly heredoc (quoted,
      # so nothing in it interpolates), its lines indented under the call.
      #
      # @param name [String]
      # @param carries [Lifecycle::Manifest::Release::CarriedExports]
      # @return [Array<String>] unindented
      sig { params(name: String, carries: Lifecycle::Manifest::Release::CarriedExports).returns(T::Array[String]) }
      def sidecar(name, carries)
        body = carries.render.chomp.lines(chomp: true).map { |line| "  #{line}" }
        [
          "(libexec/\"#{name}/#{Lifecycle::Manifest::Release::CarriedExports::FILE_NAME}\").write <<~'#{SIDECAR_HEREDOC}'",
          *body,
          SIDECAR_HEREDOC,
        ]
      end

      # Vendoring the resources into libexec, where the installed tool's
      # trampoline finds them beside itself: brew fetched them before the
      # sandbox, so the cached download is what `gem install` reads — the
      # pinned keg's `gem` when the build pins a Ruby, PATH's otherwise.
      #
      # @param ruby [Lifecycle::Manifest::Release::Export, nil] the Ruby pin
      # @return [Array<String>] unindented
      sig { params(ruby: T.nilable(Lifecycle::Manifest::Release::Export)).returns(T::Array[String]) }
      def vendoring(ruby)
        gem = ruby ? "#{keg_bin(ruby)}/\"gem\"" : '"gem"'
        [
          'ENV["GEM_HOME"] = libexec',
          'ENV["GEM_PATH"] = libexec',
          "resources.each { |r| system #{gem}, \"install\", r.cached_download, \"--no-document\", \"--ignore-dependencies\", \"--install-dir\", libexec }",
        ]
      end

      # @param deps [Array<Lifecycle::Manifest::Release::Export>]
      # @return [Lifecycle::Manifest::Release::Export, nil] the Ruby the build pins, if one
      sig { params(deps: T::Array[Lifecycle::Manifest::Release::Export]).returns(T.nilable(Lifecycle::Manifest::Release::Export)) }
      def ruby_of(deps)
        deps.find { |export| export.address.integration == :ruby }
      end

      # The pinned formula's bin, as the install region reaches another keg:
      # through `opt`, which survives that formula's rebuilds, spelled with
      # the DSL helper `brew style` asks for (Homebrew/FormulaPathMethods)
      # rather than a `Formula[...]` lookup.
      #
      # @param pin [Lifecycle::Manifest::Release::Export] a formula pin
      # @return [String] a Ruby expression in the formula's `install`
      sig { params(pin: Lifecycle::Manifest::Release::Export).returns(String) }
      def keg_bin(pin)
        "formula_opt_bin(\"#{formula_name(pin)}\")"
      end

      # The release's repository page: the asset url up to its `releases` path.
      #
      # @param spec [FormulaFile::StableSpec]
      # @return [String]
      sig { params(spec: FormulaFile::StableSpec).returns(String) }
      def homepage(spec)
        spec.url.to_s.split("/releases/", 2).fetch(0)
      end
    end
  end
end
