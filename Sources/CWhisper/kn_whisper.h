// A tiny C interface to whisper.cpp, implemented in Scripts/whisper-shim/knw.c and built into
// Vendor/whisper/lib/libkeynav-whisper.dylib by Scripts/build-whisper.sh. Only these symbols are
// exported, so whisper.cpp's private copy of ggml never clashes with llama.cpp's.
#pragma once
#ifdef __cplusplus
extern "C" {
#endif

/// Loads a ggml Whisper model (GPU when available). NULL on failure.
void * knw_init(const char * model_path);
void   knw_free(void * ctx);

/// Transcribes 16 kHz mono float samples. `language` is "auto" or a code such as "en"/"zh";
/// `prompt` (may be NULL) biases spelling and script. Writes the detected language code
/// (up to 7 chars) into `lang_out` if not NULL. Returns a malloc'd UTF-8 string (free with
/// knw_free_string) or NULL on failure.
char * knw_transcribe(void * ctx, const float * samples, int n_samples, const char * language,
                      const char * prompt, int n_threads, char * lang_out);
void   knw_free_string(char * s);

#ifdef __cplusplus
}
#endif
