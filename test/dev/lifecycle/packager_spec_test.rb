# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::PackagerSpecTest < Minitest::Test
  SPEC = Dev::Lifecycle::PackagerSpec
  FORM = Dev::Lifecycle::Archive::Form
  FILES = Dev::Lifecycle::FileSelection
  KIND = Dev::Lifecycle::ArtifactKind

  test "each declaration renders as dev.yml spells it and is a value: #{rendered}" do
    Expect
    spec.to_s == rendered
    spec == same
    spec.hash == same.hash
    spec != SPEC::Script.new(command: "other")

    Where
    spec                                                                           | same                                                                           | rendered
    SPEC::Archive.new                                                              | SPEC::Archive.new(form: FORM::Zip.new, files: FILES.all)                       | "archive"
    SPEC::Archive.new(form: FORM::Tar.new(split: Dev::Lifecycle::ByteSize.parse("2GiB"))) | SPEC::Archive.new(form: FORM::Tar.new(split: Dev::Lifecycle::ByteSize.parse("2GiB"))) | "archive (tar, split 2GiB)"
    SPEC::Archive.new(vendor: true)                                                | SPEC::Archive.new(form: FORM::Zip.new, vendor: true)                           | "archive, vendored"
    SPEC::Archive.new(form: FORM::Tar.new, vendor: true)                           | SPEC::Archive.new(form: FORM::Tar.new, vendor: true)                           | "archive (tar), vendored"
    SPEC::Archive.new(files: FILES.parse(["bin", "lib"]))                          | SPEC::Archive.new(files: FILES.parse(["bin", "lib"]))                          | "archive, files: bin lib"
    SPEC::Archive.new(form: FORM::Tar.new, files: FILES.parse(["exe"]), vendor: true) | SPEC::Archive.new(form: FORM::Tar.new, files: FILES.parse(["exe"]), vendor: true) | "archive (tar), files: exe, vendored"
    SPEC::AsIs.new                                                                 | SPEC::AsIs.new                                                                 | "as-is"
    SPEC::AsIs.new(kind: KIND::Gem)                                                | SPEC::AsIs.new(kind: KIND::Gem)                                                | "as-is (gem)"
    SPEC::None.new                                                                 | SPEC::None.new                                                                 | "none"
    SPEC::Rubygem.new(name: "rspock")                                              | SPEC::Rubygem.new(name: "rspock")                                              | "rubygem (rspock)"
    SPEC::Rubygem.new(name: "rspock", root: "gems/rspock")                         | SPEC::Rubygem.new(name: "rspock", root: "gems/rspock")                         | "rubygem (rspock at gems/rspock)"
    SPEC::Rubygem.new(name: "rspock", files: FILES.parse(["lib", "LICENSE"]))      | SPEC::Rubygem.new(name: "rspock", files: FILES.parse(["lib", "LICENSE"]))      | "rubygem (rspock), files: lib LICENSE"
    SPEC::Script.new(command: "./bin/package")                                     | SPEC::Script.new(command: "./bin/package")                                     | "./bin/package"
  end

  test "what a declaration produces is known at load for dev's own packagers and a declared as-is kind, unknown for a script or a bare as-is (dev#552): #{spec}" do
    Expect
    spec.produces == kind

    Where
    spec                                   | kind
    SPEC::Archive.new                      | KIND::Archive
    SPEC::Archive.new(form: FORM::Tar.new) | KIND::Archive
    SPEC::Rubygem.new(name: "rspock") | KIND::Gem
    SPEC::AsIs.new(kind: KIND::Gem)        | KIND::Gem
    SPEC::AsIs.new(kind: KIND::Image)      | KIND::Image
    SPEC::AsIs.new                         | nil
    SPEC::Script.new(command: "./bin/p")   | nil
    SPEC::None.new                         | nil
  end

  test "an artifact kind renders as dev.yml spells it, with the extension a publisher's refusal names" do
    Expect
    KIND::Archive.serialize == "archive"
    KIND::Gem.serialize == "gem"
    KIND::Image.serialize == "image"
    KIND::Gem.to_s == "gem (.gem)"
    KIND::Archive.to_s == "archive (.zip or .tar)"
    KIND::Image.to_s == "image (a `docker save` tarball)"
    KIND::Gem.with_article == "a gem"
    KIND::Archive.with_article == "an archive"
    KIND::Archive.built_in_packager == "archive"
    KIND::Gem.built_in_packager == "rubygem"
    KIND::Image.built_in_packager.nil?
  end

  test "vendoring and the files: selection are part of an archive declaration's identity" do
    Expect
    SPEC::Archive.new(vendor: true) != SPEC::Archive.new
    SPEC::Archive.new(vendor: true).hash != SPEC::Archive.new.hash
    SPEC::Archive.new(files: FILES.parse(["bin"])) != SPEC::Archive.new
    SPEC::Archive.new(files: FILES.parse(["bin"])) != SPEC::Archive.new(files: FILES.parse(["lib"]))
  end

  test "the built-in names are the four a packager: line may carry" do
    Expect
    SPEC::BUILTIN_NAMES == ["archive", "as-is", "none", "rubygem"]
  end

  test "a builder declaration renders as its line and is a value" do
    Expect
    Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build").to_s == "./bin/build"
    Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build") == Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build")
    Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build").hash == Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build").hash
    Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build") != Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/other")
  end
end
