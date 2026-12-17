#include <stdio.h>
#include <assert.h>
#include "ogg_bridge.h"
// Generates no fixture: verifies graceful failure on missing/corrupt input.
// Real decode is verified in CI/dev with a generated tone if ffmpeg present (see README).
int main(void) {
    int ch = 0, sr = 0; long frames = 0;
    float *p = cp_decode_ogg("/nonexistent/nope.ogg", &ch, &sr, &frames);
    assert(p == NULL);
    printf("ogg bridge: missing-file handled cleanly\n");
    return 0;
}
