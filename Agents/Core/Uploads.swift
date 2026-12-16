import UIKit
import ImageIO
import UniformTypeIdentifiers

// Ported from the earlier app (AgentSessionsView.swift makeImageUpload / addFileUpload).
enum Uploads {
    /// Downscale + JPEG so a 12 MP photo doesn't become a 15 MB base64 frame.
    /// Nov 6 2026: decode straight to the small size with ImageIO. The old UIGraphicsImageRenderer path drew at the
    /// screen's 3x scale, so a Duo screenshot became a ~200 MB bitmap and iOS killed the share extension.
    static func image(named name: String, from data: Data) -> Upload? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2000,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let scaled = UIImage(cgImage: cg)
        guard let jpeg = scaled.jpegData(compressionQuality: 0.8) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 300,
        ]
        let preview = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary).flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.6) }
        let base = (name as NSString).deletingPathExtension
        return Upload(name: base + ".jpg", mimeType: "image/jpeg", data: jpeg, kind: "image", preview: preview)
    }

    static func file(url: URL) -> Upload? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return file(name: url.lastPathComponent, data: data)
    }

    static func file(name: String, data: Data) -> Upload? {
        let ext = (name as NSString).pathExtension.lowercased()
        let ut = UTType(filenameExtension: ext)
        if ut?.conforms(to: .image) == true { return image(named: name, from: data) }
        let mime = ut?.preferredMIMEType ?? "application/octet-stream"
        let kind: String
        if ext == "pdf" { kind = "pdf" }
        else if ut?.conforms(to: .text) == true || ut?.conforms(to: .sourceCode) == true { kind = "text" }
        else if ut?.conforms(to: .audio) == true { kind = "audio" }
        else if ["doc", "docx", "xls", "xlsx", "ppt", "pptx"].contains(ext) { kind = "office" }
        else { kind = "unknown" }
        return Upload(name: name, mimeType: mime, data: data, kind: kind)
    }
}
