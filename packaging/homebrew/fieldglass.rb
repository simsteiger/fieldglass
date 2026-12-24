cask "fieldglass" do
  version "1.3.0"
  sha256 :no_check

  url "https://github.com/simsteiger/fieldglass/releases/download/v#{version}/Fieldglass-v#{version}-arm64.dmg"
  name "Fieldglass"
  desc "Native Apple Silicon Metal GPU darkroom for multimodal fluorescence microscopy, spatial omics, and Fiji interoperability"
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
end
