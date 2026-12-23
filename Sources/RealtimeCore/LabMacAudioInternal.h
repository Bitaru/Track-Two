#pragma once
#include "include/LabVoice.h"

int32_t lab_voice_stream_prepare_pair(LabVoice *a, LabVoice *b, double rate);
int32_t lab_voice_stream_active(const LabVoice *lane);
void lab_voice_stream_push(LabVoice *lane, const float *left, const float *right, uint32_t stride, uint32_t frames);
void lab_voice_stream_stop(LabVoice *lane);
