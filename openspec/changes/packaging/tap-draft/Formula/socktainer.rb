# Draft for soylent-io/homebrew-tap (task 2.2): source build of the fork tag (K1),
# fork container (K3), service in the user's HOME (K4).
class Socktainer < Formula
  desc "Docker-compatible REST API on top of Apple container (soylent-io fork)"
  homepage "https://github.com/soylent-io/socktainer"
  url "https://github.com/soylent-io/socktainer/archive/refs/tags/v1.6.1-multiarch.1.tar.gz"
  version "1.6.1-multiarch.1"
  sha256 "TODO: shasum -a 256 of the tag tarball"
  license "Apache-2.0"
  head "https://github.com/soylent-io/socktainer.git", branch: "apple-container"

  depends_on xcode: ["26.0", :build]
  # Must be the container tag that the socktainer tag's Package.resolved pins.
  depends_on "soylent-io/tap/container"
  depends_on macos: :tahoe

  uses_from_macos "swift" => :build

  deny_network_access!

  def fetch
    # SwiftPM's own sandbox cannot nest inside Homebrew's.
    system "swift", "package", "resolve", "--disable-sandbox"
  end

  def install
    with_env(BUILD_VERSION: "v#{version}") do
      system "swift", "build", *std_swift_args
    end
    bin.install ".build/release/socktainer"
  end

  def caveats
    <<~EOS
      The service listens on ~/.socktainer/container.sock and registers the
      `socktainer` Docker context:
        docker context use socktainer
    EOS
  end

  # No HOME override: launchd gives user agents the user's HOME, so the socket and
  # the Docker context land where the Docker CLI looks.
  service do
    run [opt_bin/"socktainer"]
    keep_alive true
    # --auto-start runs `container system start`, which needs `container` on PATH.
    environment_variables PATH: std_service_path_env
    log_path var/"log/socktainer.log"
    error_log_path var/"log/socktainer.log"
  end

  test do
    assert_match "v#{version}", shell_output("#{bin}/socktainer --version")
  end
end
