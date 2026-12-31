# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../data_root"
require_relative "../environment_image"
require_relative "../lifecycle/platform"
require_relative "asset_pattern"
require_relative "build_patch_tool"
require_relative "carry"
require_relative "coordinate"
require_relative "declaration"
require_relative "dependency"
require_relative "dependency_target"
require_relative "environment"
require_relative "formula_spec"
require_relative "manifest_error"
require_relative "requirement"
require_relative "scope"
require_relative "scoped_declaration"

module Dev
  module Deps
    # The rows of one environment, or of none: the verbs the manifest's top
    # level and its environment blocks (`image`, `host`) share. A group or a
    # bare declaration line written here exists in the includer's
    # environment — the block it is in — or is universal at the top level.
    # An ungrouped line lands in the root group (Scope::ROOT_GROUP) for the
    # project's own lock and is what the manifest exports when read as a
    # library (an integration's dependencies.rb): top-level lines are the
    # public interface, grouped ones are private. `env` is not offered
    # ungrouped, since env never propagates to a consumer.
    #
    # An includer holds the sinks (declarations, exports, taps) and says
    # which environment it is; the verbs write into them.
    module EnvironmentRows
      extend T::Sig
      extend T::Helpers

      abstract!

      # An environment block opened inside another: `host :linux` inside
      # `image "x"`, an `image` inside a `host`. Environments are the
      # manifest's top-level structure; a row is in exactly one.
      class NestedEnvironmentError < ManifestError; end

      # The GroupDSL verbs available ungrouped (every declaration verb; env
      # excluded — see the module comment). Registered integration verbs join
      # them dynamically, in groups. `apt` is here only to refuse outside an
      # image block with the same message it refuses with in a group (see
      # GroupDSL#apt); ImageDSL defines its own.
      UNGROUPED_VERBS = T.let(
        %i[apt brew cmake custom egs ficsit gem gh luarocks pip steam wwise xcode].freeze,
        T::Array[Symbol],
      )

      # @return [Environment, nil] the environment every row here exists
      #   in; nil at the top level — universal
      sig { abstract.returns(T.nilable(Environment)) }
      def environment; end

      # @return [Hash{String => Hash}] declared taps by name
      sig { abstract.returns(T::Hash[String, T::Hash[String, T.untyped]]) }
      def taps; end

      # @return [Array<ScopedDeclaration>] all declared dependencies, grouped
      #   and ungrouped, in declaration order
      sig { abstract.returns(T::Array[ScopedDeclaration]) }
      def declarations; end

      # @return [Array<ScopedDeclaration>] the ungrouped declarations — what
      #   this manifest exports when read as a library
      sig { abstract.returns(T::Array[ScopedDeclaration]) }
      def exports; end

      # @return [Array<Symbol>] dynamically registered integration method names
      sig { abstract.returns(T::Array[Symbol]) }
      def registered_methods; end

      # Declare the project's Ruby, ungrouped: GroupDSL#ruby in the root
      # group. A declaration of the project, never an export — a library
      # does not pick its consumer's Ruby.
      #
      # @param version [String, Symbol] a requirement, exact or ranged
      # @param tap [String, Symbol, nil] the tap publishing the `ruby@X.Y.Z`
      #   family (GroupDSL#ruby)
      # @return [void]
      # @raise [Requirement::ParseError] if the argument is not a requirement
      sig { params(version: T.any(String, Symbol), tap: T.nilable(T.any(String, Symbol))).void }
      def ruby(version, tap: nil)
        interpreter(:ruby, version, tap:)
      end

      # Declare the project's Python, ungrouped: GroupDSL#python in the
      # root group. A declaration of the project, never an export.
      #
      # @param version [String, Symbol] Python minor version (e.g. "3.12")
      # @return [void]
      # @raise [FormulaSpec::InvalidSpecError] if the minor is not dotted digits
      sig { params(version: T.any(String, Symbol)).void }
      def python(version)
        interpreter(:python, version)
      end

      # Declare a dependency group. A block named for the root group
      # (`group :project`) declares into it, as ungrouped lines do; any
      # other name is a group of its own. The group's rows exist in this
      # environment.
      #
      # @param name [String, Symbol] group name (e.g. :test, :integration)
      # @return [void]
      sig { params(name: T.any(String, Symbol), block: T.nilable(T.proc.bind(GroupDSL).void)).void }
      def group(name, &block)
        group_dsl = GroupDSL.new(group: name.to_sym, environment:, registered_methods:)
        group_dsl.instance_eval(&block) if block
        adopt(group_dsl)
      end

      # The ungrouped declaration verbs, defined rather than caught by
      # method_missing: `gem` is also Kernel#gem (RubyGems), which an implicit
      # receiver would reach first.
      UNGROUPED_VERBS.each do |verb|
        # T.unsafe: inside define_method the receiver is the instance, which
        # Sorbet types as the class here.
        define_method(verb) { |*args, **kwargs, &block| T.unsafe(self).send(:ungrouped, verb, args, kwargs, block) }
      end

      private

      # Run a GroupDSL verb in the root group and record the result as
      # both a declaration and an export. A fresh GroupDSL per call keeps
      # declaration order exactly as written across grouped and ungrouped
      # lines — the resolver's first-wins scoping reads it.
      #
      # @param verb [Symbol] the GroupDSL verb
      # @param args [Array] positional arguments, as the verb was called
      # @param kwargs [Hash{Symbol => Object}] keyword arguments, as the verb was called
      # @param block [Proc, nil] the verb's block, if any
      # @return [void]
      sig { params(verb: Symbol, args: T::Array[T.untyped], kwargs: T::Hash[Symbol, T.untyped], block: T.nilable(Proc)).void }
      def ungrouped(verb, args, kwargs, block)
        group_dsl = GroupDSL.new(group: Scope::ROOT_GROUP, environment:, registered_methods:)
        T.unsafe(group_dsl).public_send(verb, *args, **kwargs, &block)
        adopt(group_dsl)
        exports.concat(group_dsl.declarations)
      end

      # Run an interpreter verb in the root group and record the result as
      # a declaration only: the toolchain never exports.
      #
      # @param verb [Symbol] :ruby or :python
      # @param version [String, Symbol] the verb's argument
      # @param kwargs [Hash] the verb's keywords (`tap:` for ruby)
      # @return [void]
      sig { params(verb: Symbol, version: T.any(String, Symbol), kwargs: T.untyped).void }
      def interpreter(verb, version, **kwargs)
        group_dsl = GroupDSL.new(group: Scope::ROOT_GROUP, environment:, registered_methods:)
        T.unsafe(group_dsl).public_send(verb, version, **kwargs)
        adopt(group_dsl)
      end

      # Take a GroupDSL's declarations into the manifest, registering the
      # tap each ruby among them resolves against — a `ruby` line needs no
      # `tap` line, grouped or not; one the manifest declares itself (with
      # its own URL) is left alone.
      #
      # @param group_dsl [GroupDSL] a group's verbs, run
      # @return [void]
      sig { params(group_dsl: GroupDSL).void }
      def adopt(group_dsl)
        group_dsl.declarations.each do |decl|
          next unless decl.integration == :ruby

          tap = decl.declaration.coordinate
          taps[tap.name] ||= { "name" => tap.name, "url" => nil } if tap.is_a?(TapName)
        end
        declarations.concat(group_dsl.declarations)
      end

      # Take an environment block's rows into the manifest after the block
      # ran: its declarations and exports in order, and the taps its rubies
      # registered.
      #
      # @param rows [EnvironmentRows] the block, evaluated
      # @return [void]
      sig { params(rows: EnvironmentRows).void }
      def merge(rows)
        declarations.concat(rows.declarations)
        exports.concat(rows.exports)
        rows.taps.each { |name, tap| taps[name] ||= tap }
      end
    end

    # The rows of a `host :<os> do … end` block: the host environment of
    # one OS, crafted apart from the Linux box's and from every image's
    # (a Mac's editor, asset and Xcode rows). Groups and declaration lines
    # as at the top level; no further environment block inside.
    class HostDSL
      extend T::Sig
      include EnvironmentRows

      sig { override.returns(T.nilable(Environment)) }
      attr_reader :environment

      sig { override.returns(T::Hash[String, T::Hash[String, T.untyped]]) }
      attr_reader :taps

      sig { override.returns(T::Array[ScopedDeclaration]) }
      attr_reader :declarations

      sig { override.returns(T::Array[ScopedDeclaration]) }
      attr_reader :exports

      sig { override.returns(T::Array[Symbol]) }
      attr_reader :registered_methods

      # @param environment [Environment::Host] the block's host
      # @param registered_methods [Array<Symbol>] the manifest's registered integration verbs
      sig { params(environment: Environment::Host, registered_methods: T::Array[Symbol]).void }
      def initialize(environment:, registered_methods:)
        @environment = T.let(environment, T.nilable(Environment))
        @registered_methods = registered_methods
        @taps = T.let({}, T::Hash[String, T::Hash[String, T.untyped]])
        @declarations = T.let([], T::Array[ScopedDeclaration])
        @exports = T.let([], T::Array[ScopedDeclaration])
      end

      # @raise [NestedEnvironmentError] always
      sig { params(_os: T.any(Symbol, String), _block: T.untyped).void }
      def host(_os, &_block)
        raise NestedEnvironmentError, "`host` inside `#{environment}`: environment blocks are top level — a row is in one"
      end

      # @raise [NestedEnvironmentError] always
      sig { params(_name: T.any(Symbol, String), _kwargs: T.untyped, _block: T.untyped).void }
      def image(_name, **_kwargs, &_block)
        raise NestedEnvironmentError, "`image` inside `#{environment}`: environment blocks are top level — a row is in one"
      end
    end

    # Top-level DSL evaluated inside Dev::Deps.define { ... }: the universal
    # rows (EnvironmentRows with no environment), the environment blocks
    # (`image`, `host`), and what only the manifest as a whole says (taps,
    # the Lua version, registered integrations).
    class DSL
      extend T::Sig
      include EnvironmentRows

      # An `image` block named `host` (EnvironmentImage::HOST): the word is
      # dev.yml's `environment: host`, so an image of that name could never
      # be named as an environment.
      class ReservedImageNameError < ManifestError; end

      # A `brew` row whose formula is an interpreter the manifest pins
      # (`ruby "4.0.6"` and `brew "ruby"`; `python "3.12"` and
      # `brew "python@3.12"`): both would install and activate, and the
      # later activation file's prepend lands first, so the project would
      # run the formula's interpreter against the pin's gem tree (dev#938).
      class InterpreterRedeclaredAsBrewError < ManifestError; end

      # The interpreter verbs and the formula family each pins: a brew row
      # named the family, or `<family>@<anything>`, redeclares it.
      INTERPRETER_FAMILIES = T.let({ ruby: "ruby", python: "python" }.freeze, T::Hash[Symbol, String])

      # The GroupDSL verbs available ungrouped — EnvironmentRows' list, kept
      # under the name callers read it by.
      UNGROUPED_VERBS = EnvironmentRows::UNGROUPED_VERBS

      sig { override.returns(T::Hash[String, T::Hash[String, T.untyped]]) }
      attr_reader :taps

      sig { override.returns(T::Array[ScopedDeclaration]) }
      attr_reader :declarations

      sig { override.returns(T::Array[ScopedDeclaration]) }
      attr_reader :exports

      # @return [String, nil] declared Lua version
      sig { returns(T.nilable(String)) }
      attr_reader :lua_version_value

      # @return [Hash{Symbol => Class, String}] custom integration registrations
      sig { returns(T::Hash[Symbol, T.untyped]) }
      attr_reader :registered_integrations

      sig { override.returns(T::Array[Symbol]) }
      attr_reader :registered_methods

      sig { void }
      def initialize
        @taps = T.let({}, T::Hash[String, T::Hash[String, T.untyped]])
        @declarations = T.let([], T::Array[ScopedDeclaration])
        @exports = T.let([], T::Array[ScopedDeclaration])
        @lua_version_value = T.let(nil, T.nilable(String))
        @registered_integrations = T.let({}, T::Hash[Symbol, T.untyped])
        @registered_methods = T.let([], T::Array[Symbol])
      end

      # The top level is no environment: its rows are universal.
      #
      # @return [nil]
      sig { override.returns(T.nilable(Environment)) }
      def environment
        nil
      end

      # Refuse a brew row that redeclares a pinned interpreter, over the
      # whole manifest — the universal rows and every `host`/`image`
      # block's — naming both rows and the remedy. Run once the block has
      # been evaluated (Config.define), when every row is in.
      #
      # @return [void]
      # @raise [InterpreterRedeclaredAsBrewError]
      sig { void }
      def refuse_interpreter_redeclarations!
        pins = declarations.select { |decl| INTERPRETER_FAMILIES.key?(decl.integration) }
        return if pins.empty?

        declarations.select { |decl| decl.integration == :brew }.each do |row|
          family = row.name
          pin = pins.find { |candidate| INTERPRETER_FAMILIES.fetch(candidate.integration) == family }
          next unless pin

          raise InterpreterRedeclaredAsBrewError,
            "`#{spelled_brew(row)}` redeclares the #{family.capitalize} the manifest pins: `#{spelled(pin)}` is the " \
              "interpreter dev installs and activates, and a `#{family}` formula beside it puts a second #{family.capitalize} " \
              "on the project PATH, ahead of the pin — drop the brew row; a target that runs on the pin reaches it through " \
              "the `project` group"
        end
      end

      # The interpreter line as the author wrote it: the exact or ranged
      # version for ruby, the minor for python.
      #
      # @param pin [ScopedDeclaration] an interpreter declaration
      # @return [String]
      sig { params(pin: ScopedDeclaration).returns(String) }
      private def spelled(pin)
        version = pin.requirement.to_s
        version = pin.integration == :python ? version.delete_prefix("~") : version.delete_prefix("=")
        "#{pin.integration} #{version.inspect}"
      end

      # The brew row as the author wrote it: BrewAsk keeps the family as the
      # name and a `@<line>` suffix as a `~` requirement.
      #
      # @param row [ScopedDeclaration] a brew declaration
      # @return [String]
      sig { params(row: ScopedDeclaration).returns(String) }
      private def spelled_brew(row)
        requirement = row.requirement.to_s
        formula = requirement.start_with?("~") ? "#{row.name}@#{requirement.delete_prefix("~")}" : row.name
        "brew #{formula.inspect}"
      end

      # Declare the Lua version for LuaRocks integration.
      #
      # @param version [String, Symbol] Lua version (e.g. "5.1")
      # @return [void]
      sig { params(version: T.any(String, Symbol)).void }
      def lua_version(version)
        @lua_version_value = version.to_s.strip
      end

      # Open the host environment of one OS: `host :darwin do … end`. Its
      # rows and groups exist on that host alone — the Mac's editor and
      # Xcode, a Linux box's tooling — symmetrical with `image`, which is
      # the other kind of environment. `environment: host` in dev.yml
      # resolves to the host environment of the machine a target lands on.
      #
      # @param os [Symbol, String] :darwin or :linux
      # @return [void]
      # @raise [Environment::UnknownHostError] for an OS dev never hosts on
      sig { params(os: T.any(Symbol, String), block: T.nilable(T.proc.bind(HostDSL).void)).void }
      def host(os, &block)
        rows = HostDSL.new(environment: Environment::Host.new(os: os.to_sym), registered_methods: @registered_methods)
        rows.instance_eval(&block) if block
        merge(rows)
      end

      # Declare a Homebrew tap.
      #
      # @param name [String, Symbol] tap identifier (e.g. "d3mlabs/d3mlabs")
      # @param url [String, nil] tap URL; file:// means a local tap
      # @return [void]
      sig { params(name: T.any(String, Symbol), url: T.untyped).void }
      def tap(name, url: nil)
        name_str = name.to_s
        @taps[name_str] = {
          "name" => name_str,
          "url"  => url && url.to_s,
        }
      end

      # Register a custom integration: maps the name to an Integration class
      # and creates a DSL method so it can be used inside group blocks.
      #
      # @param name [Symbol, String] integration identifier (e.g. :wow_curseforge)
      # @param klass [Class, String] Integration subclass or its name
      # @return [void]
      sig { params(name: T.any(Symbol, String), klass: T.untyped).void }
      def register(name, klass)
        sym = name.to_sym
        @registered_integrations[sym] = klass
        @registered_methods << sym
      end

      # Declare an environment image: the floor it derives from (a
      # dependency, resolved to a digest at `dev deps update`) and, in the
      # block, the project's OS layer as `apt` lines. dev builds the image
      # from the lock and publishes it; a host runs inside it unless it was
      # provisioned from it.
      #
      # Top level only, and never an export: the environment is the
      # project's, not a group's. Several blocks declare several images;
      # commands name them.
      #
      # @param name [String, Symbol] the image's name in the registry
      # @param from [String] the floor, `<registry>/<repository>:<tag>`
      # @param registry [String, nil] where the image publishes; defaults to
      #   the floor's registry prefix — beside what it derives from
      # @return [void]
      sig do
        params(
          name: T.any(String, Symbol),
          from: String,
          registry: T.nilable(String),
          block: T.nilable(T.proc.bind(ImageDSL).void),
        ).void
      end
      def image(name, from:, registry: nil, &block)
        name_str = name.to_s
        raise GroupDSL::EmptyNameError, "image name cannot be empty" if name_str.empty?
        if name_str == EnvironmentImage::HOST
          raise ReservedImageNameError,
            "`#{EnvironmentImage::HOST}` cannot name an image: it is dev.yml's `environment: #{EnvironmentImage::HOST}`, " \
              "the command placement that is no image"
        end

        image_dsl = ImageDSL.new(environment: Environment::Image.new(name: name_str), registered_methods: @registered_methods)
        image_dsl.instance_eval(&block) if block
        @declarations << ScopedDeclaration.new(
          declaration: Declaration.new(name: name_str, integration: :image, coordinate: ImageRef.parse(from)),
          scope: Scope.new(group: Scope::ROOT_GROUP),
          materialization: {
            "apt" => image_dsl.packages,
            "registry" => registry || ImageDSL.registry_of(from),
          }.merge(image_dsl.container_shape),
        )
        merge(image_dsl)
      end
    end

    # DSL inside an `image` block: what the environment image is made of
    # beyond its floor, the rows its environment holds, and how its
    # container is shaped. `apt` makes the image, since exactly that much
    # can be locked and compared; the image's platform is the floor's,
    # read from the registry at `dev deps update` and recorded in the
    # lock, nothing the block says. Groups and declaration lines
    # (EnvironmentRows) are the rows a `dev up` inside the image installs
    # into its data root — they enter no layer and no digest. `persist`,
    # `volume` and `run_env` shape the container the image runs as; none
    # of the three enters the image or its digest. What the image can
    # build is nothing it declares: a target placed in it with the rows it
    # needs is the project's claim, proven by the build.
    class ImageDSL
      extend T::Sig
      include EnvironmentRows

      # An `apt` argument that is not a Debian package name — including
      # `name=version`: a distro package cannot be pinned, the image is the
      # pin.
      class InvalidPackageNameError < ManifestError; end

      # Debian policy §5.6.1: lower-case alphanumerics, `+ - .`, at least
      # two characters, starting alphanumeric.
      PACKAGE_NAME = /\A[a-z0-9][a-z0-9+.-]+\z/

      sig { override.returns(T.nilable(Environment)) }
      attr_reader :environment

      sig { override.returns(T::Hash[String, T::Hash[String, T.untyped]]) }
      attr_reader :taps

      sig { override.returns(T::Array[ScopedDeclaration]) }
      attr_reader :declarations

      sig { override.returns(T::Array[ScopedDeclaration]) }
      attr_reader :exports

      sig { override.returns(T::Array[Symbol]) }
      attr_reader :registered_methods

      # @return [Array<String>] the apt packages, sorted and unique
      sig { returns(T::Array[String]) }
      def packages
        @packages.sort.uniq
      end

      # The container's shape as lock metadata: only what the block said —
      # a block that said nothing adds nothing, so a lock without these
      # keys reads as it did before they existed.
      #
      # @return [Hash{String => Object}] `persist`, `volumes`, `run_env`, each only when declared
      sig { returns(T::Hash[String, T.untyped]) }
      def container_shape
        shape = {}
        shape["persist"] = true if @persist
        shape["volumes"] = @volumes.dup unless @volumes.empty?
        shape["run_env"] = @run_env.dup unless @run_env.empty?
        shape
      end

      # @param environment [Environment::Image] the block's image, by name
      # @param registered_methods [Array<Symbol>] the manifest's registered integration verbs
      sig { params(environment: Environment::Image, registered_methods: T::Array[Symbol]).void }
      def initialize(environment:, registered_methods:)
        @environment = T.let(environment, T.nilable(Environment))
        @registered_methods = registered_methods
        @taps = T.let({}, T::Hash[String, T::Hash[String, T.untyped]])
        @declarations = T.let([], T::Array[ScopedDeclaration])
        @exports = T.let([], T::Array[ScopedDeclaration])
        @packages = T.let([], T::Array[String])
        @persist = T.let(false, T::Boolean)
        @volumes = T.let([], T::Array[String])
        @run_env = T.let({}, T::Hash[String, String])
      end

      # Add distro packages to the image's OS layer.
      #
      # @param names [Array<String>] Debian package names, no versions
      # @return [void]
      # @raise [InvalidPackageNameError]
      sig { params(names: String).void }
      def apt(*names)
        names.each do |name|
          unless PACKAGE_NAME.match?(name)
            raise InvalidPackageNameError,
              "#{name.inspect} is not a package name — `apt` takes Debian package names, never versions: " \
                "a distro package cannot be pinned, the image is the pin"
          end
        end
        @packages.concat(names)
      end

      # Run this image's commands in one long-lived container (a `docker
      # exec` each) instead of a fresh `--rm` one: the writable layer keeps
      # an incremental build's state between commands.
      #
      # @param enabled [Boolean]
      # @return [void]
      sig { params(enabled: T::Boolean).void }
      def persist(enabled)
        @persist = enabled
      end

      # Mount into this image's container, exactly as written (`docker run
      # -v`). Repeatable.
      #
      # @param spec [String] `host:container[:opts]`
      # @return [void]
      sig { params(spec: String).void }
      def volume(spec)
        @volumes << spec
      end

      # Environment a command in this image's container receives (`docker
      # run -e`), each value a Dev::Credentials "namespace/key" reference
      # resolved when the command runs. Repeatable; later keys add.
      #
      # @param mapping [Hash{String => String}] env var name → credential reference
      # @return [void]
      sig { params(mapping: T::Hash[String, String]).void }
      def run_env(mapping)
        @run_env.merge!(mapping)
      end

      # @raise [NestedEnvironmentError] always
      sig { params(_os: T.any(Symbol, String), _block: T.untyped).void }
      def host(_os, &_block)
        raise NestedEnvironmentError, "`host` inside `#{environment}`: environment blocks are top level — a row is in one"
      end

      # @raise [NestedEnvironmentError] always
      sig { params(_name: T.any(Symbol, String), _kwargs: T.untyped, _block: T.untyped).void }
      def image(_name, **_kwargs, &_block)
        raise NestedEnvironmentError, "`image` inside `#{environment}`: environment blocks are top level — a row is in one"
      end

      class << self
        extend T::Sig

        # The registry prefix of a floor reference: everything before the
        # last path segment. `ghcr.io/d3mlabs/unreal-engine-build-base:ue5.8-3`
        # → `ghcr.io/d3mlabs`.
        #
        # @param from [String]
        # @return [String]
        sig { params(from: String).returns(String) }
        def registry_of(from)
          segments = from.split("/")
          segments.take(segments.size - 1).join("/")
        end
      end
    end

    # What a `brew` line asks, read once for the group and env forms of the
    # verb. The arguments sort into the declaration's fields: the formula
    # spec's name is the package, `tap:` is the coordinate (TapName), `cask:`
    # routes to the :cask integration (a separate universe), and the
    # requirement is whichever one form was given — the positional
    # (`brew "llvm", "~18"`), `version:` (brew's family suffix, `"18"`
    # meaning `~18`), or the spec's own `@` (`brew "llvm@18"`), the three
    # spellings of one ask. What remains rides as options.
    class BrewAsk
      extend T::Sig

      # The requirement was said in more than one of its three spellings.
      class TwoRequirementsError < ManifestError; end

      # @return [Declaration] the ask as a declaration
      sig { returns(Declaration) }
      attr_reader :declaration

      # @param declaration [Declaration]
      sig { params(declaration: Declaration).void }
      def initialize(declaration:)
        @declaration = declaration
      end

      class << self
        extend T::Sig

        # @param name [String] formula spec (`llvm`, `llvm@18`) or cask name
        # @param requirement [String, nil] the positional requirement
        # @param opts [Hash{Symbol => Object}] the keyword options
        # @return [BrewAsk]
        # @raise [TwoRequirementsError] if more than one spelling is given
        # @raise [FormulaSpec::InvalidSpecError] if the spec's suffix is not dotted digits
        # @raise [Requirement::ParseError] if the positional is not a requirement
        sig { params(name: String, requirement: T.nilable(String), opts: T::Hash[Symbol, T.untyped]).returns(BrewAsk) }
        def parse(name, requirement, opts)
          options = opts.dup
          cask = options.delete(:cask)
          tap = options.delete(:tap)
          suffix = options.delete(:version)
          # A versioned cask is its own name in Homebrew (`temurin@21`), so
          # a cask's `@` is not read as a family suffix.
          spec = cask ? FormulaSpec.new(name: name) : FormulaSpec.parse(name)

          spellings = {
            "a positional requirement" => requirement && Requirement.parse(requirement),
            "version:" => suffix && FormulaSpec.parse("#{spec.name}@#{suffix}").requirement,
            "the @ suffix" => spec.versioned? ? spec.requirement : nil,
          }.compact
          if spellings.size > 1
            raise TwoRequirementsError,
              "brew #{name.inspect}: the requirement is given as #{spellings.keys.join(" and ")} — " \
                "say it once (`brew \"#{spec.name}\", \"#{spellings.values.first}\"`)"
          end

          new(
            declaration: Declaration.new(
              name: spec.name,
              integration: cask ? Dependency::CASK_INTEGRATION : :brew,
              requirement: spellings.values.first || Requirement::Any.new,
              options: options.transform_keys(&:to_s),
              coordinate: tap.nil? ? nil : TapName.new(name: tap.to_s),
            ),
          )
        end
      end
    end

    # DSL for per-environment entries (inside group :build for env-specific brew).
    class EnvDSL
      extend T::Sig

      class EmptyNameError < ManifestError; end

      # @return [Array<ScopedDeclaration>] declarations made inside this env block
      sig { returns(T::Array[ScopedDeclaration]) }
      attr_reader :declarations

      # @param group [Symbol] enclosing group, stamped onto declarations
      # @param environment [Environment, nil] the enclosing block's environment
      # @param env [String, nil] environment name ("ci" / "dev"), stamped onto declarations
      sig { params(group: Symbol, environment: T.nilable(Environment), env: T.nilable(String)).void }
      def initialize(group: Scope::ROOT_GROUP, environment: nil, env: nil)
        @declarations = T.let([], T::Array[ScopedDeclaration])
        @group = group
        @environment = environment
        @env = env
      end

      # Declare a Homebrew formula/cask scoped to this environment. The
      # arguments read as GroupDSL#brew's (BrewAsk).
      #
      # @param name [String, Symbol] formula spec (`llvm`, `llvm@18`) or cask name
      # @param requirement [String, nil] a requirement over the family's versions
      # @param opts [Hash] options (tap:, version:, cask:)
      # @return [void]
      # @raise [EmptyNameError] if the name is empty
      # @raise [BrewAsk::TwoRequirementsError] if the requirement is said twice
      sig { params(name: T.any(String, Symbol), requirement: T.nilable(String), opts: T.untyped).void }
      def brew(name, requirement = nil, **opts)
        raise EmptyNameError, "brew dependency name cannot be empty" if name.to_s.empty?

        ask = BrewAsk.parse(name.to_s, requirement, opts)
        @declarations << ScopedDeclaration.new(
          declaration: ask.declaration,
          scope: Scope.new(group: @group, environment: @environment, env: @env),
        )
      end
    end

    # DSL for group-scoped deps: declarations (project/test), brew + nested env (build).
    class GroupDSL
      extend T::Sig

      class EmptyNameError < ManifestError; end

      # A `ruby` line without `tap:`: there is no tap to range the
      # `ruby@X.Y.Z` family over, and dev guesses none.
      class NoRubyTapError < ManifestError; end

      # A commit pin (cmake commit:, gh sha:) that is not a full 40-char SHA.
      # Conflict rejection compares revisions textually, so only the
      # canonical spelling keeps equality trustworthy.
      class InvalidRevisionError < ManifestError; end

      # A git-backed dep with nothing to select or address: a cmake dep with
      # no requirement, tag:, branch:, or commit:, a gh dep with no
      # requirement, tag: or sha:. An unconstrained enumeration would pin an
      # arbitrary ref, so the ask must say what it wants.
      class MissingRefError < ManifestError; end

      # A verb's requirement given in two spellings at once — the positional
      # and the keyword that is its sugar (`tag:`, `buildid:`, `version:`).
      class TwoRequirementsError < ManifestError; end

      # `assets:` on a gh dep pinned at a sha:. Release assets hang off a
      # release, and a commit publishes none — the only thing GitHub serves
      # for a bare commit is its source, so a sha: pin is a source tree.
      class AssetsAtCommitError < ManifestError; end

      # `os:` or `arch:` on a gh dep without `assets:`. The two spell an
      # asset pattern's placeholders for an upstream; a source tree selects
      # no asset and has nothing to spell.
      class SpellingWithoutAssetsError < ManifestError; end

      # `apt` outside an `image` block. A distro package is not a dependency
      # dev can lock; the image its packages produce is, so the lines live in
      # the block that produces it.
      class AptOutsideImageError < ManifestError; end

      # A `targets:` entry that is not a target of the row's dependency: a
      # target name's first segment is the dependency's name
      # (DependencyTarget), so `SML`'s targets are `SML` or `SML-…`.
      class TargetNotOfDependencyError < ManifestError; end

      # `targets:` on a steam row naming more than one: a steam pin is one
      # depot in one tree, and SteamCMD provisions it for one platform.
      class SeveralDepotTargetsError < ManifestError; end

      # A `carries:` entry that is not a Carry: a row carries `:workflows`
      # (the package's `/workflows` files, rendered to `.github/workflows/`
      # at `dev deps update`), nothing else.
      class UnknownCarryError < ManifestError; end

      # The canonical git address: a full 40-char lowercase hex SHA.
      FULL_SHA = /\A[0-9a-f]{40}\z/

      # The platform a steam depot is locked for when its row names no
      # target: the dedicated server is Linux-only in our pipeline.
      STEAM_DEFAULT_PLATFORM = Lifecycle::Platform::Linux64

      # What a wwise declaration downloads unless told otherwise: the SDK
      # package alone (Authoring is the Wwise application bundle, which the
      # downloader cannot extract and a build never needs), for the Windows
      # toolchains, Linux, and the platform-independent files (see #wwise).
      WWISE_DEFAULT_PACKAGES = T.let(["SDK"].freeze, T::Array[String])
      WWISE_DEFAULT_DEPLOYMENT_PLATFORMS = T.let(["Windows_vc160", "Windows_vc170", "Linux", ""].freeze, T::Array[String])

      # @return [Array<ScopedDeclaration>] declarations made inside this group
      sig { returns(T::Array[ScopedDeclaration]) }
      attr_reader :declarations

      # @param group [Symbol] group name (e.g. :project, :test, :build)
      # @param environment [Environment, nil] the environment block the group is written in; nil is universal
      # @param registered_methods [Array<Symbol>] dynamically registered integration methods
      sig { params(group: Symbol, environment: T.nilable(Environment), registered_methods: T::Array[Symbol]).void }
      def initialize(group:, environment: nil, registered_methods: [])
        @group = group
        @environment = environment
        @declarations = T.let([], T::Array[ScopedDeclaration])
        @registered_methods = registered_methods
      end

      # Declare a CMake dependency. Expands github: shorthand if present.
      #
      # Two universes behind one verb, split by the source's shape:
      #   - repo:/github: — a git universe under :cmake. The requirement
      #     selects over the remote's enumerated refs: `tag:` and `branch:`
      #     are an exact ref by name, the positional a range over the refs
      #     that are versions (`"~1.3"`); commit: is a revision — an
      #     address into the continuous space, full 40-char SHA only.
      #   - url: — an artifact universe under :url. The URL is the entire
      #     address, so nothing selects: a tag: here is a display label
      #     riding materialization, not a requirement.
      #
      # cmake_targets:/cmake_namespace: are install instructions (they shape
      # the generated deps.targets.cmake), so they ride materialization for
      # both universes.
      #
      # @param name [String, Symbol] dependency name
      # @param requirement [String, nil] a requirement over the remote's version tags
      # @param spec [Hash] options (tag:, branch:, commit:, repo:, url:, github:,
      #   cmake_targets:, cmake_namespace:, etc.)
      # @return [void]
      # @raise [InvalidRevisionError] if commit: is not a full 40-char SHA
      # @raise [MissingRefError] if a git-backed dep names no ref at all
      # @raise [TwoRequirementsError] if the requirement is given twice
      sig { params(name: T.any(String, Symbol), requirement: T.nilable(String), spec: T.untyped).void }
      def cmake(name, requirement = nil, **spec)
        spec = expand_github(name.to_s, spec)
        url = spec.delete(:url)&.to_s
        repo = spec.delete(:repo)&.to_s
        revision = spec.delete(:commit)&.to_s

        materialization = {}
        %i[cmake_targets cmake_namespace].each do |key|
          value = spec.delete(key)
          materialization[key.to_s] = value if value
        end

        if url
          label = spec.delete(:tag)
          materialization["version_label"] = label.to_s if label
          return add_declaration(name, :url, spec, requirement: Requirement.parse(requirement), coordinate: Url.new(url:),
            materialization: materialization)
        end

        validate_full_sha!("cmake", name.to_s, :commit, revision)
        ref = spec.delete(:tag) || spec.delete(:branch)
        named = ref.nil? ? nil : Requirement::Exact.new(version: ref.to_s)
        asked = one_requirement("cmake", name.to_s, requirement, "tag:/branch:", named)
        if revision.nil? && asked.any?
          raise MissingRefError,
            "cmake #{name} names no requirement, tag:, branch:, or commit: — an unconstrained git universe " \
              "would pin an arbitrary ref"
        end

        add_declaration(name, :cmake, spec, requirement: asked, coordinate: repo.nil? ? nil : GitRemote.new(url: repo), revision: revision,
          materialization: materialization)
      end

      # Declare a Ruby gem scoped to this group (group name -> bundler group).
      #
      # @param name [String, Symbol] gem name
      # @param requirement [String, nil] requirement (e.g. "^1.17")
      # @param spec [Hash] additional bundler options (e.g. require:, git:)
      # @return [void]
      # @raise [Requirement::ParseError] if the requirement does not parse
      sig { params(name: T.any(String, Symbol), requirement: T.nilable(String), spec: T.untyped).void }
      def gem(name, requirement = nil, **spec)
        add_declaration(name, :bundler, spec, requirement: Requirement.parse(requirement))
      end

      # Declare a LuaRocks dependency with an optional requirement.
      #
      # @param name [String, Symbol] rock name
      # @param requirement [String, nil] requirement (e.g. ">= 3.5")
      # @param spec [Hash] additional options
      # @return [void]
      # @raise [Requirement::ParseError] if the requirement does not parse
      sig { params(name: T.any(String, Symbol), requirement: T.nilable(String), spec: T.untyped).void }
      def luarocks(name, requirement = nil, **spec)
        add_declaration(name, :luarocks, spec, requirement: Requirement.parse(requirement))
      end

      # Declare a pip package installed into the project venv (see `python`).
      # The transitive tree is resolved by pip at install time, so only the
      # top-level packages you depend on need declaring — mirroring luarocks.
      #
      # @param name [String, Symbol] distribution name (e.g. "totalsegmentator")
      # @param requirement [String, nil] requirement (e.g. ">=2.0", "2.0.5"; `~2.0.3` reads as PEP 440's `~=2.0.3`)
      # @param spec [Hash] additional options (e.g. host:)
      # @return [void]
      # @raise [Requirement::ParseError] if the requirement does not parse
      sig { params(name: T.any(String, Symbol), requirement: T.nilable(String), spec: T.untyped).void }
      def pip(name, requirement = nil, **spec)
        add_declaration(name, :pip, spec, requirement: Requirement.parse(requirement))
      end

      # Declare a Satisfactory mod dependency from ficsit.app.
      #
      # The requirement is the positional or `version:`, the keyword SMR's
      # own pages write a mod's constraint under — the same semver range
      # syntax, so the keyword is the positional under ficsit.app's name.
      #
      # A bare row locks every target the mod publishes (the client and
      # the two dedicated servers); `targets:` narrows it to the named
      # ones, in dev's grammar (`targets: ["SML-server-linux64"]`). Nothing
      # defaults a target.
      #
      # @param mod_reference [String, Symbol] mod reference (e.g. "SML", "AreaActions")
      # @param requirement [String, nil] requirement (e.g. "^3.12", ">=1.0")
      # @param version [String, nil] the same requirement, as SMR writes it (e.g. "^3.12.0")
      # @param spec [Hash] additional options (targets:, etc.)
      # @return [void]
      # @raise [TwoRequirementsError] if both the positional and version: are given
      # @raise [Requirement::ParseError] if either is not a requirement
      # @raise [TargetNotOfDependencyError] if a targets: entry is not the mod's
      sig do
        params(
          mod_reference: T.any(String, Symbol),
          requirement: T.nilable(String),
          version: T.nilable(String),
          spec: T.untyped,
        ).void
      end
      def ficsit(mod_reference, requirement = nil, version: nil, **spec)
        name = mod_reference.to_s
        asked = one_requirement("ficsit", name, requirement, "version:", version && Requirement.parse(version))
        add_declaration(mod_reference, :ficsit, spec, requirement: asked)
      end

      # Declare a GitHub dependency: one package as its publisher put it on
      # GitHub, in one of two shapes:
      #   - assets:  the upstream's published archives — release asset(s)
      #              matching a glob (e.g. the CSS engine tarball): a zip, a
      #              `.tar.gz`, or a `.tar.zst` whole or split. For a release
      #              that ships one archive per platform, the glob names the
      #              installing host with `{os}` and `{arch}` (Dev::Platform's
      #              spelling: darwin/linux/windows, x86_64/arm64), and
      #              os:/arch: map dev's spelling to the upstream's where they
      #              differ:
      #                gh "DepotDownloader", github: "SteamRE/DepotDownloader",
      #                   tag: "DepotDownloader_3.4.0",
      #                   assets: "DepotDownloader-{os}-{arch}.zip",
      #                   os: { darwin: "macos" }, arch: { x86_64: "x64" }
      #              Each host installs its own asset and keeps its own tree
      #              (placed under its platform in the store); the lock still
      #              records every asset of the tag. A glob without a
      #              placeholder is the glob it always was.
      #   - no assets:  the source tree at the tag or commit, published
      #              as-is (a header-only library, an engine another dev.yml
      #              target builds). The manifest says what the project
      #              depends on, never how fetched bytes are transformed:
      #              anything that builds the tree is a dev.yml target with a
      #              `builder:` whose `deps:` names the row's group.
      #
      # Two ways to say which version, exactly one of them:
      #   - a requirement over the repo's enumerated releases+tags universe
      #     (TagScheme): `tag:` names one tag exactly, as spelled; the
      #     positional ranges over the tags that are versions (`">= 5.6"`,
      #     a leading `v` read past).
      #   - sha:  a revision — an address into the continuous space between
      #           tags, full 40-char commit SHA only. No release exists for a
      #           bare commit, so a sha: pin is a source tree.
      #
      # The first argument is the declaration name. With github:/repo: it is the name and
      # the slug comes from that option; otherwise it is the "owner/repo" slug and the
      # name is its basename (e.g. gh "EpicGames/UnrealEngine" -> name "UnrealEngine").
      #
      # `carries: :workflows` acknowledges running the package's process:
      # `dev deps update` renders each file of the package's `workflows/`
      # (a target's `/workflows` files) to this repo's `.github/workflows/`
      # at the locked version (CarriedWorkflows).
      #
      # @param name_or_slug [String, Symbol] dependency name, or "owner/repo" slug
      # @param requirement [String, nil] a requirement over the repo's version tags
      # @param tag [String, nil] exact tag (e.g. "5.6.1-release") — no floating "latest"
      # @param sha [String, nil] full 40-char commit SHA to pin instead of a tag
      # @param github [String, nil] "owner/repo" slug (shorthand; makes the first arg the name)
      # @param repo [String, nil] alias for github:
      # @param assets [String, nil] glob selecting prebuilt release assets, `{os}` / `{arch}` allowed
      # @param os [Hash{Symbol, String => String}, nil] the upstream's spelling of `{os}` per dev spelling
      # @param arch [Hash{Symbol, String => String}, nil] the upstream's spelling of `{arch}` per dev spelling
      # @param spec [Hash] additional options
      # @return [void]
      # @raise [MissingRefError] if no requirement, tag: or sha: is given
      # @raise [TwoRequirementsError] if both the positional and tag: are given
      # @raise [InvalidRevisionError] if sha: is not a full 40-char SHA
      # @raise [AssetsAtCommitError] if assets: is combined with sha:
      # @raise [SpellingWithoutAssetsError] if os: or arch: is given without assets:
      # @raise [AssetPattern::UnknownPlaceholderError] if assets: names a placeholder other than the two
      # @raise [AssetPattern::AliasWithoutPlaceholderError] if os:/arch: spells a placeholder assets: lacks
      # @raise [AssetPattern::UnknownPlatformSpellingError] if os:/arch: is keyed on a spelling that is not dev's
      sig do
        params(
          name_or_slug: T.any(String, Symbol),
          requirement: T.nilable(String),
          tag: T.nilable(String),
          sha: T.nilable(String),
          github: T.nilable(String),
          repo: T.nilable(String),
          assets: T.nilable(String),
          os: T.nilable(T::Hash[T.any(String, Symbol), T.any(String, Symbol)]),
          arch: T.nilable(T::Hash[T.any(String, Symbol), T.any(String, Symbol)]),
          spec: T.untyped,
        ).void
      end
      def gh(name_or_slug, requirement = nil, tag: nil, sha: nil, github: nil, repo: nil, assets: nil, os: nil, arch: nil, **spec)
        slug = (github || repo || name_or_slug).to_s
        name = (github || repo) ? name_or_slug.to_s : T.must(slug.split("/").last)
        if assets.nil? && (os || arch)
          raise SpellingWithoutAssetsError,
            "gh #{name.inspect}: os:/arch: spell an assets: pattern's {os}/{arch} for the upstream, and there is no assets:"
        end
        asked = one_requirement("gh", name, requirement, "tag:", tag && Requirement::Exact.new(version: tag))
        if asked.any? && sha.nil?
          raise MissingRefError,
            "gh #{name.inspect} names no requirement, tag: or sha: — a gh pin never floats to the latest release"
        end
        validate_full_sha!("gh", name, :sha, sha)
        if sha && assets
          raise AssetsAtCommitError,
            "gh #{name.inspect}: assets: selects release assets, and a commit publishes no release — " \
              "a sha: pin is a source tree"
        end

        # Sorted into fields: the slug is the coordinate (RepoSlug), the tag is
        # the requirement (or the sha the revision — Declaration refuses
        # both), and how to materialize (which assets to fetch, in which
        # spelling per host) is install instruction — the repository never
        # sees any of it. Where it lands is the store's:
        # ~/.dev/gh/<slug>/<tag-or-sha>, under the host's platform when the
        # pattern names it.
        materialization = assets ? AssetPattern.new(glob: assets, os: os || {}, arch: arch || {}).to_lock : {}
        add_declaration(name, :gh, spec, requirement: asked, coordinate: RepoSlug.new(slug:), revision: sha, materialization: materialization)
      end

      # Declare a Steam application dependency (e.g. the Satisfactory Dedicated
      # Server), provisioned via SteamCMD into the store (~/.dev/steam/<app>/<buildid>).
      #
      # A steam pin is one depot, locked under one target name in dev's
      # grammar (`SatisfactoryServer-linux64`): the one `targets:` names,
      # or the dependency on the dedicated server's default platform
      # ({STEAM_DEFAULT_PLATFORM}) when the row names none. Steam publishes
      # no enumerable set of depot platforms for the Resolver to lock every
      # one of, so the row's target is the pin's, and `targets:` takes one.
      # Pass buildid: (or the positional `"= <buildid>"`) to assert an exact
      # build; otherwise the resolver floats to the branch's current build.
      # A range is nothing Steam can answer (SteamScheme) until a build
      # history exists (dev#631).
      #
      # @param name [String, Symbol] dependency name (e.g. "SatisfactoryServer")
      # @param requirement [String, nil] an exact buildid, as a requirement
      # @param app [Integer, String] Steam app id (e.g. 1690800)
      # @param branch [String] Steam branch (default "public")
      # @param buildid [Integer, String, nil] the exact build asserted
      # @param targets [Array<String>, String, nil] the one target the depot is locked under
      # @param spec [Hash] additional options
      # @return [void]
      # @raise [TwoRequirementsError] if both the positional and buildid: are given
      # @raise [TargetNotOfDependencyError] if the target is not the dependency's
      # @raise [SeveralDepotTargetsError] if targets: names more than one
      sig do
        params(
          name: T.any(String, Symbol),
          requirement: T.nilable(String),
          app: T.any(Integer, String),
          branch: String,
          buildid: T.nilable(T.any(Integer, String)),
          targets: T.nilable(T.any(String, Symbol, T::Array[T.any(String, Symbol)])),
          spec: T.untyped,
        ).void
      end
      def steam(name, requirement = nil, app:, branch: SteamBranch::DEFAULT_BRANCH, buildid: nil, targets: nil, **spec)
        # Sorted into fields: the app id and branch are the coordinate
        # (which branch's universe — SteamBranch), the buildid is the
        # requirement, and the depot SteamCMD provisions (an install
        # instruction, not a version fact) is materialization.
        asked = one_requirement("steam", name.to_s, requirement, "buildid:", buildid && Requirement::Exact.new(version: buildid.to_s))
        add_declaration(name, :steam, spec, requirement: asked, coordinate: SteamBranch.new(app: app.to_s, branch: branch),
          materialization: depot_materialization(name.to_s, targets))
      end

      # Declare the Epic Games Store's BuildPatchTool, provisioned from the
      # zip Epic serves into the store (~/.dev/egs/<name>/<digest>). Pinning
      # it gives the project its `deploy egs` channel.
      #
      # The universe is url-shaped: the zip is the whole address, hashed on
      # first use at `dev deps update` and verified at install, so the
      # declaration takes no version. A project behind a mirror names it
      # with url:.
      #
      # @param name [String, Symbol] dependency name (BuildPatchTool::NAME by convention)
      # @param url [String] where the zip is served from
      # @param spec [Hash] additional options
      # @return [void]
      sig { params(name: T.any(String, Symbol), url: String, spec: T.untyped).void }
      def egs(name = BuildPatchTool::NAME, url: BuildPatchTool::DOWNLOAD_URL, **spec)
        add_declaration(name, :egs, spec, coordinate: Url.new(url:))
      end

      # Declare a dependency using any registered integration by name.
      #
      # @param name [String, Symbol] dependency name
      # @param requirement [String, nil] a requirement, in dev's language
      # @param integration [Symbol, String] integration identifier (e.g. :wow_curseforge)
      # @param spec [Hash] additional options, the integration's own
      # @return [void]
      # @raise [Requirement::ParseError] if the requirement does not parse
      sig do
        params(
          name: T.any(String, Symbol),
          requirement: T.nilable(String),
          integration: T.any(Symbol, String),
          spec: T.untyped,
        ).void
      end
      def custom(name, requirement = nil, integration:, **spec)
        add_declaration(name, integration.to_sym, spec, requirement: Requirement.parse(requirement))
      end

      # Pin the Xcode toolchain — a first-class dep like ruby, but riding the
      # normal resolver -> lockfile -> install pipeline. The integration is
      # inherently darwin-scoped (Xcode only exists on macOS; a no-op on other
      # hosts), so the declaration is safe without explicit host gating. dev
      # installs the pin to /Applications/Xcode-<version>.app via the xcodes
      # CLI — the xcode integration's own need, locked into the project with
      # provenance and installed first — and publishes DEVELOPER_DIR via
      # shadowenv.
      #
      # @param version [String, Symbol] exact Xcode version (e.g. "26.1.1")
      # @param spec [Hash] additional options
      # @return [void]
      # @raise [ArgumentError] if the version is blank — Apple publishes no
      #   registry to select from, so the exact version is the whole ask
      sig { params(version: T.any(String, Symbol), spec: T.untyped).void }
      def xcode(version, **spec)
        revision = version.to_s.strip
        raise ArgumentError, "xcode requires an exact version (e.g. xcode \"26.1.1\")" if revision.empty?

        # The exact version is an address, not a requirement: there is no
        # universe to select over, so it rides the declaration's revision and
        # XcodeRepository#at lifts it as the identity.
        add_declaration("xcode", :xcode, spec, revision: revision)
      end

      # Declare the Wwise SDK together with its Unreal Engine integration
      # package, downloaded by wwise-cli into the store (~/.dev/wwise/<sdk>)
      # laid out as wwise-cli's own cache. wwise-cli is the wwise
      # integration's own need, locked into the project with provenance and
      # installed first. The Audiokinetic login comes from Dev::Credentials
      # (WWISE_EMAIL / WWISE_PASSWORD).
      #
      # Audiokinetic publishes no version list without a login, so like xcode
      # the SDK version is an address: it rides the declaration's revision.
      # The integration package is versioned separately by Audiokinetic but
      # consumed only alongside the SDK, so it is an install instruction —
      # "also cache integration V for UE 5.6" — riding materialization with
      # the package and deployment-platform selection.
      #
      # The empty ("") deployment platform in the default is required, not
      # cosmetic: wwise-cli keeps a file only when its value for each filter
      # group is allowed, and the platform-independent SDK files (the base
      # headers) carry an empty DeploymentPlatforms value.
      #
      # @param name [String, Symbol] dependency name (e.g. "Wwise")
      # @param sdk [String] exact SDK version (e.g. "2023.1.14.8770")
      # @param integration [String] exact Unreal integration version (e.g. "2023.1.14.3555")
      # @param ue [String] Unreal Engine version the integration package targets, "<major>.<minor>"
      # @param packages [Array<String>] Wwise packages to download (default: the SDK alone)
      # @param deployment_platforms [Array<String>] SDK platform variants to download
      # @param spec [Hash] additional options
      # @return [void]
      # @raise [ArgumentError] if sdk, integration or ue is blank — there is
      #   no registry to select from, so each exact value is the whole ask
      sig do
        params(
          name: T.any(String, Symbol),
          sdk: String,
          integration: String,
          ue: String,
          packages: T::Array[String],
          deployment_platforms: T::Array[String],
          spec: T.untyped,
        ).void
      end
      def wwise(name, sdk:, integration:, ue:, packages: WWISE_DEFAULT_PACKAGES,
        deployment_platforms: WWISE_DEFAULT_DEPLOYMENT_PLATFORMS, **spec)
        { sdk:, integration:, ue: }.each do |field, value|
          next unless value.strip.empty?

          raise ArgumentError, "wwise #{name.inspect}: #{field}: requires an exact value (e.g. #{field}: \"2023.1.14.8770\")"
        end

        # "integration_version", not "integration": the lockfile owns the
        # latter as the section key and strips it from a pin's metadata.
        materialization = {
          "integration_version" => integration,
          "ue" => ue,
          "packages" => packages,
          "deployment_platforms" => deployment_platforms,
        }
        add_declaration(name, :wwise, spec, revision: sdk.strip, materialization: materialization)
      end

      # Declare a Homebrew formula/cask.
      #
      # The declaration rides the resolver -> lockfile -> install pipeline —
      # the one install path, on the host (`dev deps install`) and in the
      # container image (bin/docker-install-build-deps.sh runs the same
      # command from the lock). BrewIntegration skips already-installed
      # formulae, so the install is idempotent.
      #
      # The arguments are read by BrewAsk: `tap:` is the coordinate,
      # `cask:` routes to the :cask integration (a separate universe —
      # Homebrew publishes no versions or bottle digests for casks), and
      # the requirement over the family's real versions is the positional
      # (`brew "llvm", "~18"`), `version:` (`"18"`, the family suffix) or
      # the spec's own `@` (`brew "llvm@18"`) — one of them.
      #
      # @param name [String, Symbol] formula spec (`llvm`, `llvm@18`) or cask name
      # @param requirement [String, nil] a requirement over the family's versions
      # @param opts [Hash] options (tap:, version:, cask:)
      # @return [void]
      # @raise [EmptyNameError] if the name is empty
      # @raise [BrewAsk::TwoRequirementsError] if the requirement is said twice
      sig { params(name: T.any(String, Symbol), requirement: T.nilable(String), opts: T.untyped).void }
      def brew(name, requirement = nil, **opts)
        raise EmptyNameError, "brew dependency name cannot be empty" if name.to_s.empty?

        ask = BrewAsk.parse(name.to_s, requirement, opts)
        @declarations << ScopedDeclaration.new(
          declaration: ask.declaration,
          scope: Scope.new(group: @group, environment: @environment),
        )
      end

      # Declare a Ruby: a brew row by another verb, minted as a :ruby
      # declaration the Resolver ranges over a tap's `ruby@X.Y.Z` family
      # with rubygems ordering (GemScheme), locked to one exact patch, and
      # installed through brew as a keg-only bottle that dev activates in
      # the project shadowenv. The locked version is also the generated
      # Gemfile's `ruby` directive. In this group: a tool like the formatter
      # it serves, so a target consuming the group gets the Ruby the group's
      # gems install under.
      #
      # `"4.0.5"` pins that patch; `"~4.0"` takes the highest 4.0.x the tap
      # has at `dev deps update` (a patch upgrade is a re-lock); a bare minor
      # `"4.0"` means any patch of it, as `python "3.12"` does. `tap:` names
      # the tap publishing the family, as it does on a brew row, and is
      # required: homebrew/core publishes no `ruby@X.Y.Z` family, and dev
      # guesses no tap. The tap is registered for the install, so no `tap`
      # line is needed.
      #
      # @param version [String, Symbol] a requirement, exact or ranged
      # @param tap [String, Symbol, nil] "owner/repo"
      # @return [void]
      # @raise [Requirement::ParseError] if the argument is not a requirement
      # @raise [NoRubyTapError] if the line names no tap
      sig { params(version: T.any(String, Symbol), tap: T.nilable(T.any(String, Symbol))).void }
      def ruby(version, tap: nil)
        if tap.nil?
          raise NoRubyTapError,
            "`ruby #{version.to_s.inspect}` names no tap: the ruby@X.Y.Z family is a tap's, so write " \
              "`ruby #{version.to_s.inspect}, tap: \"owner/repo\"`"
        end

        requirement = ruby_requirement(version.to_s.strip)
        coordinate = TapName.new(name: tap.to_s)
        @declarations << ScopedDeclaration.new(
          declaration: Declaration.new(name: "ruby", integration: :ruby, requirement: requirement, coordinate:),
          scope: Scope.new(group: @group, environment: @environment),
        )
      end

      # Declare a Python: a :python declaration ranging over homebrew/core's
      # `python@<minor>` family — the minor is a formula family suffix,
      # `"3.12"` meaning `~3.12` exactly as `brew "llvm", version: "18"`
      # means `~18` — locked and installed through brew like any formula;
      # dev builds the project's venv on the locked keg in the store (one
      # per side of the build container, linked as `.venv` on the host and
      # `.venv-container` inside), and this group's pip pins install into
      # it. In this group.
      #
      # @param version [String, Symbol] Python minor version (e.g. "3.12")
      # @return [void]
      # @raise [FormulaSpec::InvalidSpecError] if the minor is not dotted digits
      sig { params(version: T.any(String, Symbol)).void }
      def python(version)
        spec = FormulaSpec.parse("python@#{version.to_s.strip}")
        @declarations << ScopedDeclaration.new(
          declaration: Declaration.new(name: spec.name, integration: :python, requirement: spec.requirement),
          scope: Scope.new(group: @group, environment: @environment),
        )
      end

      # Refuse `apt` here: packages are image content, not pins.
      #
      # @param names [Array<String>] what the author tried to declare
      # @raise [AptOutsideImageError] always
      sig { params(names: String).void }
      def apt(*names)
        raise AptOutsideImageError,
          "`apt #{names.map(&:inspect).join(", ")}` outside an image block — a distro package cannot be " \
            "locked; the image its packages produce can. Declare it inside `image \"<name>\", from: <floor> do … end`."
      end

      # Scope member declarations to an environment ("ci" / "dev"). The env
      # name is a first-class declaration field, landing in the lockfile's
      # env section so `dev deps install` filters it to the matching
      # environment — never smuggled through the declaration's options.
      #
      # @param name [String, Symbol] environment name
      # @return [void]
      sig { params(name: T.any(String, Symbol), block: T.nilable(T.proc.bind(EnvDSL).void)).void }
      def env(name, &block)
        env_name = name.to_s
        env_dsl = EnvDSL.new(group: @group, environment: @environment, env: env_name)
        env_dsl.instance_eval(&block) if block
        @declarations.concat(env_dsl.declarations)
      end

      # Dispatch dynamically registered integration methods (e.g. wow_curseforge).
      # Falls back to super for unknown methods.
      #
      # @param method_name [Symbol] called method name
      # @param args [Array] positional arguments (first is the dependency name)
      # @param kwargs [Hash] keyword arguments passed to custom()
      # @return [Object]
      sig { params(method_name: Symbol, args: T.untyped, kwargs: T.untyped, block: T.untyped).returns(T.untyped) }
      def method_missing(method_name, *args, **kwargs, &block)
        if @registered_methods.include?(method_name.to_sym)
          T.unsafe(self).custom(*args, integration: method_name, **kwargs)
        else
          super
        end
      end

      # @param method_name [Symbol] queried method name
      # @param include_private [Boolean]
      # @return [Boolean]
      sig { params(method_name: T.any(Symbol, String), include_private: T::Boolean).returns(T::Boolean) }
      def respond_to_missing?(method_name, include_private = false)
        @registered_methods.include?(method_name.to_sym) || super
      end

      private

      # The requirement a `ruby` argument means: a bare minor ("4.0") is any
      # patch of it (`~4.0`); anything else — an exact patch, an explicit
      # requirement — is taken as written.
      #
      # @param version [String] the argument, stripped
      # @return [Requirement]
      # @raise [Requirement::ParseError] if the argument is not a requirement
      sig { params(version: String).returns(Requirement) }
      def ruby_requirement(version)
        Requirement.parse(version.match?(/\A\d+\.\d+\z/) ? "#{Requirement::TILDE}#{version}" : version)
      end

      # Refuse a commit pin that is not spelled canonically. A nil revision
      # is no pin at all and passes; the verbs decide separately whether
      # one was required.
      #
      # @param verb [String] the DSL verb ("cmake", "gh")
      # @param name [String] the declaration name
      # @param option [Symbol] the option carrying the pin (:commit, :sha)
      # @param revision [String, nil] the pin as written
      # @return [void]
      # @raise [InvalidRevisionError] if the revision is not a full 40-char SHA
      sig { params(verb: String, name: String, option: Symbol, revision: T.nilable(String)).void }
      def validate_full_sha!(verb, name, option, revision)
        return if revision.nil? || revision.match?(FULL_SHA)

        raise InvalidRevisionError,
          "#{verb} #{name} pins #{option}: #{revision.inspect} — a commit is a full 40-char SHA " \
            "(tags select with tag:)"
      end

      # The one requirement a verb was given, out of its two spellings: the
      # positional in dev's language, or the keyword that is the verb's
      # sugar for it (`tag:` an Exact, ficsit's `version:` the positional
      # under SMR's name).
      #
      # @param verb [String] the DSL verb, for the message
      # @param name [String] the declaration name
      # @param positional [String, nil] the positional expression
      # @param keyword [String] the sugar keyword's name, for the message
      # @param sugar [Requirement, nil] what the keyword meant, when given
      # @return [Requirement] Any when neither was given
      # @raise [TwoRequirementsError] if both were given
      # @raise [Requirement::ParseError] if the positional does not parse
      sig do
        params(
          verb: String,
          name: String,
          positional: T.nilable(String),
          keyword: String,
          sugar: T.nilable(Requirement),
        ).returns(Requirement)
      end
      def one_requirement(verb, name, positional, keyword, sugar)
        if positional && sugar
          raise TwoRequirementsError,
            "#{verb} #{name.inspect}: the requirement is given both as #{positional.inspect} and as #{keyword} — say it once"
        end

        sugar || Requirement.parse(positional)
      end

      # The one depot a steam row locks, as the pin's `targets:` block: the
      # target `targets:` names, or the dependency on the default platform.
      # No facts beside the name — Steam publishes no per-build hash, so
      # integrity is SteamCMD's `validate` at install.
      #
      # @param name [String] the dependency name
      # @param targets [Array<String, Symbol>, String, Symbol, nil] the `targets:` argument as written
      # @return [Hash{String => Object}] the materialization
      # @raise [TargetNotOfDependencyError] if the target is not the dependency's
      # @raise [SeveralDepotTargetsError] if more than one target is named
      sig do
        params(
          name: String,
          targets: T.nilable(T.any(String, Symbol, T::Array[T.any(String, Symbol)])),
        ).returns(T::Hash[String, T.untyped])
      end
      def depot_materialization(name, targets)
        named = parse_targets("steam", name, targets).uniq
        if named.size > 1
          raise SeveralDepotTargetsError,
            "steam #{name.inspect}: targets: names #{named.join(", ")} — a steam pin is one depot, so name one target"
        end

        target = named.first || DependencyTarget.new(dependency: name, platform: STEAM_DEFAULT_PLATFORM)
        { Dependency::TARGETS => { target.name => {} } }
      end

      # The targets a row's `targets:` names, each read against the row's
      # dependency: a lone name is a one-element list, nothing is none
      # (every published target).
      #
      # @param verb [String] the DSL verb, for the message
      # @param name [String] the dependency name the targets are of
      # @param targets [Array<String, Symbol>, String, Symbol, nil] the argument as written
      # @return [Array<DependencyTarget>]
      # @raise [TargetNotOfDependencyError] if a name is not a target of the dependency
      sig { params(verb: String, name: String, targets: T.untyped).returns(T::Array[DependencyTarget]) }
      def parse_targets(verb, name, targets)
        Array(targets).map do |written|
          DependencyTarget.parse(written.to_s, dependency: name)
        rescue DependencyTarget::NotOfDependencyError
          raise TargetNotOfDependencyError,
            "#{verb} #{name.inspect}: targets: names #{written.to_s.inspect}, which is not a target of #{name} — " \
              "a target of #{name} is #{name}, or #{name}-<role>[-<platform>] (#{name}-server-linux64)"
        end
      end

      # Create a ScopedDeclaration and store it.
      #
      # targets: and carries: are peeled off the spec into the row's axes —
      # which of the package's published targets the pin locks, and what
      # of the package's tree this project carries into its own. Neither
      # reaches the declaration, which describes what the dep is, not which
      # of its variants this project wants nor whose process it runs. What
      # remains of the spec is the declaration's options, in the
      # integration's vocabulary.
      #
      # @param name [String, Symbol] dependency name
      # @param integration [Symbol] integration type
      # @param spec [Hash] the verb's remaining options (symbol keys → stringified)
      # @param requirement [Requirement] what is asked of the package's versions
      # @param coordinate [Coordinate, nil] where the universe lives, for the Declaration
      # @param revision [String, nil] addressable revision for the Declaration
      # @param materialization [Hash{String => Object}] install instructions
      # @return [void]
      # @raise [EmptyNameError] if the name is empty
      # @raise [TargetNotOfDependencyError] if a targets: entry is not the dependency's
      # @raise [UnknownCarryError] if a carries: entry is not something a row can carry
      sig do
        params(
          name: T.any(String, Symbol),
          integration: Symbol,
          spec: T::Hash[Symbol, T.untyped],
          requirement: Requirement,
          coordinate: T.nilable(Coordinate),
          revision: T.nilable(String),
          materialization: T::Hash[String, T.untyped],
        ).void
      end
      def add_declaration(name, integration, spec, requirement: Requirement::Any.new, coordinate: nil, revision: nil,
        materialization: {})
        name_str = name.to_s
        raise EmptyNameError, "dependency name cannot be empty" if name_str.empty?

        targets = parse_targets(integration.to_s, name_str, spec.delete(:targets)).uniq
        carries = parse_carries(integration.to_s, name_str, spec.delete(:carries)).uniq
        spec = expand_github(name_str, spec) if spec.key?(:github)
        options = stringify_keys(spec)

        @declarations << ScopedDeclaration.new(
          declaration: Declaration.new(name: name_str, integration:, requirement:, options:, coordinate:, revision:),
          scope: Scope.new(group: @group, environment: @environment),
          targets:,
          materialization: materialization,
          carries:,
        )
      end

      # What a row's `carries:` names, each a Carry: a lone symbol is a
      # one-element list, nothing is none (the package is consumed, its
      # process not run here).
      #
      # @param verb [String] the DSL verb, for the message
      # @param name [String] the dependency name the carries are of
      # @param carries [Array<String, Symbol>, String, Symbol, nil] the argument as written
      # @return [Array<Carry>]
      # @raise [UnknownCarryError] if a name is not something a row can carry
      sig { params(verb: String, name: String, carries: T.untyped).returns(T::Array[Carry]) }
      def parse_carries(verb, name, carries)
        Array(carries).map do |written|
          Carry.deserialize(written.to_s)
        rescue KeyError
          raise UnknownCarryError,
            "#{verb} #{name.inspect}: carries: names #{written.to_s.inspect}, which a row cannot carry — " \
              "a row carries #{Carry.values.map { |carry| ":#{carry.serialize}" }.join(", ")}"
        end
      end

      # Expand github: shorthand to a full repo: URL.
      #
      # "org/repo" → "https://github.com/org/repo"
      # "org"      → "https://github.com/org/<dep_name>"
      #
      # @param name [String] dependency name (used as repo name for org-only shorthand)
      # @param spec [Hash] spec hash; github: key is consumed and replaced with repo:
      # @return [Hash] spec with github: replaced by repo:
      sig { params(name: String, spec: T::Hash[Symbol, T.untyped]).returns(T::Hash[Symbol, T.untyped]) }
      def expand_github(name, spec)
        github = spec.delete(:github)
        return spec unless github

        repo_url = if github.include?("/")
          "https://github.com/#{github}"
        else
          "https://github.com/#{github}/#{name}"
        end
        spec.merge(repo: repo_url)
      end

      # @param hash [Hash] symbol-keyed options
      # @return [Hash] the same options with string keys
      sig { params(hash: T::Hash[T.untyped, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def stringify_keys(hash)
        hash.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
      end
    end
  end
end
