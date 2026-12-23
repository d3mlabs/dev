# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # What a board answers to, read off the bytes a raw terminal delivers
    # for one press (dev#1155): the arrows as CSI or SS3 sequences, Enter
    # as CR or LF, Space, Escape alone, and the letters `q` and `o`.
    # Anything else is no key.
    class Key < T::Enum
      extend T::Sig

      enums do
        Up = new("up")
        Down = new("down")
        Left = new("left")
        Right = new("right")
        Enter = new("enter")
        Space = new("space")
        Escape = new("escape")
        Quit = new("q")
        Open = new("o")
      end

      # The bytes each key arrives as. A terminal sends an arrow as
      # `ESC [ A` (normal keypad) or `ESC O A` (application keypad).
      BYTES = T.let(
        {
          "\e[A" => Up, "\eOA" => Up,
          "\e[B" => Down, "\eOB" => Down,
          "\e[C" => Right, "\eOC" => Right,
          "\e[D" => Left, "\eOD" => Left,
          "\r" => Enter, "\n" => Enter,
          " " => Space,
          "\e" => Escape,
          "q" => Quit,
          "o" => Open,
        }.freeze,
        T::Hash[String, Key],
      )

      class << self
        extend T::Sig

        # @param bytes [String] what one read of the terminal delivered
        # @return [Key, nil] the key, or nothing the board answers to
        sig { params(bytes: String).returns(T.nilable(Key)) }
        def parse(bytes)
          BYTES[bytes]
        end
      end
    end
  end
end
