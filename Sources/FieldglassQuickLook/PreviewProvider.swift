import FieldglassCore
import Foundation
import QuickLookUI
import UniformTypeIdentifiers

@objc(FieldglassPreviewProvider)
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let url = request.fileURL
        return QLPreviewReply(dataOfContentType: .png, contentSize: .zero) { _ in
            try autoreleasepool {
                try QuickLookRenderer.renderPreviewPNG(url: url).pngData
            }
        }
    }
}
