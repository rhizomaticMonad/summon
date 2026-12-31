# Public binary Cask template for future notarized Developer ID releases.
# During private pre-release testing, install from source with Formula/summon.rb:
#   brew install rhizomaticmonad/tap/summon
cask "summon" do
  version "0.4.0"
  sha256 "REPLACE_WITH_NOTARIZED_ZIP_SHA256"

  url "https://github.com/rhizomaticMonad/summon/releases/download/v#{version}/Summon-#{version}-macos-arm64.zip"
  name "Summon"
  desc "Mid-word voice app and window switcher built in Blood"
  homepage "https://github.com/rhizomaticMonad/summon"

  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "Summon.app"
  binary "#{appdir}/Summon.app/Contents/MacOS/Summon", target: "summon"

  uninstall quit: "com.rhizomaticmonad.summon",
            launchctl: "com.rhizomaticmonad.summon"

  zap trash: [
    "~/.local/share/summon",
    "~/Library/LaunchAgents/com.rhizomaticmonad.summon.plist",
    "~/Library/Preferences/com.rhizomaticmonad.summon.plist",
    "~/Library/Saved Application State/com.rhizomaticmonad.summon.savedState",
  ]
end
