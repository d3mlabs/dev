# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # What a board answers to, read off the bytes a raw terminal delivers
    # for one press (dev#1155): the arrows as CSI or SS3 sequences, Enter
    # as CR or LF, Space, Escape alone, and the letters: `q` and `o`, and
    # the acts dev#1226 gave the board — `h` holds, `r` resumes, `p`
    # pauses, `b` builds, `l` opens a log, `O` a PR — `f`, which wakes
    # the driver for a pass now (dev#1281), `x`, which asks it for a
    # rework of a node's 💥/❌ PR (dev#1335), and the hand-off pair
    # (plans#139, dev#1299): `a` hands a row's issue to the org's build
    # user, `u` releases its driver. Anything else is no key.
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
        Hold = new("h")
        Resume = new("r")
        Pause = new("p")
        Build = new("b")
        Log = new("l")
        OpenPullRequest = new("O")
        Refresh = new("f")
        Rework = new("x")
        Assign = new("a")
        Release = new("u")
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
          "h" => Hold,
          "r" => Resume,
          "p" => Pause,
          "b" => Build,
          "l" => Log,
          "O" => OpenPullRequest,
          "f" => Refresh,
          "x" => Rework,
          "a" => Assign,
          "u" => Release,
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
