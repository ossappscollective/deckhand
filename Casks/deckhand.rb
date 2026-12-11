cask "deckhand" do
  version "1.3.1"
  sha256 "5aee9d3080d63827c4d0513d53ff4b9de5354622c276f70c304615b3edfbbda1"

  url "https://github.com/ossappscollective/deckhand/releases/download/v#{version}/Deckhand-#{version}.zip"
  name "Deckhand"
  desc "Start, mirror, inspect and control iOS Simulators, Android Emulators and devices"
  homepage "https://ossappscollective.github.io/deckhand/"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates false
  depends_on macos: ">= :tahoe"

  app "Deckhand.app"

  zap trash: [
    "~/Library/Application Support/Deckhand",
    "~/Library/Preferences/com.ossappscollective.Deckhand.plist",
    "~/Library/Saved Application State/com.ossappscollective.Deckhand.savedState",
  ]
end
