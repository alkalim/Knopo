import E5Runtime
import Foundation

/// All graphs use the same local session. Serializing inference keeps background
/// indexing from multiplying model memory and worker threads across windows.
actor E5Encoder {
    static let modelID = "multilingual-e5-small-int8-\(E5File.revision)-query-v1"
    private let directory: URL
    private var session: OpaquePointer?

    init(directory: URL) {
        self.directory = directory
    }

    deinit {
        E5Destroy(session)
    }

    func prepare() throws {
        if session != nil { return }
        let weights = E5File.weights.destination(in: directory)
        let tokenizer = E5File.tokenizer.destination(in: directory)
        guard let loaded = E5Create(weights.path, tokenizer.path) else {
            throw OnDeviceAIError.embeddingModelUnavailable
        }
        session = loaded
    }

    func embedding(for text: String) throws -> [Float] {
        try Task.checkCancellation()
        guard let session else { throw OnDeviceAIError.embeddingModelUnavailable }
        // E5 uses the same prefix on both sides for symmetric similarity.
        let input = "query: " + text.trimmingCharacters(in: .whitespacesAndNewlines)
        var vector = [Float](repeating: 0, count: Int(E5Dimension))
        guard E5Encode(session, input, input.utf8.count, &vector) else {
            throw OnDeviceAIError.embeddingModelUnavailable
        }
        return vector
    }
}
