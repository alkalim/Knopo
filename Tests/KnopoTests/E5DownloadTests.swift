import Foundation
import os
import Testing
@testable import Knopo

@Suite struct E5DownloadTests {
    private let file = E5File(
        path: "onnx/model.onnx", size: 3,
        sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

    private func response(_ status: Int) -> HTTPURLResponse? {
        HTTPURLResponse(url: file.source, statusCode: status,
                        httpVersion: nil, headerFields: nil)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: ["success", "offline", "unavailable", "corrupt", "bothBad"])
    func triesGitHubBeforeHuggingFace(scenario: String) async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MirrorResponse.self]
        let asset = E5File(path: "onnx/\(scenario)", size: file.size, sha256: file.sha256)
        let download = E5Download(directory: root, files: [asset], configuration: config)
        let result = await download.$state.values.first { $0 == .installed || $0 == .failed }
        let succeeds = scenario != "bothBad"
        #expect(result == (succeeds ? .installed : .failed))
        #expect(asset.installed(in: root) == succeeds)
        let requests = MirrorResponse.requests.withLock { $0.removeValue(forKey: scenario) }
        let primary = "https://github.com/alkalim/Knopo/releases/download/e5-small-int8-761b726dd34f/\(scenario)"
        let fallback = "https://huggingface.co/Xenova/multilingual-e5-small/resolve/\(E5File.revision)/onnx/\(scenario)"
        #expect(requests == (scenario == "success" ? [primary] : [primary, fallback]))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func cancellationPersistsUntilExplicitRestart() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PendingResponse.self]
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let download = E5Download(directory: root, files: [file], configuration: config,
                                  defaults: defaults)
        let first = await download.$state.values.first { $0 != .checking }
        try #require(first == .downloading(0))
        download.cancel()
        let stopped = await download.$state.values.first { $0 != .downloading(0) }
        try #require(stopped == .missing)
        #expect(!file.installed(in: root))

        config.protocolClasses = [ModelResponse.self]
        let relaunched = E5Download(directory: root, files: [file], configuration: config,
                                    defaults: defaults)
        let initial = await relaunched.$state.values.first { $0 != .checking }
        try #require(initial == .missing)
        relaunched.start()
        let result = await relaunched.$state.values.first { $0 == .installed || $0 == .failed }
        #expect(result == .installed)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func partialInstallOnlyFetchesMissingFiles() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let tokenizer = E5File(path: "tokenizer", size: file.size, sha256: file.sha256)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: tokenizer.destination(in: root))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelResponse.self]
        let download = E5Download(directory: root, files: [tokenizer, file], configuration: config)
        let result = await download.$state.values.first {
            $0 == .installed || $0 == .failed || $0 == .missing
        }
        #expect(result == .installed)
        #expect(file.installed(in: root))
    }

    @Test func onlyVerifiedDownloadsReplaceLocalFiles() throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let temp = root.appendingPathComponent("download")
        let models = root.appendingPathComponent("models")
        let valid = Data("abc".utf8)
        try valid.write(to: temp)
        #expect(throws: URLError.self) {
            try file.install(from: temp, response: response(404), in: models)
        }
        #expect(!file.installed(in: models))
        // A resumed request can deliver the complete file with a range response.
        try file.install(from: temp, response: response(206), in: models)
        #expect(file.installed(in: models))

        for invalid in ["ab", "abd"] {
            try Data(invalid.utf8).write(to: temp)
            #expect(throws: URLError.self) {
                try file.install(from: temp, response: response(200), in: models)
            }
            #expect(try Data(contentsOf: file.destination(in: models)) == valid)
        }
        try Data("bad".utf8).write(to: file.destination(in: models))
        #expect(!file.installed(in: models))
    }
}

class PendingResponse: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {}
    override func stopLoading() {}
}

private final class ModelResponse: PendingResponse {
    override func startLoading() {
        guard let url = request.url, url.lastPathComponent == "model.onnx" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": "3"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("abc".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class MirrorResponse: PendingResponse {
    static let requests = OSAllocatedUnfairLock(initialState: [String: [String]]())

    override func startLoading() {
        let url = request.url!
        let scenario = url.lastPathComponent
        let primary = url.host == "github.com"
        Self.requests.withLock { $0[scenario, default: []].append(url.absoluteString) }
        if primary && scenario == "offline" {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let status = primary && scenario == "unavailable" ? 503 : 200
        let bad = scenario == "bothBad" || (primary && scenario == "corrupt")
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Length": "3"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((bad ? "bad" : "abc").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
