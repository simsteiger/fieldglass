cask "fieldglass" do
  version "1.3.1"
  sha256 :no_check

  url "https://github.com/simsteiger/fieldglass/releases/download/v#{version}/Fieldglass-v#{version}-arm64.dmg"
  name "Fieldglass"
  desc "Native macOS Metal viewer and analysis workstation for 16-bit fluorescence microscopy, Fiji interoperability, and spatial omics"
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
