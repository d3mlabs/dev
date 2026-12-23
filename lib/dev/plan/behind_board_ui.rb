# typed: strict
# frozen_string_literal: true

require "stringio"
require_relative "../ui"
require_relative "board_session"

module Dev
  module Plan
    # The Ui a driver's passes speak through while a board owns the
    # terminal (dev#1155): nothing reaches the screen the board draws on
    # — a frame title or an echoed line there would land inside the
    # board — while the sitting is on; before and after it, every word
    # goes to the terminal's Ui as it would without a board. The passes'
    # output is not lost meanwhile: the executor writes it to each
    # pass's log, which the board's log view follows.
    class BehindBoardUi
      extend T::Sig
      include Dev::Ui

      # @param session [BoardSession] whose end gives the terminal back
      # @param terminal [Dev::Ui] the terminal's Ui, spoken through once it does
      sig { params(session: BoardSession, terminal: Dev::Ui).void }
      def initialize(session:, terminal:)
        @session = session
        @terminal = terminal
        @silent = T.let(Dev::NoUi.new(out: File.open(File::NULL, "w")), Dev::Ui)
      end

      sig { override.params(command: String).void }
      def print_header(command)
        target.print_header(command)
      end

      sig { override.params(destination: String, workspace: String).void }
      def print_remote_crossing(destination:, workspace:)
        target.print_remote_crossing(destination:, workspace:)
      end

      sig { override.params(question: String).returns(T.nilable(String)) }
      def ask_secret(question)
        target.ask_secret(question)
      end

      sig { override.type_parameters(:T).params(title: String, block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
      def frame(title, &block)
        target.frame(title, &block)
      end

      sig { override.type_parameters(:T).params(name: String, block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
      def spin(name, &block)
        target.spin(name, &block)
      end

      sig { override.type_parameters(:T).params(name: String, block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
      def step(name, &block)
        target.step(name, &block)
      end

      sig { override.params(question: String, default: T::Boolean).returns(T.nilable(T::Boolean)) }
      def confirm(question, default: false)
        target.confirm(question, default:)
      end

      sig { override.params(question: String, options: T::Array[String]).returns(T.nilable(String)) }
      def choose(question, options)
        target.choose(question, options)
      end

      sig { override.params(text: String).void }
      def note(text)
        target.note(text)
      end

      sig { override.params(text: String).void }
      def echo(text)
        target.echo(text)
      end

      sig { override.returns(T.nilable(Integer)) }
      def width
        target.width
      end

      private

      # @return [Dev::Ui] the silent one while the board has the terminal, else the terminal's
      sig { returns(Dev::Ui) }
      def target
        @session.sitting? ? @silent : @terminal
      end
    end
  end
end
