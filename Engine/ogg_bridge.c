#include "ogg_bridge.h"
#include <stdlib.h>
#include <string.h>

// stb_vorbis declarations (subset we use)
typedef struct stb_vorbis stb_vorbis;
typedef struct { unsigned int sample_rate; int channels; unsigned int setup_memory_required; unsigned int setup_temp_memory_required; unsigned int temp_memory_required; int max_frame_size; } stb_vorbis_info;
extern stb_vorbis *stb_vorbis_open_filename(const char *filename, int *error, const void *alloc);
extern stb_vorbis_info stb_vorbis_get_info(stb_vorbis *f);
extern float stb_vorbis_stream_length_in_seconds(stb_vorbis *f);
extern int stb_vorbis_get_samples_float_interleaved(stb_vorbis *f, int channels, float *buffer, int num_floats);
extern void stb_vorbis_close(stb_vorbis *f);

float *cp_decode_ogg(const char *path, int *channels, int *sampleRate, long *frames) {
    int err = 0;
    stb_vorbis *v = stb_vorbis_open_filename(path, &err, NULL);
    if (!v) return NULL;
    stb_vorbis_info info = stb_vorbis_get_info(v);
    float secs = stb_vorbis_stream_length_in_seconds(v);
    long cap = (long)(secs * info.sample_rate) + info.sample_rate; // +1s slack
    if (cap <= 0) cap = info.sample_rate * 60;
    float *buf = malloc(sizeof(float) * cap * info.channels);
    if (!buf) { stb_vorbis_close(v); return NULL; }
    long total = 0;
    for (;;) {
        if (total >= cap) {
            cap *= 2;
            float *nb = realloc(buf, sizeof(float) * cap * info.channels);
            if (!nb) { free(buf); stb_vorbis_close(v); return NULL; }
            buf = nb;
        }
        int want = (int)((cap - total) * info.channels);
        int got = stb_vorbis_get_samples_float_interleaved(v, info.channels, buf + total * info.channels, want);
        if (got <= 0) break;
        total += got;
    }
    stb_vorbis_close(v);
    *channels = info.channels; *sampleRate = (int)info.sample_rate; *frames = total;
    return buf;
}
void cp_free(void *p) { free(p); }
