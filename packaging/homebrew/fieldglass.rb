cask "fieldglass" do
  # Version and sha256 track the latest published GitHub Release DMG
  # and are updated when the v1.4.0 release asset is tagged and uploaded.
  version "1.3.1"
  sha256 "6cf39fb371c4a24d3952fba072cb8831966de82e9407ea7e36a1aa5f4bc7a7f8"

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
