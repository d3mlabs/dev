# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/dependency"
require "dev/deps/url_repository"
require "tmpdir"
require "digest"

transform!(RSpock::AST::Transformation)
class Dev::Deps::UrlRepositoryTest < Minitest::Test
  test "find downloads the URL and reports it as a digested, unversioned singleton" do
    Given "a URL, and a curl that writes nothing into the tempfile it is handed"
    repo = Dev::Deps::UrlRepository.new
    url = "https://example.com/boost-1.90.0.tar.gz"
    expected_hash = "SHA256=#{Digest::SHA256.hexdigest("")}"

    When "finding"
    package = repo.find(Dev::Deps::PackageAddress.new(integration: :url, name: "boost", coordinate: Dev::Deps::Url.new(url:)))

    Then "TOFU integrity: the downloaded bytes' SHA256 is the digest; no version exists"
    1 * Open3.capture3("curl", "-fsSL", "-o", anything, url) >> ["", "", exit_status(0)]
    package.versions.size == 1
    version = package.versions.first
    version.version == ""
    version.digest == expected_hash
    version.source == url
    version.artifacts["default"].uri == url
    version.metadata == { "url" => url }
    version.declarations == Dev::Deps::Declarations::Resolved.new([])
  end

  test "find raises DownloadError when curl fails" do
    Given "a URL repository whose curl fails"
    repo = Dev::Deps::UrlRepository.new

    When "finding a non-existent URL"
    repo.find(
      Dev::Deps::PackageAddress.new(
        integration: :url, name: "missing", coordinate: Dev::Deps::Url.new(url: "https://example.com/missing.tar.gz"),
      ),
    )

    Then
    _ * Open3.capture3("curl", "-fsSL", "-o", anything, "https://example.com/missing.tar.gz") >>
      ["", "404 Not Found", exit_status(1)]
    raises Dev::Deps::UrlRepository::DownloadError
  end

  test "find removes the download once it is digested, whether curl succeeded or failed" do
    Given "a URL repository"
    repo = Dev::Deps::UrlRepository.new
    address = ->(name) { Dev::Deps::PackageAddress.new(integration: :url, name: name, coordinate: Dev::Deps::Url.new(url: "https://example.com/#{name}.tar.gz")) }

    When "finding one URL curl fetches and one it cannot"
    repo.find(address.call("ok"))
    assert_raises(Dev::Deps::UrlRepository::DownloadError) { repo.find(address.call("missing")) }

    Then "no download is left in the temp dir"
    1 * Open3.capture3("curl", "-fsSL", "-o", anything, "https://example.com/ok.tar.gz") >> ["", "", exit_status(0)]
    1 * Open3.capture3("curl", "-fsSL", "-o", anything, "https://example.com/missing.tar.gz") >> ["", "404 Not Found", exit_status(1)]
    Dir.glob(File.join(Dir.tmpdir, "dev_deps_*")) == []
  end

  test "address_of reads the url find stamped back into the address" do
    Expect
    Dev::Deps::UrlRepository.new.address_of(Dev::Deps::Dependency.new(name: "tool", integration: :url, group: :app, version: nil, hash: nil, metadata: { "url" => "https://example.com/tool.zip" })) ==
      Dev::Deps::PackageAddress.new(integration: :url, name: "tool", coordinate: Dev::Deps::Url.new(url: "https://example.com/tool.zip"))
  end
end
