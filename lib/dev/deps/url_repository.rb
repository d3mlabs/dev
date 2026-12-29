# typed: strict
# frozen_string_literal: true

require "digest"
require "open3"
require "tempfile"
require_relative "artifact"
require_relative "declarations"
require_relative "package"
require_relative "package_address"
require_relative "package_version"
require_relative "repository"
require_relative "url"

module Dev
  module Deps
    # Reports URL-based dependencies (:url integration): the URL is the
    # entire address, and the universe is whatever the URI serves right now —
    # an observable-now singleton, the same semantics a Steam branch tip has.
    #
    # find IS the observation: the artifact is downloaded and hashed
    # (trust-on-first-use) so the SHA256 rides as the version's digest and
    # installs verify against the lockfile. The download lives here, in find,
    # deliberately — find is the I/O operation, and keeping it here is what
    # keeps Repository#at pure. Versions don't exist in this universe (the
    # declared tag: is a display label riding materialization), so the
    # version is empty and the Resolver mints it back from the label.
    class UrlRepository < Repository
      extend T::Sig

      class DownloadError < StandardError; end

      # Report a URL dependency's universe: the one artifact behind the URL.
      #
      # @param id [PackageAddress] coordinate is the Url
      # @return [Package] a singleton universe
      # @raise [DownloadError] if the download fails
      sig { override.params(id: PackageAddress).returns(Package) }
      def find(id)
        url = T.cast(id.coordinate, Url).url
        digest = "SHA256=#{download(url, id.name) { |path| Digest::SHA256.file(path).hexdigest }}"

        Package.new(
          id: id,
          versions: [
            PackageVersion.new(
              version: "",
              digest: digest,
              # The URL is the only reference the server takes; the digest
              # beside it is what makes the pin exact, checked at install.
              source: url,
              artifacts: { "default" => Artifact.new(uri: url, digest: digest) },
              metadata: { "url" => url },
              # A downloaded archive is self-contained: its contents are the
              # whole dependency.
              declarations: Declarations::Resolved.new([]),
            ),
          ],
        )
      end

      # @param pin [Dependency] a url pin
      # @return [PackageAddress] the URL it was downloaded from
      sig { override.params(pin: Dependency).returns(PackageAddress) }
      def address_of(pin)
        PackageAddress.new(integration: pin.integration, name: pin.name, coordinate: Url.new(url: pin.metadata.fetch("url").to_s))
      end

      private

      # Download a URL to a temp file via curl, hand its path to the block,
      # and remove it after: the file is read for its digest alone, and
      # a download left behind is one per `find` in the machine's tmpdir.
      #
      # @param url  [String] URL to download
      # @param name [String] dependency name (used in temp file naming)
      # @yieldparam path [String] the downloaded file, for the block's life
      # @return [Object] what the block answered
      # @raise [DownloadError] if curl exits non-zero
      sig { params(url: String, name: String, block: T.proc.params(path: String).returns(String)).returns(String) }
      def download(url, name, &block)
        Tempfile.create(["dev_deps_#{name}", ".bin"]) do |tmp|
          tmp.binmode
          tmp.close

          _out, err, status = Open3.capture3("curl", "-fsSL", "-o", tmp.path, url)
          raise DownloadError, "Download failed for #{url}: #{err}" unless status.success?

          block.call(tmp.path)
        end
      end
    end
  end
end
