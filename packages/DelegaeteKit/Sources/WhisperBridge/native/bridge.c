#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include "whisper.h"

#define BRIDGE_API __attribute__((visibility("default")))

static void discard_log(enum ggml_log_level level, const char * text, void * context) {
    (void)level;
    (void)text;
    (void)context;
}

BRIDGE_API int delegaete_whisper_abi(void) {
    return 1;
}

BRIDGE_API struct whisper_context * delegaete_whisper_open(const char * path) {
    whisper_log_set(discard_log, NULL);
    struct whisper_context_params params = whisper_context_default_params();
    params.use_gpu = true;
    return whisper_init_from_file_with_params(path, params);
}

BRIDGE_API void delegaete_whisper_close(struct whisper_context * context) {
    whisper_free(context);
}

BRIDGE_API struct whisper_vad_context * delegaete_vad_open(const char * path) {
    struct whisper_vad_context_params params = whisper_vad_default_context_params();
    params.use_gpu = false;
    params.n_threads = 1;
    return whisper_vad_init_from_file_with_params(path, params);
}

BRIDGE_API void delegaete_vad_close(struct whisper_vad_context * context) {
    whisper_vad_free(context);
}

BRIDGE_API float delegaete_vad_probability(struct whisper_vad_context * context, const float * audio, int count) {
    if (!whisper_vad_detect_speech(context, audio, count)) {
        return -1.0f;
    }
    int frames = whisper_vad_n_probs(context);
    return frames > 0 ? whisper_vad_probs(context)[frames - 1] : -1.0f;
}

BRIDGE_API int delegaete_whisper_decode(struct whisper_context * context, const float * audio, int count,
                                       char * text, int capacity, int * start_ms, int * end_ms) {
    struct whisper_full_params params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    params.language = "en";
    params.no_context = true;
    params.print_progress = false;
    params.print_realtime = false;
    params.print_timestamps = false;
    params.print_special = false;
    params.n_threads = 4;
    if (whisper_full(context, params, audio, count) != 0) {
        return -1;
    }

    int segments = whisper_full_n_segments(context);
    int bytes = 0;
    text[0] = '\0';
    *start_ms = 0;
    *end_ms = 0;
    for (int index = 0; index < segments; index++) {
        if (whisper_full_get_segment_no_speech_prob(context, index) > 0.75f) {
            continue;
        }
        const char * segment = whisper_full_get_segment_text(context, index);
        size_t segment_bytes = strlen(segment);
        if (segment_bytes == 0 || segment_bytes >= (size_t)(capacity - bytes)) {
            continue;
        }
        if (bytes == 0) {
            *start_ms = (int)whisper_full_get_segment_t0(context, index) * 10;
        }
        *end_ms = (int)whisper_full_get_segment_t1(context, index) * 10;
        memcpy(text + bytes, segment, segment_bytes);
        bytes += (int)segment_bytes;
        text[bytes] = '\0';
    }
    return bytes;
}
