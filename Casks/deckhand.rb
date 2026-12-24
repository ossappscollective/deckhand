cask "deckhand" do
  version "1.5.0"
  sha256 "4e8cfb3bed54db77db47116e6e1df2ff5dafdb58d558967dca7f16a14bc4d692"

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
    "~/Library/Containers/com.ossappscollective.Deckhand.FileProvider",
    "~/Library/Preferences/com.ossappscollective.Deckhand.plist",
    "~/Library/Saved Application State/com.ossappscollective.Deckhand.savedState",
  ]
end
