#include "E5Runtime.h"
#include <onnxruntime_cxx_api.h>
#include <sentencepiece_processor.h>
#include <array>
#include <cmath>
#include <exception>
#include <memory>
#include <string_view>
#include <vector>

struct E5Session {
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR, "Knopo"};
    Ort::Session model{nullptr};
    sentencepiece::SentencePieceProcessor tokenizer;
};

E5Session *E5Create(const char *weights, const char *tokenizer) {
    try {
        auto session = std::make_unique<E5Session>();
        if (!session->tokenizer.Load(tokenizer).ok()) return nullptr;
        Ort::SessionOptions options;
        options.SetIntraOpNumThreads(2);
        options.AddConfigEntry("session.intra_op.allow_spinning", "0");
        session->model = Ort::Session(session->env, weights, options);
        return session.release();
    } catch (const std::exception &) {
        return nullptr;
    }
}

void E5Destroy(E5Session *session) {
    delete session;
}

bool E5Encode(E5Session *session, const char *text, size_t byteCount, float *output) {
    try {
        std::vector<int> pieces;
        if (!session->tokenizer.Encode(std::string_view(text, byteCount), &pieces).ok()) return false;
        // XLM-R reserves 0 and 2 for the sequence boundaries and 3 for unknowns.
        // Its regular token IDs are one higher than SentencePiece's.
        if (pieces.size() > 510) pieces.resize(510);
        std::vector<int64_t> ids{0};
        for (int piece : pieces) ids.push_back(piece == 0 ? 3 : piece + 1);
        ids.push_back(2);

        const int64_t count = static_cast<int64_t>(ids.size());
        const int64_t shape[] = {1, count};
        std::vector<int64_t> mask(count, 1), types(count, 0);
        auto memory = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
        auto tensor = [&](std::vector<int64_t> &values) {
            return Ort::Value::CreateTensor<int64_t>(memory, values.data(), values.size(), shape, 2);
        };
        Ort::Value inputs[] = {tensor(ids), tensor(mask), tensor(types)};
        const char *names[] = {"input_ids", "attention_mask", "token_type_ids"};
        const char *outputs[] = {"last_hidden_state"};
        auto results = session->model.Run(Ort::RunOptions{nullptr}, names, inputs, 3, outputs, 1);
        auto info = results[0].GetTensorTypeAndShapeInfo();
        if (info.GetElementType() != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT ||
            info.GetShape() != std::vector<int64_t>{1, count, E5Dimension}) return false;

        // A single unpadded sequence has no masked rows. Normalizing the sum
        // gives the same direction as normalizing the mean.
        const float *row = results[0].GetTensorData<float>();
        std::array<double, E5Dimension> sum{};
        for (int64_t token = 0; token < count; ++token) {
            for (double &value : sum) value += *row++;
        }
        double squared = 0;
        for (double value : sum) squared += value * value;
        if (!std::isfinite(squared) || squared <= 0) return false;
        const double norm = std::sqrt(squared);
        for (double value : sum) *output++ = static_cast<float>(value / norm);
        return true;
    } catch (const std::exception &) {
        return false;
    }
}
