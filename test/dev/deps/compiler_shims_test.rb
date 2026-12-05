# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/compiler_shims"
require "dev/deps/local_store"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::CompilerShimsTest < Minitest::Test
  # The PATH a build would see without the shims.
  PATH = "/usr/bin:/bin"

  test "env puts a shims directory first on PATH where gcc, cc, g++, c++ and cpp are the Linuxbrew GCC keg's versioned binaries" do
    Given "a Linuxbrew prefix with one GCC keg, whose binaries carry the major as suffix"
    tmpdir = Dir.mktmpdir("compiler-shims-test-")
    prefix = Pathname(tmpdir) / "linuxbrew"
    keg = write_gcc_keg(prefix, "16.2.0")
    shims = build_shims(prefix, tmpdir, os: "linux")

    When "asking for a native build's env"
    env = shims.env(path: PATH)

    Then "PATH starts with the store's shims directory for the keg, and every shim links to the keg's binary"
    dir = Pathname(tmpdir) / "data" / "shims" / "gcc" / "16.2.0"
    env == { "PATH" => "#{dir}:#{PATH}" }
    File.readlink(dir / "gcc") == (keg / "bin" / "gcc-16").to_s
    File.readlink(dir / "cc") == (keg / "bin" / "gcc-16").to_s
    File.readlink(dir / "g++") == (keg / "bin" / "g++-16").to_s
    File.readlink(dir / "c++") == (keg / "bin" / "g++-16").to_s
    File.readlink(dir / "cpp") == (keg / "bin" / "cpp-16").to_s

    Cleanup
    FileUtils.rm_rf(tmpdir)
  end

  test "env shims the newest GCC keg when brew has several, and relinks an existing directory rather than failing on it" do
    Given "two GCC kegs and a shims directory a previous build left for the newer one"
    tmpdir = Dir.mktmpdir("compiler-shims-test-")
    prefix = Pathname(tmpdir) / "linuxbrew"
    write_gcc_keg(prefix, "15.1.0")
    newer = write_gcc_keg(prefix, "16.2.0")
    shims = build_shims(prefix, tmpdir, os: "linux")
    shims.env(path: PATH)

    When "asking again"
    env = shims.env(path: PATH)

    Then "the newer keg is the one shimmed, both times"
    dir = Pathname(tmpdir) / "data" / "shims" / "gcc" / "16.2.0"
    env == { "PATH" => "#{dir}:#{PATH}" }
    File.readlink(dir / "gcc") == (newer / "bin" / "gcc-16").to_s

    Cleanup
    FileUtils.rm_rf(tmpdir)
  end

  test "env is empty when there is nothing to shim: #{reason}" do
    Given "a machine where the native build is not a Linuxbrew Ruby's against a brewed GCC"
    tmpdir = Dir.mktmpdir("compiler-shims-test-")
    prefix = Pathname(tmpdir) / "brew"
    write_gcc_keg(prefix, "16.2.0") if keg
    shims = build_shims(prefix_given ? prefix : nil, tmpdir, os: os)

    Expect "no env, and no shims directory written"
    shims.env(path: PATH) == {}
    !(Pathname(tmpdir) / "data" / "shims").exist?

    Cleanup
    FileUtils.rm_rf(tmpdir)

    Where
    reason                                   | os       | prefix_given | keg
    "a macOS brew builds with clang"         | "darwin" | true         | true
    "a Linux without brew"                   | "linux"  | false        | false
    "a Linuxbrew with no GCC keg"            | "linux"  | true         | false
  end

  test "env skips a GCC keg with no gcc-<major> binary: nothing to point a shim at" do
    Given "a GCC keg directory brew left empty"
    tmpdir = Dir.mktmpdir("compiler-shims-test-")
    prefix = Pathname(tmpdir) / "linuxbrew"
    FileUtils.mkdir_p(prefix / "Cellar" / "gcc" / "16.2.0" / "bin")
    shims = build_shims(prefix, tmpdir, os: "linux")

    Expect "no env"
    shims.env(path: PATH) == {}

    Cleanup
    FileUtils.rm_rf(tmpdir)
  end

  private

  def build_shims(prefix, tmpdir, os:)
    Dev::Deps::CompilerShims.new(
      brew_prefix: prefix,
      store: Dev::Deps::LocalStore.new(data_root: File.join(tmpdir, "data")),
      os: os,
    )
  end

  # A GCC keg as Linuxbrew lays one out: `bin/gcc-<major>` and friends,
  # no bare `gcc`. Returns the keg.
  def write_gcc_keg(prefix, version)
    keg = prefix / "Cellar" / "gcc" / version
    major = version.split(".").first
    FileUtils.mkdir_p(keg / "bin")
    %w[gcc g++ cpp].each do |binary|
      path = keg / "bin" / "#{binary}-#{major}"
      path.write("#!/bin/sh\nexit 0\n")
      path.chmod(0o755)
    end
    keg
  end
end
