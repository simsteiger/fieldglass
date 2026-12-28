import FieldglassCore
import Foundation
import QuickLookThumbnailing

@objc(FieldglassThumbnailProvider)
final class ThumbnailProvider: QLThumbnailProvider {
    private final class RenderThrottle: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 2)

        func withPermit<T>(_ body: () throws -> T) rethrows -> T {
            semaphore.wait()
            defer { semaphore.signal() }
            return try body()
        }
    }

    private static let renderThrottle = RenderThrottle()

    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        Self.renderThrottle.withPermit {
            autoreleasepool {
                do {
                    let maximum = request.maximumSize
                    let rawPixels = max(maximum.width, maximum.height) * max(1, request.scale)
                    let clampedPixels = rawPixels.isFinite ? min(1600, max(1, rawPixels.rounded(.up))) : 512
                    let image = try QuickLookRenderer.renderThumbnailCGImage(
                        url: request.fileURL, maxPixelDimension: Int(clampedPixels)
                    )
                    guard image.width > 0, image.height > 0 else {
                        handler(nil, FieldglassError.fileUnreadable(request.fileURL, "Rendered thumbnail has zero dimensions."))
                        return
                    }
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
    }
}
