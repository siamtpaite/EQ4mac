#ifndef EQCORE_H
#define EQCORE_H

#include <CoreAudio/CoreAudio.h>
#include <stdint.h>

/* One second-order filter, normalised so that a0 = 1. */
typedef struct { double b0, b1, b2, a1, a2; } EQBiquad;

enum { EQ_MODE_STEREO = 0, EQ_MODE_LEFT_RIGHT = 1, EQ_MODE_MID_SIDE = 2 };
/* Play everything, only left (or mid), or only right (or side). Ignored in stereo mode. */
enum { EQ_LISTEN_BOTH = 0, EQ_LISTEN_FIRST = 1, EQ_LISTEN_SECOND = 2 };

typedef struct EQEngine EQEngine;

/* Evens out loudness: lifts quiet sound, turns down loud sound, leaves the middle
 * alone. Levels are loudness in dB below full scale, measured as in ITU BS.1770
 * (the scale film and streaming loudness use). */
typedef struct {
    double quietBelow;   /* sound quieter than this is lifted */
    double loudAbove;    /* sound louder than this is turned down */
    double liftRatio;    /* 2 = halve the distance to quietBelow, 1 = off */
    double cutRatio;     /* 3 = keep a third of the excess over loudAbove */
    double maxLift;      /* dB */
    double floor;        /* nothing below this is lifted, so hiss stays put */
} EQCompressor;

#pragma clang assume_nonnull begin

/* ---- control thread ---------------------------------------------------- */
EQEngine * _Nullable eq_engine_create(double sampleRate);
void eq_engine_destroy(EQEngine *engine); /* only after audio has stopped */

/* Publishes a new filter setup. The audio thread picks it up and crossfades.
 * `a` drives left (or mid), `b` drives right (or side). Stereo mode ignores `b`.
 * `voice` filters only the centre (what left and right share); count 0 = off.
 * Returns 0 on success. */
int eq_engine_set_plan(EQEngine *engine,
                       const EQBiquad *a, int countA,
                       const EQBiquad *b, int countB,
                       int mode, int listen, double preampLinear, int bypass, int autoGain,
                       const EQCompressor * _Nullable compressor, /* NULL = off */
                       const EQBiquad * _Nullable voice, int countVoice);

typedef struct {
    float inputPeak;       /* largest input sample since last read */
    float outputPeak;      /* largest output sample since last read */
    float limiterGain;     /* smallest limiter gain since last read, 1 = idle */
    float autoGain;        /* current loudness compensation, 1 = none */
    float compressorDB;    /* current compressor gain, 0 = none */
    uint64_t frames;       /* total frames processed */
} EQStats;

EQStats eq_engine_take_stats(EQEngine *engine);

/* Copies the newest `count` mono samples. which: 0 = before EQ, 1 = after. */
void eq_engine_read_scope(EQEngine *engine, int which, float *destination, int count);

/* ---- audio thread ------------------------------------------------------ */
/* In-place safe. Output lags input by eq_engine_latency_frames(). */
void eq_engine_process(EQEngine *engine,
                       const float *inL, const float *inR,
                       float *outL, float *outR, int frames);
int eq_engine_latency_frames(const EQEngine *engine);

/* ---- Core Audio glue --------------------------------------------------- */
typedef struct {
    EQEngine *engine;
    int inputFirstChannel;  /* flattened input channel where the captured stereo pair starts */
    int outputLeftChannel;  /* flattened output channel for left */
    int outputRightChannel; /* -1 for a mono device */
    int silentOutput;       /* 1 = process but write silence (used by the self-test) */
} EQIOContext;

OSStatus eq_io_proc(AudioObjectID device, const AudioTimeStamp *now,
                    const AudioBufferList *input, const AudioTimeStamp *inputTime,
                    AudioBufferList *output, const AudioTimeStamp *outputTime,
                    void * _Nullable clientData);

/* Turns off every input stream of `device` for this IOProc except the last
 * `keep`, so a headset microphone on the output device is never opened. */
OSStatus eq_keep_last_input_streams(AudioObjectID device, AudioDeviceIOProcID _Nonnull proc, int keep);

#pragma clang assume_nonnull end

#endif
