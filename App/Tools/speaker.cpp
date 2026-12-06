#include "ERes2Net.h"
#include "kaldi-native-fbank/csrc/online-feature.h"
#include "onnxruntime_cxx_api.h"
#include <algorithm>
#include <array>
#include <vector>

namespace {
constexpr int melBins = 80;
constexpr int dimensions = 192;

Ort::SessionOptions cpuOptions() {
    Ort::SessionOptions options;
    options.SetIntraOpNumThreads(4);
    options.SetInterOpNumThreads(1);
    options.AddConfigEntry("session.intra_op.allow_spinning", "0");
    return options; // ONNX Runtime uses only its CPU provider by default.
}

// 3D-Speaker's FBank: normalized 16 kHz PCM, Kaldi defaults with 80 mel bins,
// no dithering, and per-bin mean subtraction over this piece.
std::vector<float> features(const float *samples, int32_t count) {
    knf::FbankOptions opts;
    opts.frame_opts.dither = 0;
    opts.mel_opts.num_bins = melBins;
    knf::OnlineFbank bank(opts);
    bank.AcceptWaveform(16000, samples, count);
    bank.InputFinished();
    const int frames = bank.NumFramesReady();
    std::vector<float> values(frames * melBins);
    std::array<double, melBins> sum{};
    for (int i = 0; i < frames; ++i) {
        const auto frame = bank.GetFrame(i);
        for (int k = 0; k < melBins; ++k) {
            values[i * melBins + k] = frame[k];
            sum[k] += frame[k];
        }
    }
    for (int k = 0; k < melBins && frames > 0; ++k) {
        const float mean = static_cast<float>(sum[k] / frames);
        for (int i = 0; i < frames; ++i) values[i * melBins + k] -= mean;
    }
    return values;
}
}

struct MM2TSpeakerExtractor {
    Ort::Env env{ORT_LOGGING_LEVEL_WARNING, "mm2t-speaker"};
    Ort::Session session;
    explicit MM2TSpeakerExtractor(const char *model) : session(env, model, cpuOptions()) {}
};

MM2TSpeakerExtractor *mm2t_speaker_create(const char *model) {
    try { return new MM2TSpeakerExtractor(model); }
    catch (const std::exception &) { return nullptr; }
}

void mm2t_speaker_destroy(MM2TSpeakerExtractor *extractor) { delete extractor; }

int mm2t_speaker_embed(MM2TSpeakerExtractor *extractor, const float *samples, int32_t count, float *output) {
    try {
        auto values = features(samples, count);
        if (values.empty()) return 0;
        const int64_t shape[] = {1, static_cast<int64_t>(values.size() / melBins), melBins};
        auto memory = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
        auto input = Ort::Value::CreateTensor<float>(memory, values.data(), values.size(), shape, 3);
        const char *inputs[] = {"x"};
        const char *outputs[] = {"embedding"};
        auto result = extractor->session.Run(Ort::RunOptions{nullptr}, inputs, &input, 1, outputs, 1);
        if (result[0].GetTensorTypeAndShapeInfo().GetElementCount() != dimensions) return 0;
        std::copy_n(result[0].GetTensorData<float>(), dimensions, output);
        return 1;
    } catch (const std::exception &) { return 0; }
}
