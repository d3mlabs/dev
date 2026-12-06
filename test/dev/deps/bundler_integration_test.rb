# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/deps/bundler_integration"
require "dev/deps/bundler_repository"
require "dev/deps/compiler_shims"
require "dev/deps/local_store"
require "dev/deps/dependency"
require "dev/deps/shadowenv_exec"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::BundlerIntegrationTest < Minitest::Test
  # Every bundler subprocess goes through the ShadowenvExec seam — the
  # project's provisioned Ruby, dev's own gem env scrubbed — so these tests
  # assert the messages sent to it rather than the raw process spawn. The
  # compiler shims are a machine without brew's (nothing to shim) unless a
  # test injects its own, so the env asserted is the integration's alone.
  def build_integration(dir, shadowenv_exec, compiler_shims: no_shims(dir))
    Dev::Deps::BundlerIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BundlerRepository.new(project_root: dir),
      store: Dev::Deps::LocalStore.new(data_root: dir),
      project_root: dir,
      shadowenv_exec: shadowenv_exec,
      compiler_shims: compiler_shims,
    )
  end

  def no_shims(dir)
    Dev::Deps::CompilerShims.new(brew_prefix: nil, store: Dev::Deps::LocalStore.new(data_root: dir), os: "linux")
  end

  def gem_dep(name)
    Dev::Deps::Dependency.new(name: name, integration: :bundler, group: :app,
      version: "1.0.0", hash: nil, metadata: {})
  end

  def succeeded
    ["", "", exit_status(0)]
  end

  def failed(err)
    ["", err, exit_status(1)]
  end

  test "install_all runs a frozen bundle install through the project's shadowenv seam" do
    Given "a bundler integration with one locked gem and bundler present"
    dir = Dir.mktmpdir("dev-bundler-int-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    integration = build_integration(dir, shadowenv_exec)

    When "installing all dependencies"
    integration.install_all([gem_dep("ffi")])

    Then "bundle install is dispatched frozen against the generated Gemfile, caching gems in the store's bundler cache"
    _ * shadowenv_exec.capture3("bundle", "--version") >> succeeded
    1 * shadowenv_exec.capture3(
      "bundle", "install",
      env: {
        "BUNDLE_GEMFILE" => "#{dir}/Gemfile",
        "BUNDLE_FROZEN" => "true",
        "BUNDLE_GLOBAL_GEM_CACHE" => "true",
        "BUNDLE_USER_CACHE" => "#{dir}/tool-caches/bundler",
      },
    ) >> succeeded
    (Pathname(dir) / "tool-caches" / "bundler").directory?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all runs bundle install under the compiler shims' env: a Linuxbrew Ruby's native gems compile with brew's GCC" do
    Given "a bundler integration on a Linuxbrew machine with a GCC keg"
    dir = Dir.mktmpdir("dev-bundler-int-test-")
    prefix = Pathname(dir) / "linuxbrew"
    gcc = prefix / "Cellar" / "gcc" / "16.2.0" / "bin" / "gcc-16"
    FileUtils.mkdir_p(gcc.dirname)
    gcc.write("#!/bin/sh\nexit 0\n")
    gcc.chmod(0o755)
    shims = Dev::Deps::CompilerShims.new(brew_prefix: prefix, store: Dev::Deps::LocalStore.new(data_root: dir), os: "linux")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    integration = build_integration(dir, shadowenv_exec, compiler_shims: shims)

    When "installing all dependencies"
    integration.install_all([gem_dep("prism")])

    Then "bundle install sees the shims directory first on PATH, beside bundler's own env"
    _ * shadowenv_exec.capture3("bundle", "--version") >> succeeded
    1 * shadowenv_exec.capture3(
      "bundle", "install",
      env: {
        "PATH" => "#{dir}/shims/gcc/16.2.0#{File::PATH_SEPARATOR}#{ENV.fetch("PATH")}",
        "BUNDLE_GEMFILE" => "#{dir}/Gemfile",
        "BUNDLE_FROZEN" => "true",
        "BUNDLE_GLOBAL_GEM_CACHE" => "true",
        "BUNDLE_USER_CACHE" => "#{dir}/tool-caches/bundler",
      },
    ) >> succeeded

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all installs bundler through the seam when the provisioned Ruby lacks it" do
    Given "a bundler integration whose shadowenv Ruby has no bundler"
    dir = Dir.mktmpdir("dev-bundler-int-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    integration = build_integration(dir, shadowenv_exec)

    When "installing all dependencies"
    integration.install_all([gem_dep("ffi")])

    Then "bundler is installed into the provisioned Ruby, not the host one"
    _ * shadowenv_exec.capture3("bundle", "--version") >> failed("command not found")
    _ * shadowenv_exec.capture3("bundle", "install", env: anything) >> succeeded
    1 * shadowenv_exec.capture3("gem", "install", "bundler", "--no-document") >> succeeded

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all raises BundlerMissingError when bundler cannot be installed" do
    Given "a bundler integration whose bundler install fails"
    dir = Dir.mktmpdir("dev-bundler-int-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    integration = build_integration(dir, shadowenv_exec)

    When "installing all dependencies"
    error = assert_raises(Dev::Deps::BundlerIntegration::BundlerMissingError) do
      integration.install_all([gem_dep("ffi")])
    end

    Then "the error surfaces the gem install failure"
    _ * shadowenv_exec.capture3("bundle", "--version") >> failed("command not found")
    _ * shadowenv_exec.capture3("gem", "install", "bundler", "--no-document") >> failed("no network")
    error.message.include?("no network")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all is a no-op when there are no gems" do
    Given "a bundler integration and no gems"
    dir = Dir.mktmpdir("dev-bundler-int-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    integration = build_integration(dir, shadowenv_exec)

    When "installing an empty dependency set"
    integration.install_all([])

    Then "no bundler command is run"
    0 * shadowenv_exec.capture3(any_parameters)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all raises InstallError when bundle install fails" do
    Given "a bundler integration whose install fails"
    dir = Dir.mktmpdir("dev-bundler-int-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    integration = build_integration(dir, shadowenv_exec)

    When "installing all dependencies"
    error = assert_raises(Dev::Deps::BundlerIntegration::InstallError) do
      integration.install_all([gem_dep("ffi")])
    end

    Then "the error surfaces the bundler failure"
    _ * shadowenv_exec.capture3("bundle", "--version") >> succeeded
    _ * shadowenv_exec.capture3("bundle", "install", env: anything) >> failed("frozen mismatch")
    error.message.include?("bundle install failed")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "builds its own seam on the project root when none is injected" do
    Given "a project root, and the seam the constructor will answer with"
    dir = Dir.mktmpdir("dev-bundler-int-test-")
    seam = Dev::Deps::ShadowenvExec.new(project_root: dir)

    When "constructing the way the registry does, with only a project root, and installing all dependencies"
    integration = Dev::Deps::BundlerIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BundlerRepository.new(project_root: dir),
      store: Dev::Deps::LocalStore.new(data_root: dir),
      project_root: dir,
    )
    integration.install_all([gem_dep("ffi")])

    Then "the default seam is a ShadowenvExec over the project root, and bundle install goes through it"
    1 * Dev::Deps::ShadowenvExec.new(project_root: dir) >> seam
    _ * seam.capture3("bundle", "--version") >> succeeded
    1 * seam.capture3("bundle", "install", env: anything) >> succeeded

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
