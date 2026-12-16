import AppKit
import AVFoundation
import ImageIO
import LiteStatsCore
import SwiftUI
import UniformTypeIdentifiers

/// 只为屏幕上出现的记录解码小图；缓存不持有原图、视频播放器或文件句柄。
actor MediaThumbnails {
    static let shared = MediaThumbnails()
    private let cache = NSCache<NSString, CGImage>()
    private let side = 108

    init() {
        cache.countLimit = 72
        cache.totalCostLimit = 4 * 1024 * 1024
    }

    func image(at url: URL, video: Bool) async -> CGImage? {
        guard !Task.isCancelled, let file = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
              file.isRegularFile == true else { return nil }
        let key = "\(url.path):\(file.fileSize ?? 0):\(file.contentModificationDate?.timeIntervalSince1970 ?? 0)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let result: CGImage?
        if video {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: side, height: side)
            result = try? await generator.image(at: .zero).image
        } else {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            result = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side
            ] as CFDictionary)
        }
        guard !Task.isCancelled, let result else { return nil }
        cache.setObject(result, forKey: key, cost: result.bytesPerRow * result.height)
        return result
    }
}

struct MediaThumbnail: View {
    let url: URL
    var storedImage = false
    @State private var image: CGImage?

    var body: some View {
        let type = UTType(filenameExtension: url.pathExtension)
        let video = type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true
        let media = storedImage || video || type?.conforms(to: .image) == true
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
                    .frame(width: 46, height: 34).clipped()
                if video {
                    Image(systemName: "play.fill").font(.system(size: 9)).foregroundStyle(.white)
                        .frame(width: 18, height: 18).background(.black.opacity(0.58), in: Circle())
                }
            } else if media {
                Image(systemName: video ? "film" : "photo").foregroundStyle(.teal)
            } else {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().scaledToFit().frame(width: 30, height: 30)
            }
        }
        .frame(width: 46, height: 34)
        .background(media ? Color.white.opacity(0.14) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: url) {
            image = nil
            guard media else { return }
            let small = await MediaThumbnails.shared.image(at: url, video: video)
            if !Task.isCancelled { image = small }
        }
    }
}
