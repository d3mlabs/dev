# typed: strict
# frozen_string_literal: true

require_relative "../actions_job_context"
require_relative "dispatch_workflow"

module Dev
  module Plan
    # The facts a driver has about the job it runs in, when it runs in
    # one: the sender of the event that ticked it — the login the relay's
    # job exports under the requester's variable (plans#121's ticks; a
    # hosted driver's token is the App's and cannot ask GitHub who it is)
    # — this run's URL, which its dispatches carry as their `driver_run`,
    # and the id it was dispatched under, by which a parent's board finds
    # its record (dev#1155). Read once from the environment the stub's
    # verb step sets, or the parent's local executor. A laptop driver an
    # operator started has none: there is no sender and no run, and it
    # mints its own id. The sender is one fallback of a dispatch's
    # requester (dev#1298; `Reach#requester_of`), after the node's and its
    # plan's human assignees and before the driver: a job without one
    # attributes its passes to them.
    class DriverJob < T::Struct
      extend T::Sig

      # The login that sent the event ticking this driver; nil for a
      # laptop driver, and for a job whose relay exports none.
      const :sender, T.nilable(String)
      # This run's URL; nil outside a job.
      const :run_url, T.nilable(String)
      # The dispatch id this driver was started under; nil when nobody dispatched it.
      const :dispatch_id, T.nilable(String)

      class << self
        extend T::Sig

        # The job as the stub set it up; outside a job, the laptop driver.
        #
        # @param env [Hash{String => String, nil}]
        # @return [DriverJob]
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(DriverJob) }
        def from_environment(env = ENV.to_h)
          new(
            sender: present(env[DispatchWorkflow::REQUESTER_ENV]),
            run_url: Dev::ActionsJobContext.run_url(env.compact),
            dispatch_id: present(env[DispatchWorkflow::DISPATCH_ID_ENV]),
          )
        end

        private

        # @param value [String, nil] a variable as set
        # @return [String, nil] its text, nil when unset or blank
        sig { params(value: T.nilable(String)).returns(T.nilable(String)) }
        def present(value)
          text = value&.strip
          text.nil? || text.empty? ? nil : text
        end
      end

      # @return [Boolean] whether the driver runs in a job
      sig { returns(T::Boolean) }
      def hosted?
        !run_url.nil?
      end
    end
  end
end
