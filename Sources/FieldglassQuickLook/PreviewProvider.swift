import FieldglassCore
import QuickLookUI
import UniformTypeIdentifiers

@objc(FieldglassPreviewProvider)
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let url = request.fileURL
        return QLPreviewReply(dataOfContentType: .png, contentSize: .zero) { _ in
            try QuickLookRenderer.renderPreviewPNG(url: url).pngData
        }
    }
}
