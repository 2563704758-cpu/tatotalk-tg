import Foundation
import UIKit

struct FileUploadResponse: Decodable {
    let fileId: Int
    let url: String
    let size: Int
    let name: String?

    enum CodingKeys: String, CodingKey {
        case url, size, name
        case fileId = "file_id"
    }
}

struct IngestResponse: Decodable {
    let id: Int
    let kind: String
    let size: Int
}

final class APIClient {
    static let shared = APIClient()
    private let session: URLSession
    private let baseURL = URL(string: "https://app.bxl.cc.cd")!

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 900
        session = URLSession(configuration: cfg)
    }

    var token: String? {
        get { UserDefaults.standard.string(forKey: "auth_token") }
        set { UserDefaults.standard.set(newValue, forKey: "auth_token") }
    }

    private func absolute(_ path: String) -> URL {
        URL(string: baseURL.absoluteString + path)!
    }

    private func request(_ method: String, _ path: String, body: Data? = nil, contentType: String? = nil, timeout: TimeInterval? = nil) async throws -> Data {
        var req = URLRequest(url: absolute(path))
        req.httpMethod = method
        if let timeout { req.timeoutInterval = timeout }
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body { req.httpBody = body }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "TatoTalk", code: -1, userInfo: [NSLocalizedDescriptionKey: "no response"])
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                ?? String(data: data, encoding: .utf8)
                ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "TatoTalk", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return data
    }

    func uploadFile(data: Data, name: String, mime: String, kind: String) async throws -> FileUploadResponse {
        func enc(_ s: String) -> String {
            s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
        }
        let path = "/api/files?kind=\(enc(kind))&name=\(enc(name))&mime=\(enc(mime))"
        let raw = try await request("POST", path, body: data, contentType: mime, timeout: 600)
        return try JSONDecoder().decode(FileUploadResponse.self, from: raw)
    }

    func ingest(kind: String, data: Any) async throws -> IngestResponse {
        let body = try JSONSerialization.data(withJSONObject: ["kind": kind, "data": data], options: [])
        let raw = try await request("POST", "/api/ingest", body: body, contentType: "application/json", timeout: 180)
        return try JSONDecoder().decode(IngestResponse.self, from: raw)
    }
}
