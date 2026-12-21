# typed: strict
# frozen_string_literal: true

require "dev/agent/provider"
require "dev/agent/catalogue"
require "dev/agent/mcp_server"
require "dev/agent/project_policy"
require "dev/agent/model_selection"
require "dev/agent/cli_error"
require "dev/agent/client"
require "dev/agent/permission_policy"
require "dev/agent/run_result"
require "dev/agent/stream"
require "dev/agent/spawner"
require "dev/agent/session"
require "dev/agent/installation"
require "dev/agent/accessor"

module Dev
  # dev's ACP client and the policy for how agents run on its hosts, over
  # a provider read from configuration: the catalogue of well-known ACP
  # agents (share/agent-providers.yml), the deployment's `agent.provider`,
  # the checkout's `agent:` policy. See `dev agent run` (Dev::Agent::Accessor)
  # for the command surface; `dev plan build-node` drives the same object.
  module Agent
  end
end
