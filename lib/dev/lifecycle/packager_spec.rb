# typed: strict
# frozen_string_literal: true

require_relative "archive"
require_relative "artifact_kind"
require_relative "file_selection"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # What a target declares for its Packager port, under `packager:`: a
    # script's command line, or one of the built-ins by name: `archive`
    # (the default; `{ archive: { format: tar, split: 2GiB } }` for its tar
    # form), `as-is` (`{ as-is: { kind: gem } }` to say what the file is),
    # `none`, `rubygem` (`{ rubygem: { name: ast_transform, root: gems/x,
    # files: [lib, LICENSE] } }` for the gem's name, directory and files).
    #
    # A declaration, not the port: Ports turns it into a Packager for this
    # checkout. Sealed, so the composition matches exhaustively.
    module PackagerSpec
      extend T::Sig
      extend T::Helpers
      include Kernel
      abstract!
      sealed!

      # The names a `packager:` may carry; any other string is a script.
      BUILTIN_NAMES = T.let(["archive", "as-is", "none", "rubygem"].freeze, T::Array[String])

      # The declaration as `dev help` renders it.
      sig { abstract.returns(String) }
      def to_s; end

      # What the packager writes, when the declaration says: dev's own
      # packagers each write one kind, an `as-is` the kind it declares.
      # Nil when only running tells — a script, a bare `as-is`, `none`.
      # The channel binder matches this against Publisher#takes.
      #
      # @return [ArtifactKind, nil]
      sig { abstract.returns(T.nilable(ArtifactKind)) }
      def produces; end

      # `packager: <command>` — a shell command run at the project root with
      # the build, the stage and the archive path in its env (ScriptEnv).
      class Script < T::Struct
        extend T::Sig
        include PackagerSpec
        include Dev::ValueEquality::Derived

        const :command, String

        sig { override.returns(String) }
        def to_s
          command
        end

        # @return [nil] what a script writes is its own
        sig { override.returns(T.nilable(ArtifactKind)) }
        def produces
          nil
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [command]
        end
      end

      # `packager: archive` (or omitted) in one of dev's own forms
      # (Lifecycle::Archive::Form): the zip, or the tar — whole or split.
      # `files:` (Lifecycle::FileSelection) names which of the stage's
      # files ship; omitted, all of them. With `vendor: true`, the stage
      # is a self-contained tree (Deps::SelfContainedTree) whose gems are
      # vendored into it before it is archived, so the asset ships them and
      # install writes launchers only.
      class Archive < T::Struct
        extend T::Sig
        include PackagerSpec
        include Dev::ValueEquality::Derived

        # How `dev help` spells a vendored archive, after its form.
        VENDORED = ", vendored"

        const :form, Lifecycle::Archive::Form, factory: -> { Lifecycle::Archive::Form::Zip.new }
        const :files, Lifecycle::FileSelection, factory: -> { Lifecycle::FileSelection.all }
        const :vendor, T::Boolean, default: false

        sig { override.returns(String) }
        def to_s
          "archive#{form}#{files}#{VENDORED if vendor}"
        end

        # @return [ArtifactKind] an archive, in either form
        sig { override.returns(T.nilable(ArtifactKind)) }
        def produces
          ArtifactKind::Archive
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [form, files, vendor]
        end
      end

      # `packager: as-is` — the stage already is the archive. `kind:`
      # says what the builder leaves there, so a channel's contract is
      # checked at load; without it, only shipping tells.
      class AsIs < T::Struct
        extend T::Sig
        include PackagerSpec
        include Dev::ValueEquality::Derived

        const :kind, T.nilable(ArtifactKind), default: nil

        sig { override.returns(String) }
        def to_s
          declared = kind
          declared ? "as-is (#{declared.serialize})" : "as-is"
        end

        # @return [ArtifactKind, nil] the declared kind
        sig { override.returns(T.nilable(ArtifactKind)) }
        def produces
          kind
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [kind]
        end
      end

      # `packager: rubygem` — the target is a gem (dev#941): `gem build` in
      # `<root>/` over `<name>.gemspec`, the file `dev deps update` writes
      # and maintains. `name:` is the gem's name (default: the target's,
      # which a gem may not spell — `ast_transform`), `root:` the gem's
      # directory in the project (`.` for a single-gem repository, `gems/x`
      # for a nested one), `files:` which files of the root the gem ships
      # (Lifecycle::FileSelection, the archive packager's grammar; omitted,
      # the whole root).
      class Rubygem < T::Struct
        extend T::Sig
        include PackagerSpec
        include Dev::ValueEquality::Derived

        # The gem's directory when `root:` is omitted: the project root.
        ROOT = "."

        const :name, String
        const :root, String, default: ROOT
        const :files, Lifecycle::FileSelection, factory: -> { Lifecycle::FileSelection.all }

        sig { override.returns(String) }
        def to_s
          at = root == ROOT ? "" : " at #{root}"
          "rubygem (#{name}#{at})#{files}"
        end

        # The gemspec's path, relative to the project root (and to the stage).
        #
        # @return [String]
        sig { returns(String) }
        def gemspec
          root == ROOT ? "#{name}.gemspec" : "#{root}/#{name}.gemspec"
        end

        # @return [ArtifactKind] a gem
        sig { override.returns(T.nilable(ArtifactKind)) }
        def produces
          ArtifactKind::Gem
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [name, root, files]
        end
      end

      # `packager: none` — built, never shipped.
      class None < T::Struct
        extend T::Sig
        include PackagerSpec
        include Dev::ValueEquality::Derived

        sig { override.returns(String) }
        def to_s
          "none"
        end

        # @return [nil] nothing is written
        sig { override.returns(T.nilable(ArtifactKind)) }
        def produces
          nil
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          []
        end
      end
    end
  end
end
