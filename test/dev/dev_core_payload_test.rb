# typed: false
# frozen_string_literal: true

require "test_helper"
require "pathname"
require "yaml"
require "dev/container_dev_provisioner"
require "dev/container_user_aligner"

transform!(RSpock::AST::Transformation)
# The dev-core archive is what the formula installs; a file dev reads at
# run time that the archive's `files:` selection leaves out is a crash on
# every installed dev and on no checkout.
class Dev::DevCorePayloadTest < Minitest::Test
  ROOT = Pathname(DEV_ROOT)

  # The archive's selection, each entry anchored at the checkout root.
  SELECTION = YAML.safe_load_file(ROOT / "dev.yml")
    .dig("targets", "dev-core", "packager", "archive", "files")
    .map { |entry| entry.delete_prefix("/") }

  RUNTIME_SCRIPTS = {
    "ContainerDevProvisioner" => Dev::ContainerDevProvisioner::SCRIPT,
    "ContainerUserAligner" => Dev::ContainerUserAligner::SCRIPT,
  }.freeze

  test "#{reader} reads a script the dev-core archive ships" do
    Given "the script's path inside the checkout"
    relative = script.relative_path_from(ROOT).to_s

    Expect "it exists, and an archive entry is the file itself or a directory above it"
    script.file?
    SELECTION.any? { |entry| relative == entry || relative.start_with?("#{entry}/") }

    Where
    reader                    | script
    "ContainerDevProvisioner" | RUNTIME_SCRIPTS.fetch("ContainerDevProvisioner")
    "ContainerUserAligner"    | RUNTIME_SCRIPTS.fetch("ContainerUserAligner")
  end
end
