# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/environment"

transform!(RSpock::AST::Transformation)
class Dev::Deps::EnvironmentTest < Minitest::Test
  Environment = Dev::Deps::Environment

  test "a host environment is one of the OSes dev runs on as a host; anything else is refused" do
    Expect
    Environment::Host.new(os: :darwin).os == :darwin
    Environment::Host.new(os: :linux).to_s == "host :linux"
    assert_raises(Environment::UnknownHostError) { Environment::Host.new(os: :windows) }.message.include?(":darwin, :linux")
  end

  test "an image environment is the block's name" do
    Expect
    Environment::Image.new(name: "app-linux").name == "app-linux"
    Environment::Image.new(name: "app-linux").to_s == 'image "app-linux"'
  end

  test "value equality: the same environment named twice is one, across kinds never" do
    Expect
    Environment::Host.new(os: :darwin) == Environment::Host.new(os: :darwin)
    Environment::Image.new(name: "a") == Environment::Image.new(name: "a")
    Environment::Image.new(name: "a") != Environment::Image.new(name: "b")
    Set[Environment::Host.new(os: :darwin), Environment::Host.new(os: :darwin)].size == 1
  end

  test "current: the image this machine was provisioned from when it has one, else the host of its OS (dev#879)" do
    Expect
    Environment.current(image: "app-linux", host_os: "linux") == Environment::Image.new(name: "app-linux")
    Environment.current(image: nil, host_os: "darwin") == Environment::Host.new(os: :darwin)
    Environment.current(image: nil, host_os: "linux") == Environment::Host.new(os: :linux)
  end
end
