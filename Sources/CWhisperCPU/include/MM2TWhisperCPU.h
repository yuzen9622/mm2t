#pragma once
#include <stdbool.h>
#include <stdint.h>

// Keep whisper.cpp's private ggml headers out of the Swift module that also uses llama.cpp.
typedef struct mm2t_whisper_model MM2TWhisperModel;
typedef struct mm2t_whisper MM2TWhisperContext;
typedef bool (*MM2TWhisperAbort)(void *state);

// The weights, loaded once. Free it only after every decoder made from it.
MM2TWhisperModel *mm2t_whisper_model_load(const char *path, bool gpu);
void mm2t_whisper_model_free(MM2TWhisperModel *model);

// A decoder with its own working state, so two decoders of one model can run at the same time.
// `vad_path` may be NULL. Times below are in centiseconds of the PCM passed to decode.
MM2TWhisperContext *mm2t_whisper_load(MM2TWhisperModel *model, const char *vad_path);
void mm2t_whisper_free(MM2TWhisperContext *context);
// With `vad`, only the speech the VAD model finds is decoded; 0 segments means no speech.
int mm2t_whisper_decode(MM2TWhisperContext *context, const float *pcm, int count, const char *language,
                        const char *prompt, bool vad, MM2TWhisperAbort abort, void *state);
const char *mm2t_whisper_segment(MM2TWhisperContext *context, int index, int64_t *start, int64_t *end);
int mm2t_whisper_token_count(MM2TWhisperContext *context, int segment);
const char *mm2t_whisper_token(MM2TWhisperContext *context, int segment, int index, int64_t *start, int64_t *end);
