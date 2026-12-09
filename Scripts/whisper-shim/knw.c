// Implements Sources/CWhisper/kn_whisper.h on top of whisper.cpp.
#include "whisper.h"
#include "kn_whisper.h"
#include <stdlib.h>
#include <string.h>

static void quiet_log(enum ggml_log_level level, const char * text, void * user) {
    (void)level; (void)text; (void)user;
}

void * knw_init(const char * model_path) {
    whisper_log_set(quiet_log, NULL);
    struct whisper_context_params cp = whisper_context_default_params();
    cp.use_gpu = true;
    cp.flash_attn = true;
    return whisper_init_from_file_with_params(model_path, cp);
}

void knw_free(void * ctx) {
    if (ctx) whisper_free((struct whisper_context *)ctx);
}

/* `language` may be a comma list such as "zh,en": the language is detected but limited to those. */
static int pick_language(struct whisper_context * ctx, const float * samples, int n_samples,
                         const char * list, int n_threads) {
    if (whisper_pcm_to_mel(ctx, samples, n_samples, n_threads) != 0) return -1;
    int n = whisper_lang_max_id() + 1;
    float * probs = calloc((size_t)n, sizeof(float));
    if (!probs) return -1;
    int best = -1;
    if (whisper_lang_auto_detect(ctx, 0, n_threads, probs) >= 0) {
        char buf[64];
        strncpy(buf, list, sizeof buf - 1);
        buf[sizeof buf - 1] = 0;
        for (char * tok = strtok(buf, ","); tok; tok = strtok(NULL, ",")) {
            int id = whisper_lang_id(tok);
            if (id >= 0 && (best < 0 || probs[id] > probs[best])) best = id;
        }
    }
    free(probs);
    return best;
}

char * knw_transcribe(void * vctx, const float * samples, int n_samples, const char * language,
                      const char * prompt, int n_threads, char * lang_out) {
    struct whisper_context * ctx = (struct whisper_context *)vctx;
    if (!ctx || !samples || n_samples <= 0) return NULL;

    struct whisper_full_params p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    p.n_threads = n_threads > 0 ? n_threads : 4;
    p.initial_prompt = prompt;
    p.language = (language && *language) ? language : "auto";
    if (strchr(p.language, ',')) {
        int id = pick_language(ctx, samples, n_samples, p.language, p.n_threads);
        p.language = id >= 0 ? whisper_lang_str(id) : "auto";
        /* The prompt is a Chinese example. Given with English speech, Whisper tends to answer in
           Chinese (in effect translating), so it's only used when the speech is Chinese. */
        if (strcmp(p.language, "zh") != 0) p.initial_prompt = NULL;
    }
    p.detect_language = false;      // with language "auto", whisper detects it and still transcribes
    p.translate = false;
    p.no_timestamps = true;
    p.single_segment = false;
    p.print_progress = false;
    p.print_realtime = false;
    p.print_special = false;
    p.print_timestamps = false;
    p.suppress_blank = true;

    if (whisper_full(ctx, p, samples, n_samples) != 0) return NULL;

    size_t cap = 256, len = 0;
    char * out = malloc(cap);
    if (!out) return NULL;
    out[0] = 0;
    int n = whisper_full_n_segments(ctx);
    for (int i = 0; i < n; i++) {
        const char * t = whisper_full_get_segment_text(ctx, i);
        size_t tl = t ? strlen(t) : 0;
        if (len + tl + 1 > cap) {
            while (len + tl + 1 > cap) cap *= 2;
            char * grown = realloc(out, cap);
            if (!grown) { free(out); return NULL; }
            out = grown;
        }
        if (tl) { memcpy(out + len, t, tl); len += tl; out[len] = 0; }
    }
    if (lang_out) {
        const char * code = whisper_lang_str(whisper_full_lang_id(ctx));
        strncpy(lang_out, code ? code : "", 7);
        lang_out[7] = 0;
    }
    return out;
}

void knw_free_string(char * s) { free(s); }
