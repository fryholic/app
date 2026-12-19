#ifndef SignalsmithStretchBridge_h
#define SignalsmithStretchBridge_h

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SignalsmithStretchContext *SignalsmithStretchRef;

SignalsmithStretchRef SignalsmithStretchCreate(int channels, double sampleRate, bool cheaper);
void SignalsmithStretchDestroy(SignalsmithStretchRef ctx);
void SignalsmithStretchReset(SignalsmithStretchRef ctx);

int SignalsmithStretchInputLatency(SignalsmithStretchRef ctx);
int SignalsmithStretchOutputLatency(SignalsmithStretchRef ctx);
/// The history `SignalsmithStretchPrimeMono` wants: one block and one interval.
int SignalsmithStretchSeekLength(SignalsmithStretchRef ctx);

void SignalsmithStretchProcessMono(SignalsmithStretchRef ctx,
                                    const float *input, int inputSamples,
                                    float *output, int outputSamples);

/// Prime the stretcher so the next `process()` call returns aligned output
/// with no preRoll silence. Pass `inputLength` = `inputLatency + rate * outputLatency`
/// samples of input, where the LAST samples are at the current position and
/// the preceding samples are the pre-roll history.
void SignalsmithStretchOutputSeekMono(SignalsmithStretchRef ctx,
                                       const float *input, int inputLength);

/// Primes the stretcher from real audio so the next `process()` call
/// returns steady output, without the transient `outputSeek` leaves where
/// its first block lands. `input` holds `historyLength` samples ending
/// `inputLatency` samples after the position output should start at, then
/// `preRollLength` (`rate * outputLatency`) samples; the `outputLatency`
/// frames those render are dropped.
void SignalsmithStretchPrimeMono(SignalsmithStretchRef ctx, const float *input,
                                 int historyLength, int preRollLength);

#ifdef __cplusplus
}
#endif

#endif
