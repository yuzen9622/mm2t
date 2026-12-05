#include "MM2TWhisperCPU.h"
#include <whisper/whisper.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

// One stretch of speech copied into the decoded buffer: where it sits there and in the caller's PCM.
typedef struct { int packed, original, count; } Span;

struct mm2t_whisper_model {
    struct whisper_context *whisper;
    struct mm2t_whisper_model *next;
};

struct mm2t_whisper {
    struct whisper_context *whisper;
    struct whisper_state *state;
    struct whisper_vad_context *vad;
    Span *spans;
    int span_count;
    struct mm2t_whisper *next;
};

// ggml's Metal device asserts at exit while a model still holds GPU buffers, and the app keeps
// its recognizer for its whole life. ggml registers its device teardown when the first model
// loads, so a handler registered after that load runs before it.
static pthread_mutex_t live_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t live_once = PTHREAD_ONCE_INIT;
static struct mm2t_whisper_model *live_models;
static struct mm2t_whisper *live_decoders;

static void release_decoder(struct mm2t_whisper *context) {
    if (context->state) whisper_free_state(context->state);
    if (context->vad) whisper_vad_free(context->vad);
    context->state = NULL;
    context->vad = NULL;
}

static void release_live(void) {
    pthread_mutex_lock(&live_lock);
    for (struct mm2t_whisper *context = live_decoders; context; context = context->next) release_decoder(context);
    for (struct mm2t_whisper_model *model = live_models; model; model = model->next) {
        if (model->whisper) whisper_free(model->whisper);
        model->whisper = NULL;
    }
    pthread_mutex_unlock(&live_lock);
}

static void register_exit(void) { atexit(release_live); }

static void quiet(enum ggml_log_level level, const char *text, void *data) {}

MM2TWhisperModel *mm2t_whisper_model_load(const char *path, bool gpu) {
    whisper_log_set(quiet, NULL);
    struct whisper_context_params options = whisper_context_default_params();
    options.use_gpu = gpu;
    options.flash_attn = gpu;
    struct whisper_context *whisper = whisper_init_from_file_with_params_no_state(path, options);
    if (!whisper) return NULL;
    pthread_once(&live_once, register_exit);
    struct mm2t_whisper_model *model = calloc(1, sizeof *model);
    model->whisper = whisper;
    pthread_mutex_lock(&live_lock);
    model->next = live_models;
    live_models = model;
    pthread_mutex_unlock(&live_lock);
    return model;
}

void mm2t_whisper_model_free(MM2TWhisperModel *model) {
    pthread_mutex_lock(&live_lock);
    for (struct mm2t_whisper_model **link = &live_models; *link; link = &(*link)->next) {
        if (*link == model) { *link = model->next; break; }
    }
    pthread_mutex_unlock(&live_lock);
    if (model->whisper) whisper_free(model->whisper);
    free(model);
}

MM2TWhisperContext *mm2t_whisper_load(MM2TWhisperModel *model, const char *vad_path) {
    if (!model->whisper) return NULL;
    struct whisper_state *state = whisper_init_state(model->whisper);
    if (!state) return NULL;
    struct whisper_vad_context *vad = NULL;
    if (vad_path) {
        struct whisper_vad_context_params vad_options = whisper_vad_default_context_params();
        vad_options.use_gpu = false;
        vad = whisper_vad_init_from_file_with_params(vad_path, vad_options);
        if (!vad) { whisper_free_state(state); return NULL; }
    }
    struct mm2t_whisper *context = calloc(1, sizeof *context);
    context->whisper = model->whisper;
    context->state = state;
    context->vad = vad;
    pthread_mutex_lock(&live_lock);
    context->next = live_decoders;
    live_decoders = context;
    pthread_mutex_unlock(&live_lock);
    return context;
}

void mm2t_whisper_free(MM2TWhisperContext *context) {
    pthread_mutex_lock(&live_lock);
    for (struct mm2t_whisper **link = &live_decoders; *link; link = &(*link)->next) {
        if (*link == context) { *link = context->next; break; }
    }
    pthread_mutex_unlock(&live_lock);
    release_decoder(context);
    free(context->spans);
    free(context);
}

// Silence between two stretches keeps Whisper from running their words together.
static const int gap = 1600;

// Use each channel independently so one voice cannot mask the other at a cut.
int mm2t_whisper_pause(MM2TWhisperContext *context, const float *mic, const float *remote, int count, int earliest) {
    if (!context->vad || earliest < 0 || count <= earliest) return -1;
    const int frame = 160;  // 10 ms, matching whisper.cpp's VAD timestamps.
    int frames = count / frame;
    unsigned char *speech = calloc(frames, 1);
    if (!speech) return -1;
    const float *tracks[] = {mic, remote};
    struct whisper_vad_params params = whisper_vad_default_params();
    params.min_speech_duration_ms = 100;
    params.min_silence_duration_ms = 200;
    params.speech_pad_ms = 80;
    for (int track = 0; track < 2; track++) {
        struct whisper_vad_segments *spans = whisper_vad_segments_from_samples(context->vad, params, tracks[track], count);
        if (!spans) { free(speech); return -1; }
        for (int i = 0; i < whisper_vad_segments_n_segments(spans); i++) {
            int start = (int)whisper_vad_segments_get_segment_t0(spans, i);
            int end = (int)whisper_vad_segments_get_segment_t1(spans, i) + 1;
            if (start < 0) start = 0;
            if (end > frames) end = frames;
            if (end > start) memset(speech + start, 1, end - start);
        }
        whisper_vad_free_segments(spans);
    }
    int quiet = 0, cut = -1;
    for (int i = earliest / frame; i < frames; i++) {
        quiet = speech[i] ? 0 : quiet + 1;
        if (quiet == 30) { cut = (i + 1 - quiet / 2) * frame; break; }
    }
    free(speech);
    return cut;
}

// Copies only the speech into a new buffer and records where each stretch came from.
// Returns NULL when there is no speech.
static float *pack_speech(MM2TWhisperContext *context, const float *pcm, int count, int *packed_count, bool recording) {
    struct whisper_vad_params options = whisper_vad_default_params();
    // Preserve brief interjections and more of their consonants in a meeting turn.
    if (recording) {
        options.threshold = 0.35f;
        options.min_speech_duration_ms = 100;
        options.min_silence_duration_ms = 400;
        options.speech_pad_ms = 300;
    } else {
        options.min_silence_duration_ms = 300;
        options.speech_pad_ms = 200;
    }
    struct whisper_vad_segments *segments = whisper_vad_segments_from_samples(context->vad, options, pcm, count);
    if (!segments) return NULL;
    int n = whisper_vad_segments_n_segments(segments);
    free(context->spans);
    context->spans = calloc(n > 0 ? n : 1, sizeof(Span));
    context->span_count = 0;
    int total = 0;
    for (int i = 0; i < n; i++) {
        // VAD times are centiseconds.
        int from = (int)(whisper_vad_segments_get_segment_t0(segments, i) * 160);
        int until = (int)(whisper_vad_segments_get_segment_t1(segments, i) * 160);
        if (from < 0) from = 0;
        if (until > count) until = count;
        if (until <= from) continue;
        if (context->span_count > 0) total += gap;
        context->spans[context->span_count++] = (Span){ total, from, until - from };
        total += until - from;
    }
    whisper_vad_free_segments(segments);
    if (context->span_count == 0) return NULL;
    float *packed = calloc(total, sizeof(float));
    for (int i = 0; i < context->span_count; i++) {
        Span span = context->spans[i];
        memcpy(packed + span.packed, pcm + span.original, span.count * sizeof(float));
    }
    *packed_count = total;
    return packed;
}

static int64_t original_time(MM2TWhisperContext *context, int64_t centiseconds) {
    if (context->span_count == 0) return centiseconds;
    int sample = (int)(centiseconds * 160);
    Span span = context->spans[0];
    for (int i = 1; i < context->span_count && context->spans[i].packed <= sample; i++) span = context->spans[i];
    int offset = sample - span.packed;
    if (offset < 0) offset = 0;
    if (offset > span.count) offset = span.count;
    return (span.original + offset) / 160;
}

int mm2t_whisper_decode(MM2TWhisperContext *context, const float *pcm, int count, const char *language,
                        const char *prompt, bool vad, bool recording, MM2TWhisperAbort abort, void *state) {
    if (!context->state) return -1;
    context->span_count = 0;
    const float *input = pcm;
    float *packed = NULL;
    if (vad && context->vad) {
        int start = 0, end = count;
        if (recording) {
            // Do not let leading digital silence absorb the first word's timestamp.
            // Leave 300 ms on each side and retain offsets on the recording timeline.
            int first = 0, last = count;
            while (first < last && pcm[first] >= -0.001f && pcm[first] <= 0.001f) first++;
            while (last > first && pcm[last - 1] >= -0.001f && pcm[last - 1] <= 0.001f) last--;
            if (first == last) return 0;
            if (first >= 32000) start = (first / 800) * 800 - 4800;
            if (count - last >= 32000) end = ((last + 799) / 800) * 800 + 4800;
        }
        packed = pack_speech(context, pcm + start, end - start, &count, recording);
        if (!packed) return 0;
        for (int i = 0; i < context->span_count; i++) context->spans[i].original += start;
        input = packed;
    }
    // Consider alternate word sequences for meeting transcripts; keep the caption
    // decoder on its low-latency path.
    bool beam_search = recording && context->vad;
    struct whisper_full_params options = whisper_full_default_params(
        beam_search ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY);
    if (beam_search) options.beam_search.beam_size = 5;
    options.language = language;
    options.initial_prompt = prompt;
    options.no_context = true;
    options.token_timestamps = true;
    options.print_progress = false;
    options.print_timestamps = false;
    options.print_realtime = false;
    options.abort_callback = abort;
    options.abort_callback_user_data = state;
    int status = whisper_full_with_state(context->whisper, context->state, options, input, count);
    free(packed);
    if (status != 0) return -1;
    return whisper_full_n_segments_from_state(context->state);
}

const char *mm2t_whisper_segment(MM2TWhisperContext *context, int index, int64_t *start, int64_t *end) {
    *start = original_time(context, whisper_full_get_segment_t0_from_state(context->state, index));
    *end = original_time(context, whisper_full_get_segment_t1_from_state(context->state, index));
    return whisper_full_get_segment_text_from_state(context->state, index);
}

int mm2t_whisper_token_count(MM2TWhisperContext *context, int segment) {
    return whisper_full_n_tokens_from_state(context->state, segment);
}

const char *mm2t_whisper_token(MM2TWhisperContext *context, int segment, int index, int64_t *start, int64_t *end) {
    whisper_token_data data = whisper_full_get_token_data_from_state(context->state, segment, index);
    if (data.id >= whisper_token_eot(context->whisper)) return NULL;
    *start = original_time(context, data.t0);
    *end = original_time(context, data.t1);
    return whisper_full_get_token_text_from_state(context->whisper, context->state, segment, index);
}
