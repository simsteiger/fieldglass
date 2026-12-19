import FieldglassCore
import QuickLookThumbnailing

@objc(FieldglassThumbnailProvider)
final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        do {
            let maximum = request.maximumSize
            let pixels = max(maximum.width, maximum.height) * request.scale
            let image = try QuickLookRenderer.renderThumbnailCGImage(
                url: request.fileURL, maxPixelDimension: Int(min(1600, pixels.rounded(.up)))
            )
            let scale = min(maximum.width / CGFloat(image.width), maximum.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            handler(QLThumbnailReply(contextSize: size, drawing: { context in
                context.draw(image, in: CGRect(origin: .zero, size: size))
                return true
            }), nil)
        } catch {
            handler(nil, error)
        }
    }
}
