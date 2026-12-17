// OGG Vorbis decode bridge over stb_vorbis (public domain / MIT, Sean Barrett).
// Decodes a whole file to interleaved float PCM. Caller frees with cp_free.
#ifndef OGG_BRIDGE_H
#define OGG_BRIDGE_H
#ifdef __cplusplus
extern "C" {
#endif
// Returns malloc'd interleaved float samples, or NULL on failure.
float *cp_decode_ogg(const char *path, int *channels, int *sampleRate, long *frames);
void cp_free(void *p);
#ifdef __cplusplus
}
#endif
#endif
