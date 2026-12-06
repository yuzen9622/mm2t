#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MM2TSpeakerExtractor MM2TSpeakerExtractor;
MM2TSpeakerExtractor *mm2t_speaker_create(const char *model);
void mm2t_speaker_destroy(MM2TSpeakerExtractor *extractor);
// Writes one 192-dimensional embedding from mono 16 kHz floating point PCM.
int mm2t_speaker_embed(MM2TSpeakerExtractor *extractor, const float *samples, int32_t count, float *output);

#ifdef __cplusplus
}
#endif
