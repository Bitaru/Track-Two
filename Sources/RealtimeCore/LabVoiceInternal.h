#pragma once
#include "LabVoice.h"

// A staged render holds callback ownership until finish. The sink must finish
// after its own final route and fault checks, whether it keeps or clears audio.
int32_t lab_voice_render_begin(LabVoice *, float *, uint32_t, uint32_t);
void lab_voice_render_finish(LabVoice *, int, uint64_t, double, uint64_t);
