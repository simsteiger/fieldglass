cask "fieldglass" do
  # Version and sha256 track the latest published GitHub Release DMG.
  version "1.4.0"
  sha256 "eb01e4931c576517014b4dd719df344b2cbe2adfc2d3cf0a987cae0785e5f250"

  url "https://github.com/simsteiger/fieldglass/releases/download/v#{version}/Fieldglass-v#{version}-arm64.dmg"
  name "Fieldglass"
  desc "Fluorescence microscopy viewer for Apple silicon Macs"
  homepage "https://github.com/simsteiger/fieldglass"

  depends_on macos: ">= :sonoma"
  depends_on arch: :arm64

  app "Fieldglass.app"
  binary "#{appdir}/Fieldglass.app/Contents/MacOS/Fieldglass", target: "fieldglass"

  zap trash: [
    "~/Library/Application Support/Fieldglass",
    "~/Library/Caches/Fieldglass",
    "~/Library/Preferences/de.simonsteiger.fieldglass.plist",
  ]

  caveats <<~EOS
    Open-source releases are ad-hoc signed rather than notarized with an Apple
    Developer ID. If macOS Gatekeeper blocks the first launch, clear the
    quarantine attribute once:

      xattr -dr com.apple.quarantine #{appdir}/Fieldglass.app
  EOS
end
