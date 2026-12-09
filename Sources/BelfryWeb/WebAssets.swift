// WebAssets.swift

import Foundation
import HTTPCore

/// The UI's files, read once from the bundle into memory.
struct WebAssets: Sendable {
    private let files: [String: (data: Data, type: String)]

    static func load() -> WebAssets {
        var files: [String: (Data, String)] = [:]
        guard let root = Bundle.module.resourceURL?.appendingPathComponent("web"),
              let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return WebAssets(files: [:])
        }
        let rootPath = root.standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: url) else { continue }
            let path = String(url.standardizedFileURL.path.dropFirst(rootPath.count))
            files[path] = (data, contentType(url.pathExtension))
        }
        return WebAssets(files: files)
    }

    private init(files: [String: (Data, String)]) {
        self.files = files.mapValues { (data: $0.0, type: $0.1) }
    }

    func response(for path: String) -> HTTPResponse {
        guard let file = files[path] else { return HTTPResponse(status: .notFound) }
        var headers = HTTPFields()
        headers.append(.contentType, string: file.type)
        headers.append(.cacheControl, "no-cache")
        return HTTPResponse(status: .ok, headers: headers, body: .bytes(ByteBuffer(file.data)))
    }

    private static func contentType(_ pathExtension: String) -> String {
        switch pathExtension {
        case "html": "text/html; charset=utf-8"
        case "js": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "txt", "md": "text/plain; charset=utf-8"
        default: "application/octet-stream"
        }
    }
}
