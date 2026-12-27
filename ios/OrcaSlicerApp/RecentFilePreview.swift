import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(ImageIO) && !ORCA_RECENT_PARSER_ONLY
import ImageIO
#endif

/// Read only the package relationships and the beginning of the model XML.
final class Recent3MFMetadata: NSObject, XMLParserDelegate {
    private(set) var cover: String?
    private(set) var middleCover: String?
    private(set) var published = false
    private var relationshipsMode = false
    private var readsPublished = false
    private var publishedValue = ""

    init(relationships: Data?, modelPrefix: Data?) {
        super.init()
        relationshipsMode = true
        parse(relationships)
        relationshipsMode = false
        parse(modelPrefix)
    }

    private func parse(_ data: Data?) {
        guard let data, data.count <= 64 * 1024 else { return }
        let xml = String(decoding: data, as: UTF8.self)
        guard !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { return }
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        _ = parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        readsPublished = !relationshipsMode && elementName == "metadata" && attributes["name"] == "orca_published"
        if readsPublished { publishedValue = "" }
        guard relationshipsMode, elementName == "Relationship", attributes["TargetMode"]?.lowercased() != "external",
              let target = attributes["Target"], let path = Self.imageMember(target) else { return }
        switch attributes["Type"] {
        case "http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail":
            if cover == nil { cover = path }
        case "http://schemas.bambulab.com/package/2021/cover-thumbnail-middle":
            if middleCover == nil { middleCover = path }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard readsPublished else { return }
        if publishedValue.utf8.count + string.utf8.count > 64 {
            readsPublished = false
        } else {
            publishedValue += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        guard readsPublished, elementName == "metadata" else { return }
        published = publishedValue == "1"
        readsPublished = false
        parser.abortParsing()
    }

    static func imageMember(_ target: String) -> String? {
        guard var path = target.removingPercentEncoding, path.utf8.count < 512,
              !path.contains("\\"), !path.contains(":"), !path.contains("#"), !path.contains("?"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        if path.hasPrefix("/") { path.removeFirst() }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              ["png", "jpg", "jpeg"].contains(ext) else { return nil }
        return path
    }
}

struct RecentGCodeMetadata {
    static let windowBytes = 256 * 1024
    var images: [Data] = []
    var layers: Int?

    init(_ bytes: Data) {
        guard bytes.count <= Self.windowBytes else { return }
        var capturedImages: [Data] = []
        var capturedLayers: Int?
        var imageTag: String?
        var expected = 0
        var encoded = ""
        String(decoding: bytes, as: UTF8.self).enumerateLines { line, _ in
            guard line.first == ";" else {
                imageTag = nil
                return
            }
            let comment = line.dropFirst().trimmingCharacters(in: .whitespaces)
            if capturedLayers == nil, comment.hasPrefix("total layers count =") {
                let value = comment.dropFirst("total layers count =".count).trimmingCharacters(in: .whitespaces)
                if let n = Int(value), n > 0, n <= 1_000_000 { capturedLayers = n }
            }
            if let tag = imageTag {
                if comment == "\(tag) end" {
                    if encoded.utf8.count == expected, let image = Data(base64Encoded: encoded), capturedImages.count < 3 {
                        capturedImages.append(image)
                    }
                    imageTag = nil
                    encoded.removeAll(keepingCapacity: true)
                    return
                }
                if encoded.utf8.count + comment.utf8.count <= expected {
                    encoded += comment
                    return
                }
                imageTag = nil
            }
            guard capturedImages.count < 3, comment.utf8.count <= 96 else { return }
            let fields = comment.split(whereSeparator: \.isWhitespace)
            guard fields.count == 4, ["thumbnail", "thumbnail_JPG", "thumbnail_PNG"].contains(String(fields[0])),
                  fields[1] == "begin", let length = Int(fields[3]), length > 0, length <= Self.windowBytes else { return }
            let dimensions = fields[2].split(separator: "x").compactMap { Int($0) }
            guard dimensions.count == 2, dimensions.allSatisfy({ $0 > 0 && $0 <= 4096 }) else { return }
            imageTag = String(fields[0])
            expected = length
            encoded.removeAll(keepingCapacity: true)
        }
        images = capturedImages
        layers = capturedLayers
    }
}

#if canImport(ImageIO) && !ORCA_RECENT_PARSER_ONLY
enum RecentFilePreviewKind: Sendable {
    case model, project, published, slicedProject, gcode
}

struct RecentFileDetails: Sendable {
    let byteCount: Int
    let modified: Date?
    var kind: RecentFilePreviewKind
    var plates = 0
    var layers: Int?
    var thumbnail: Data?
}

actor RecentFilePreviewStore {
    static let shared = RecentFilePreviewStore()
    private static let cacheEntries = 12
    private static let cacheBytes = 2 * 1024 * 1024
    private static let maxImageBytes = 1024 * 1024
    private static let thumbnailEdge = 144
    private struct Stamp: Equatable {
        let bytes: Int
        let modified: Date?
        let identity: String?
    }

    private var cache: [URL: (stamp: Stamp, details: RecentFileDetails)] = [:]
    private var order: [URL] = []
    private var cachedBytes = 0

    func details(for key: String) -> RecentFileDetails? {
        let files = RecentProjectFiles.shared
        guard !Task.isCancelled, let url = files.resolve(key), files.reachable(url),
              let stamp = Self.stamp(url) else { return nil }
        if let previous = cache[url], previous.stamp == stamp {
            promote(url)
            return previous.details
        }
        if let previous = cache.removeValue(forKey: url) {
            cachedBytes -= previous.details.thumbnail?.count ?? 0
            order.removeAll { $0 == url }
        }

        let sliced = DocumentImportStore.isSlicedArchive(url)
        let ext = url.pathExtension.lowercased()
        var details = RecentFileDetails(byteCount: stamp.bytes, modified: stamp.modified,
                                        kind: sliced ? .slicedProject : .model)
        if ext == "3mf" {
            readProject(url, into: &details)
        } else if DocumentImportStore.toolpathExtensions.contains(ext) {
            details.kind = .gcode
            readGCode(url, size: stamp.bytes, into: &details)
        }

        guard !Task.isCancelled, Self.stamp(url) == stamp else { return nil }
        let bytes = details.thumbnail?.count ?? 0
        while let oldest = order.first,
              cache.count >= Self.cacheEntries || cachedBytes + bytes > Self.cacheBytes {
            order.removeFirst()
            cachedBytes -= cache.removeValue(forKey: oldest)?.details.thumbnail?.count ?? 0
        }
        cache[url] = (stamp, details)
        cachedBytes += bytes
        promote(url)
        return details
    }

    private func promote(_ url: URL) {
        order.removeAll { $0 == url }
        order.append(url)
    }

    private static func stamp(_ url: URL) -> Stamp? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey]),
              let size = values.fileSize else { return nil }
        return Stamp(bytes: size, modified: values.contentModificationDate,
                     identity: values.fileResourceIdentifier.map { String(describing: $0) })
    }

    private func readProject(_ url: URL, into details: inout RecentFileDetails) {
        #if ORCA_LINKED
        var info = orca_recent_3mf_info_t()
        guard let reader = url.path.withCString({ orca_recent_3mf_open($0, &info) }) else { return }
        defer { orca_recent_3mf_close(reader) }
        func read(_ part: orca_recent_3mf_part_t, _ member: UnsafePointer<CChar>? = nil) -> Data? {
            var count = 0
            guard let bytes = orca_recent_3mf_read(reader, part, member, &count) else { return nil }
            return Data(bytesNoCopy: UnsafeMutableRawPointer(bytes), count: count, deallocator: .free)
        }

        let metadata = Recent3MFMetadata(relationships: read(ORCA_RECENT_3MF_RELATIONSHIPS),
                                         modelPrefix: read(ORCA_RECENT_3MF_MODEL_PREFIX))
        details.plates = Int(info.sliced_plate_count)
        if details.plates > 0 { details.kind = .slicedProject }
        else if metadata.published { details.kind = .published }
        else if info.has_project_settings != 0 { details.kind = .project }

        let candidates = [metadata.middleCover, metadata.cover, "Auxiliaries/.thumbnails/thumbnail_middle.png",
                          "Metadata/plate_\(max(1, info.first_sliced_plate)).png", "Metadata/thumbnail.png"]
            .compactMap { $0 }
        var tried: Set<String> = []
        for member in candidates where tried.insert(member).inserted {
            guard !Task.isCancelled else { return }
            if let bytes = member.withCString({ read(ORCA_RECENT_3MF_IMAGE, $0) }),
               let thumbnail = Self.downsample(bytes) {
                details.thumbnail = thumbnail
                break
            }
        }
        #endif
    }

    private func readGCode(_ url: URL, size: Int, into details: inout RecentFileDetails) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? file.close() }
        let window = RecentGCodeMetadata.windowBytes
        let offsets = size > window ? [0, size - window] : [0]
        for offset in offsets where !Task.isCancelled {
            do {
                try file.seek(toOffset: UInt64(offset))
                let metadata = RecentGCodeMetadata(try file.read(upToCount: window) ?? Data())
                details.layers = metadata.layers ?? details.layers
                if details.thumbnail == nil { details.thumbnail = metadata.images.lazy.compactMap(Self.downsample).first }
            } catch { return }
        }
    }

    private static func downsample(_ data: Data) -> Data? {
        guard data.count <= maxImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let format = CGImageSourceGetType(source), ["public.png", "public.jpeg"].contains(format as String),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int, width > 0 && width <= 4096,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int, height > 0 && height <= 4096,
              width * height <= 8_388_608,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: thumbnailEdge,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.png" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), output.length <= maxImageBytes else { return nil }
        return output as Data
    }
}
#endif
