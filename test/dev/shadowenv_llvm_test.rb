# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/shadowenv_llvm"
require "fileutils"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class ShadowenvLlvmTest < Minitest::Test
  # --- provisioned? ---

  test "provisioned? returns true when lisp file matches prefix" do
    Given "a project root with matching 520_llvm.lisp"
    llvm_prefix = "/opt/homebrew/opt/llvm"
    tmpdir = Dir.mktmpdir("shadowenv-llvm-test-")
    shadowenv_d = File.join(tmpdir, ".shadowenv.d")
    FileUtils.mkdir_p(shadowenv_d)
    File.write(
      File.join(shadowenv_d, "520_llvm.lisp"),
      Dev::ShadowenvLlvm.generate_llvm_lisp(llvm_prefix)
    )

    Expect ".provisioned? returns true"
    Dev::ShadowenvLlvm.provisioned?(llvm_prefix, project_root: tmpdir) == true

    Cleanup
    FileUtils.rm_rf(tmpdir)
  end

  test "provisioned? returns false when lisp file has different prefix" do
    Given "a project root with 520_llvm.lisp for a different prefix"
    tmpdir = Dir.mktmpdir("shadowenv-llvm-test-")
    shadowenv_d = File.join(tmpdir, ".shadowenv.d")
    FileUtils.mkdir_p(shadowenv_d)
    File.write(
      File.join(shadowenv_d, "520_llvm.lisp"),
      Dev::ShadowenvLlvm.generate_llvm_lisp("/usr/local/opt/llvm")
    )

    Expect ".provisioned? returns false for different prefix"
    Dev::ShadowenvLlvm.provisioned?("/opt/homebrew/opt/llvm", project_root: tmpdir) == false

    Cleanup
    FileUtils.rm_rf(tmpdir)
  end

  test "provisioned? returns false when .shadowenv.d does not exist" do
    Given "a project root without .shadowenv.d"
    tmpdir = Dir.mktmpdir("shadowenv-llvm-test-")

    Expect ".provisioned? returns false"
    Dev::ShadowenvLlvm.provisioned?("/opt/homebrew/opt/llvm", project_root: tmpdir) == false

    Cleanup
    FileUtils.rm_rf(tmpdir)
  end

  # --- generate_llvm_lisp ---

  test "generate_llvm_lisp contains provide directive with prefix" do
    When "we generate lisp"
    result = Dev::ShadowenvLlvm.generate_llvm_lisp("/opt/homebrew/opt/llvm")

    Then "the provide directive includes the prefix"
    assert_includes result, '(provide "llvm" "/opt/homebrew/opt/llvm")'
  end

  test "generate_llvm_lisp prepends llvm bin to PATH" do
    When "we generate lisp"
    result = Dev::ShadowenvLlvm.generate_llvm_lisp("/opt/homebrew/opt/llvm")

    Then "PATH includes llvm bin"
    assert_includes result, '(env/prepend-to-pathlist "PATH" "/opt/homebrew/opt/llvm/bin")'
  end

  test "generate_llvm_lisp sets CC" do
    When "we generate lisp"
    result = Dev::ShadowenvLlvm.generate_llvm_lisp("/opt/homebrew/opt/llvm")

    Then "CC is set to clang"
    assert_includes result, '(env/set "CC" "/opt/homebrew/opt/llvm/bin/clang")'
  end

  test "generate_llvm_lisp sets CXX" do
    When "we generate lisp"
    result = Dev::ShadowenvLlvm.generate_llvm_lisp("/opt/homebrew/opt/llvm")

    Then "CXX is set to clang++"
    assert_includes result, '(env/set "CXX" "/opt/homebrew/opt/llvm/bin/clang++")'
  end

  test "generate_llvm_lisp sets LDFLAGS with rpath" do
    When "we generate lisp"
    result = Dev::ShadowenvLlvm.generate_llvm_lisp("/opt/homebrew/opt/llvm")

    Then "LDFLAGS includes the c++ lib path"
    assert_includes result, '(env/set "LDFLAGS" "-L/opt/homebrew/opt/llvm/lib/c++ -Wl,-rpath,/opt/homebrew/opt/llvm/lib/c++")'
  end

  # --- setup! ---

  test "setup! writes lisp file and returns true" do
    Given "a project root and a valid LLVM prefix"
    tmpdir = Dir.mktmpdir("shadowenv-llvm-setup-")
    llvm_prefix = "/opt/homebrew/opt/llvm"

    When "we call setup!"
    result = Dev::ShadowenvLlvm.setup!(project_root: tmpdir, llvm_prefix: llvm_prefix)

    Then "it returns true and writes the lisp file"
    _ * Dev::ShadowenvLlvm.method(:system) >> true
    result == true
    lisp_path = File.join(tmpdir, ".shadowenv.d", "520_llvm.lisp")
    assert File.exist?(lisp_path), "Expected lisp file at #{lisp_path}"
    content = File.read(lisp_path)
    assert_includes content, '(provide "llvm"'

    Cleanup
    FileUtils.rm_rf(tmpdir)
  end

  test "setup! returns false when no prefix is available, and says nothing on the process's streams: the answer is the caller's to report (dev#828)" do
    Given "a project root and no LLVM prefix"
    tmpdir = Dir.mktmpdir("shadowenv-llvm-none-")

    When "we call setup! without a prefix"
    result = nil
    out, err = capture_io { result = Dev::ShadowenvLlvm.setup!(project_root: tmpdir, llvm_prefix: nil) }

    Then "it returns false"
    _ * Dev::ShadowenvLlvm.detect_llvm_prefix >> nil
    result == false
    out.empty? && err.empty?

    Cleanup
    FileUtils.rm_rf(tmpdir)
  end

  # --- detect_llvm_prefix / brew_prefix_for ---

  test "detect_llvm_prefix returns the prefix brew reports for an installed formula" do
    Given "a fake brew printing an existing keg directory"
    tmpdir = Dir.mktmpdir("fake-brew-llvm-")
    prefix = File.join(tmpdir, "opt", "llvm@22")
    FileUtils.mkdir_p(prefix)
    write_fake_brew(tmpdir, prints: prefix)
    original_path = ENV["PATH"]
    ENV["PATH"] = "#{tmpdir}:/usr/bin:/bin"

    Expect "the printed prefix is returned"
    Dev::ShadowenvLlvm.detect_llvm_prefix == prefix

    Cleanup
    ENV["PATH"] = original_path
    FileUtils.rm_rf(tmpdir)
  end

  test "detect_llvm_prefix returns nil when no formula resolves to a real keg" do
    Given "a fake brew printing a directory that does not exist"
    tmpdir = Dir.mktmpdir("fake-brew-llvm-")
    write_fake_brew(tmpdir, prints: File.join(tmpdir, "no-such-keg"))
    original_path = ENV["PATH"]
    ENV["PATH"] = "#{tmpdir}:/usr/bin:/bin"

    Expect "no prefix is found"
    Dev::ShadowenvLlvm.detect_llvm_prefix.nil? == true

    Cleanup
    ENV["PATH"] = original_path
    FileUtils.rm_rf(tmpdir)
  end

  test "detect_llvm_prefix returns nil when brew is absent" do
    Given "a PATH without brew"
    original_path = ENV["PATH"]
    ENV["PATH"] = "/usr/bin:/bin"

    Expect "no prefix is found"
    Dev::ShadowenvLlvm.detect_llvm_prefix.nil? == true

    Cleanup
    ENV["PATH"] = original_path
  end

  # --- ci_or_linux? ---

  test "ci_or_linux? returns true when CI env is set" do
    Given "CI=true"
    original = ENV["CI"]
    ENV["CI"] = "true"

    Expect "ci_or_linux? returns true"
    Dev::ShadowenvLlvm.ci_or_linux? == true

    Cleanup
    ENV["CI"] = original
  end

  test "ci_or_linux? without CI env reflects platform" do
    Given "no CI env"
    original = ENV["CI"]
    ENV.delete("CI")

    When "we check ci_or_linux?"
    result = Dev::ShadowenvLlvm.ci_or_linux?

    Then "it returns true on Linux, false on macOS"
    result == RUBY_PLATFORM.include?("linux")

    Cleanup
    ENV["CI"] = original if original
  end

  private

  def write_fake_brew(dir, prints:)
    fake_brew = File.join(dir, "brew")
    File.write(fake_brew, "#!/bin/sh\nprintf '%s\\n' \"#{prints}\"\n")
    FileUtils.chmod(0o755, fake_brew)
  end
end
