#import "SignalsmithStretchBridge.h"
#import "signalsmith-stretch.h"

#include <vector>

struct SignalsmithStretchContext {
    signalsmith::stretch::SignalsmithStretch<float> stretch;
    /// Output `SignalsmithStretchPrimeMono` renders and drops.
    std::vector<float> primeOutput;
};

SignalsmithStretchRef SignalsmithStretchCreate(int channels, double sampleRate, bool cheaper) {
    auto *ctx = new SignalsmithStretchContext();
    if (cheaper) {
        ctx->stretch.presetCheaper(channels, sampleRate);
    } else {
        ctx->stretch.presetDefault(channels, sampleRate);
    }
    ctx->primeOutput.resize(ctx->stretch.outputLatency() * channels);
    return ctx;
}

void SignalsmithStretchDestroy(SignalsmithStretchRef ctx) {
    delete ctx;
}

void SignalsmithStretchReset(SignalsmithStretchRef ctx) {
    ctx->stretch.reset();
}

int SignalsmithStretchInputLatency(SignalsmithStretchRef ctx) {
    return ctx->stretch.inputLatency();
}

int SignalsmithStretchOutputLatency(SignalsmithStretchRef ctx) {
    return ctx->stretch.outputLatency();
}

int SignalsmithStretchSeekLength(SignalsmithStretchRef ctx) {
    return ctx->stretch.seekLength();
}

void SignalsmithStretchProcessMono(SignalsmithStretchRef ctx,
                                    const float *input, int inputSamples,
                                    float *output, int outputSamples) {
    const float *inputChans[1] = { input };
    float *outputChans[1] = { output };
    ctx->stretch.process(inputChans, inputSamples, outputChans, outputSamples);
}

void SignalsmithStretchOutputSeekMono(SignalsmithStretchRef ctx,
                                       const float *input, int inputLength) {
    const float *inputChans[1] = { input };
    ctx->stretch.outputSeek(inputChans, inputLength);
}

void SignalsmithStretchPrimeMono(SignalsmithStretchRef ctx, const float *input,
                                 int historyLength, int preRollLength) {
    auto &stretch = ctx->stretch;
    const int outputLatency = stretch.outputLatency();
    stretch.reset();
    const float *historyChans[1] = { input };
    stretch.seek(historyChans, historyLength, double(preRollLength) / outputLatency);
    const float *preRollChans[1] = { input + historyLength };
    float *outputChans[1] = { ctx->primeOutput.data() };
    stretch.process(preRollChans, preRollLength, outputChans, outputLatency);
}
