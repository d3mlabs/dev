# typed: strict
# frozen_string_literal: true

require_relative "lifecycle/platform"
require_relative "lifecycle/config"
require_relative "lifecycle/shell"
require_relative "lifecycle/byte_size"
require_relative "lifecycle/part_list"
require_relative "lifecycle/packed_archive"
require_relative "lifecycle/builder"
require_relative "lifecycle/acceptance"
require_relative "lifecycle/packager"
require_relative "lifecycle/file_pattern"
require_relative "lifecycle/file_selection"
require_relative "lifecycle/archive"
require_relative "lifecycle/unpacker"
require_relative "lifecycle/builder_spec"
require_relative "lifecycle/launcher"
require_relative "lifecycle/launcher_spec"
require_relative "lifecycle/artifact_kind"
require_relative "lifecycle/packager_spec"
require_relative "lifecycle/target_edges"
require_relative "lifecycle/target_declaration"
require_relative "lifecycle/target_pattern"
require_relative "lifecycle/target"
require_relative "lifecycle/closure"
require_relative "lifecycle/release_targets"
require_relative "lifecycle/git_state"
require_relative "lifecycle/build_id"
require_relative "lifecycle/project_version"
require_relative "lifecycle/manifest"
require_relative "lifecycle/artifact"
require_relative "lifecycle/release_tag"
require_relative "lifecycle/shipment"
require_relative "lifecycle/script_env"
require_relative "lifecycle/script_builder"
require_relative "lifecycle/checkout_builder"
require_relative "lifecycle/script_launcher"
require_relative "lifecycle/script_packager"
require_relative "lifecycle/as_is_packager"
require_relative "lifecycle/rubygem_packager"
require_relative "lifecycle/none_packager"
require_relative "lifecycle/vendored_packager"
require_relative "lifecycle/track"
require_relative "lifecycle/receipt"
require_relative "lifecycle/series"
require_relative "lifecycle/head"
require_relative "lifecycle/head_strategy"
require_relative "lifecycle/publisher"
require_relative "lifecycle/publisher_spec"
require_relative "lifecycle/channel"
require_relative "lifecycle/script_publisher"
require_relative "lifecycle/ports"
require_relative "lifecycle/store"
require_relative "lifecycle/store_gc"
require_relative "lifecycle/deployment_state"
require_relative "lifecycle/deployment_record"
require_relative "lifecycle/deployment"
require_relative "lifecycle/gh"
require_relative "lifecycle/github_deployments"
require_relative "lifecycle/github_releases"
require_relative "lifecycle/github_heads"
require_relative "lifecycle/git"
require_relative "lifecycle/release_cut"
require_relative "lifecycle/exported_pins"
require_relative "lifecycle/peer_destination"
require_relative "lifecycle/peer"
require_relative "lifecycle/peer_layout"
require_relative "lifecycle/peer_placement"
require_relative "lifecycle/runtime"
require_relative "lifecycle/runtime_peers"
require_relative "lifecycle/release_assets"
require_relative "lifecycle/release_facts"
require_relative "lifecycle/release_upload"
require_relative "lifecycle/release_archives"
require_relative "lifecycle/snapshot_branch"
require_relative "lifecycle/snapshot"
require_relative "lifecycle/snapshot_commit"
require_relative "lifecycle/snapshot_branches"
require_relative "lifecycle/workflow_triggers"
require_relative "lifecycle/snapshot_sync"
require_relative "lifecycle/workspace"
require_relative "lifecycle/artifact_fetch"
require_relative "lifecycle/verb_invocation"
require_relative "lifecycle/workflow_marker"
require_relative "lifecycle/carried_workflow"
require_relative "lifecycle/shipped_workflow"
require_relative "lifecycle/lifecycle_workflow"
require_relative "lifecycle/workflow_run"
require_relative "lifecycle/workflow_runs"
require_relative "lifecycle/step_outputs"

module Dev
  # The build lifecycle: a project declares targets in dev.yml, dev derives
  # their builds (target × platform × config), `package` turns a build into
  # an artifact in the Store, `deploy` ships artifacts to a channel, and
  # `release` tags and attaches archives to a GitHub release.
  #
  # Four ports separate dev from the toolchain, the executable and the
  # destination: a Builder makes a build's stage, a Launcher executes it
  # (`run`), a Packager makes its archive, a Publisher ships the archives
  # a deploy selected. Ports resolves a target's and a channel's
  # declarations into them. Two more are an integration's to contribute
  # (Deps::Registry): a Runtime says where a pin materialised a game root,
  # a PeerLayout where a pin of its integration lives in one; `run` and a
  # script publisher place a build's exported peers through them
  # (PeerPlacement, RuntimePeers).
  #
  # Deploys are recorded as GitHub Deployments (GithubDeployments); a
  # release lives on the forge (GithubReleases) and is read back for
  # `deploy --release` by ReleaseArchives.
  #
  # A verb that leaves the machine is handed a Workspace — what the host
  # holds of the tree — by its transport: the Actions runner delivers one
  # through SnapshotSync, which pushes the working tree to a snapshot
  # branch, yields and deletes the branch; the build container is handed
  # the checkout itself, bind-mounted. The operator's view is
  # docs/lifecycle.md; the class map is docs/lifecycle-architecture.md.
  module Lifecycle
  end
end
