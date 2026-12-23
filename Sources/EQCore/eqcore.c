#include "eqcore.h"

#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define CHUNK 256
#define SCOPE_SIZE 16384          /* power of two */
#define MAX_SECTIONS 128
#define MAX_LOOKAHEAD 1024
#define CROSSFADE_SECONDS 0.040
#define LOOKAHEAD_SECONDS 0.0015
#define RELEASE_SECONDS 0.080
#define CEILING 0.98855309        /* -0.1 dBFS */
#define LOUDNESS_SECONDS 0.030    /* window the compressor measures over */
#define COMP_DOWN_SECONDS 0.010   /* react fast to a sudden bang */
#define COMP_RECOVER_SECONDS 0.200 /* undo a cut quickly, so the next line isn't lost */
#define COMP_UP_SECONDS 0.600     /* add lift slowly, so it doesn't pump */
#define COMP_IDLE_SECONDS 2.0     /* drift during near-silence */
#define GATE_FADE_DB 10.0
#define KNEE_DB 6.0

typedef struct {
    /* 0 = left/mid, 1 = right/side, 2 = voice boost (centre only). NULL = none. */
    vDSP_biquad_SetupD setup[3];
    int sections[3];
    double delay[3][2 * MAX_SECTIONS + 2];
    int mode, listen;
    double preamp;
    int bypass;
    int autoGain;
    int compress;
    EQCompressor compressor;
} Plan;

struct EQEngine {
    double sampleRate;

    /* hand-over between control and audio threads */
    _Atomic(Plan *) pending;
    _Atomic(Plan *) retired;

    /* audio thread only */
    Plan *current;
    Plan *previous;               /* non-NULL while crossfading */
    int fadePosition, fadeLength;

    /* loudness compensation */
    double inputPower, outputPower, compensation;
    double powerCoefficient, compensationCoefficient;

    /* compressor: loudness weighting filters, detector and current gain */
    EQBiquad weighting[2];
    double weightingState[2][2][2]; /* channel, stage, memory */
    double loudnessPower, loudnessCoefficient;
    double compressorDB, downCoefficient, recoverCoefficient, upCoefficient, idleCoefficient;

    /* look-ahead peak limiter */
    int lookahead;
    double delayLine[2][MAX_LOOKAHEAD];
    double average[MAX_LOOKAHEAD];
    double averageSum;
    double minValue[MAX_LOOKAHEAD];
    uint64_t minIndex[MAX_LOOKAHEAD];
    int minHead, minCount;
    int position;
    uint64_t sampleCounter;
    double released, releaseCoefficient;

    /* analyzer taps */
    _Atomic float scope[2][SCOPE_SIZE];
    _Atomic uint64_t scopeWrite;

    /* meters */
    _Atomic float inputPeak, outputPeak, limiterGain, autoGainNow, compressorNow;
    _Atomic uint64_t frames;
};

static void plan_free(Plan *plan) {
    if (!plan) return;
    for (int c = 0; c < 3; c++)
        if (plan->setup[c]) vDSP_biquad_DestroySetupD(plan->setup[c]);
    free(plan);
}

/* The two BS.1770 "K-weighting" filters: a treble shelf and a rumble cut. */
static void make_weighting(EQBiquad out[2], double sampleRate) {
    double k = tan(M_PI * 1681.974450955533 / sampleRate), q = 0.7071752369554196;
    const double vh = pow(10.0, 3.999843853973347 / 20.0), vb = pow(vh, 0.4996667741545416);
    double a0 = 1.0 + k / q + k * k;
    out[0] = (EQBiquad){ (vh + vb * k / q + k * k) / a0, 2.0 * (k * k - vh) / a0,
                         (vh - vb * k / q + k * k) / a0, 2.0 * (k * k - 1.0) / a0,
                         (1.0 - k / q + k * k) / a0 };
    k = tan(M_PI * 38.13547087602444 / sampleRate);
    q = 0.5003270373238773;
    a0 = 1.0 + k / q + k * k;
    out[1] = (EQBiquad){ 1.0, -2.0, 1.0, 2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0 };
}

static double smoothing(double seconds, double sampleRate) {
    return 1.0 - exp(-1.0 / (seconds * sampleRate));
}

EQEngine *eq_engine_create(double sampleRate) {
    if (!(sampleRate > 0)) return NULL;
    EQEngine *e = calloc(1, sizeof(EQEngine));
    if (!e) return NULL;
    e->sampleRate = sampleRate;
    e->fadeLength = (int)(sampleRate * CROSSFADE_SECONDS);
    if (e->fadeLength < 1) e->fadeLength = 1;
    e->lookahead = (int)(sampleRate * LOOKAHEAD_SECONDS);
    if (e->lookahead < 1) e->lookahead = 1;
    if (e->lookahead > MAX_LOOKAHEAD) e->lookahead = MAX_LOOKAHEAD;
    for (int i = 0; i < e->lookahead; i++) e->average[i] = 1.0;
    e->averageSum = e->lookahead;
    e->released = 1.0;
    e->releaseCoefficient = 1.0 - exp(-1.0 / (RELEASE_SECONDS * sampleRate));
    e->compensation = 1.0;
    e->powerCoefficient = 1.0 - exp(-1.0 / (0.400 * sampleRate));
    e->compensationCoefficient = 1.0 - exp(-1.0 / (0.200 * sampleRate));
    make_weighting(e->weighting, sampleRate);
    e->loudnessCoefficient = smoothing(LOUDNESS_SECONDS, sampleRate);
    e->downCoefficient = smoothing(COMP_DOWN_SECONDS, sampleRate);
    e->recoverCoefficient = smoothing(COMP_RECOVER_SECONDS, sampleRate);
    e->upCoefficient = smoothing(COMP_UP_SECONDS, sampleRate);
    e->idleCoefficient = smoothing(COMP_IDLE_SECONDS, sampleRate);
    atomic_init(&e->limiterGain, 1.0f);
    atomic_init(&e->autoGainNow, 1.0f);
    return e;
}

void eq_engine_destroy(EQEngine *e) {
    if (!e) return;
    plan_free(atomic_exchange(&e->pending, NULL));
    plan_free(atomic_exchange(&e->retired, NULL));
    plan_free(e->current);
    plan_free(e->previous);
    free(e);
}

static int plan_set_channel(Plan *plan, int channel, const EQBiquad *filters, int count) {
    if (count <= 0) return 0;
    if (count > MAX_SECTIONS || !filters) return -1;
    double coefficients[5 * MAX_SECTIONS];
    for (int i = 0; i < count; i++) {
        const EQBiquad f = filters[i];
        if (!isfinite(f.b0) || !isfinite(f.b1) || !isfinite(f.b2) || !isfinite(f.a1) || !isfinite(f.a2))
            return -1;
        /* refuse unstable filters */
        if (!(fabs(f.a2) < 1.0 && fabs(f.a1) < 1.0 + f.a2)) return -1;
        coefficients[5 * i + 0] = f.b0;
        coefficients[5 * i + 1] = f.b1;
        coefficients[5 * i + 2] = f.b2;
        coefficients[5 * i + 3] = f.a1;
        coefficients[5 * i + 4] = f.a2;
    }
    plan->setup[channel] = vDSP_biquad_CreateSetupD(coefficients, (vDSP_Length)count);
    if (!plan->setup[channel]) return -1;
    plan->sections[channel] = count;
    return 0;
}

int eq_engine_set_plan(EQEngine *e, const EQBiquad *a, int countA, const EQBiquad *b, int countB,
                       int mode, int listen, double preampLinear, int bypass, int autoGain,
                       const EQCompressor *compressor,
                       const EQBiquad *voice, int countVoice) {
    plan_free(atomic_exchange(&e->retired, NULL));
    Plan *plan = calloc(1, sizeof(Plan));
    if (!plan) return -1;
    if (mode == EQ_MODE_STEREO) { b = a; countB = countA; }
    plan->mode = mode;
    plan->listen = mode == EQ_MODE_STEREO ? EQ_LISTEN_BOTH : listen;
    plan->preamp = isfinite(preampLinear) ? preampLinear : 1.0;
    plan->bypass = bypass;
    plan->autoGain = autoGain;
    if (compressor) {
        plan->compress = 1;
        plan->compressor = *compressor;
    }
    if (plan_set_channel(plan, 0, a, countA) || plan_set_channel(plan, 1, b, countB)
        || plan_set_channel(plan, 2, voice, countVoice)) {
        plan_free(plan);
        return -1;
    }
    /* If the audio thread never picked up the last one, it is ours to free. */
    plan_free(atomic_exchange(&e->pending, plan));
    return 0;
}

static void adopt_pending(EQEngine *e) {
    if (e->previous) return;                               /* still fading */
    if (atomic_load(&e->retired)) return;                  /* nowhere to put the old one yet */
    Plan *next = atomic_exchange(&e->pending, NULL);
    if (!next) return;
    Plan *old = e->current;
    e->current = next;
    if (!old) return;
    /* carry filter memory across when the shape of the chain is unchanged */
    if (old->mode == next->mode && old->bypass == next->bypass)
        for (int c = 0; c < 3; c++)
            if (old->sections[c] == next->sections[c])
                memcpy(next->delay[c], old->delay[c],
                       sizeof(double) * (size_t)(2 * next->sections[c] + 2));
    e->previous = old;
    e->fadePosition = 0;
}

static void run_channel(Plan *plan, int channel, const double *in, double *out, int n) {
    if (plan->setup[channel])
        vDSP_biquadD(plan->setup[channel], plan->delay[channel], in, 1, out, 1, (vDSP_Length)n);
    else
        memcpy(out, in, sizeof(double) * (size_t)n);
}

static void run_plan(Plan *plan, const double *inL, const double *inR,
                     double *outL, double *outR, int n) {
    if (!plan || plan->bypass) {
        memcpy(outL, inL, sizeof(double) * (size_t)n);
        memcpy(outR, inR, sizeof(double) * (size_t)n);
        return;
    }
    double x0[CHUNK], x1[CHUNK], y0[CHUNK], y1[CHUNK];
    const int midSide = plan->mode == EQ_MODE_MID_SIDE;
    for (int i = 0; i < n; i++) {
        const double l = inL[i] * plan->preamp, r = inR[i] * plan->preamp;
        x0[i] = midSide ? 0.5 * (l + r) : l;
        x1[i] = midSide ? 0.5 * (l - r) : r;
    }
    run_channel(plan, 0, x0, y0, n);
    run_channel(plan, 1, x1, y1, n);
    for (int i = 0; i < n; i++) {
        outL[i] = midSide ? y0[i] + y1[i] : y0[i];
        outR[i] = midSide ? y0[i] - y1[i] : y1[i];
    }
    if (plan->setup[2]) {
        /* Voice boost works on what both speakers share, whatever mode the EQ is in. */
        for (int i = 0; i < n; i++) {
            x0[i] = 0.5 * (outL[i] + outR[i]);
            x1[i] = 0.5 * (outL[i] - outR[i]);
        }
        run_channel(plan, 2, x0, y0, n);
        for (int i = 0; i < n; i++) {
            outL[i] = y0[i] + x1[i];
            outR[i] = y0[i] - x1[i];
        }
    }
    if (plan->listen == EQ_LISTEN_BOTH) return;
    /* last, so nothing above can leak the muted part back in */
    const int first = plan->listen == EQ_LISTEN_FIRST;
    for (int i = 0; i < n; i++) {
        if (midSide) {
            const double part = 0.5 * (first ? outL[i] + outR[i] : outL[i] - outR[i]);
            outL[i] = part;
            outR[i] = first ? part : -part;
        } else if (first) {
            outR[i] = 0;
        } else {
            outL[i] = 0;
        }
    }
}

static void limit_frame(EQEngine *e, double *l, double *r) {
    const int length = e->lookahead;
    const uint64_t now = e->sampleCounter++;
    const double peak = fmax(fabs(*l), fabs(*r));
    const double required = peak > CEILING ? CEILING / peak : 1.0;

    /* smallest required gain over the last `length` samples */
    if (e->minCount && e->minIndex[e->minHead] + (uint64_t)length <= now) {
        e->minHead = (e->minHead + 1) % length;
        e->minCount--;
    }
    while (e->minCount && e->minValue[(e->minHead + e->minCount - 1) % length] >= required)
        e->minCount--;
    const int tail = (e->minHead + e->minCount) % length;
    e->minValue[tail] = required;
    e->minIndex[tail] = now;
    e->minCount++;
    const double held = e->minValue[e->minHead];

    /* instant down, slow back up, then smoothed over the look-ahead window */
    const double rising = e->released + (1.0 - e->released) * e->releaseCoefficient;
    e->released = held < rising ? held : rising;
    e->averageSum += e->released - e->average[e->position];
    e->average[e->position] = e->released;

    e->delayLine[0][e->position] = *l;
    e->delayLine[1][e->position] = *r;
    e->position = (e->position + 1) % length;

    const double gain = fmin(1.0, e->averageSum / length);
    *l = fmax(-CEILING, fmin(CEILING, e->delayLine[0][e->position] * gain));
    *r = fmax(-CEILING, fmin(CEILING, e->delayLine[1][e->position] * gain));

    if ((float)gain < atomic_load_explicit(&e->limiterGain, memory_order_relaxed))
        atomic_store_explicit(&e->limiterGain, (float)gain, memory_order_relaxed);
}

/* How far past a threshold, rounded off so there's no audible corner. */
static double past(double amount) {
    if (amount <= -KNEE_DB / 2) return 0;
    if (amount >= KNEE_DB / 2) return amount;
    const double x = amount + KNEE_DB / 2;
    return x * x / (2 * KNEE_DB);
}

static double weighted(EQEngine *e, int channel, double x) {
    for (int stage = 0; stage < 2; stage++) {
        const EQBiquad *f = &e->weighting[stage];
        double *z = e->weightingState[channel][stage];
        const double y = f->b0 * x + z[0];
        z[0] = f->b1 * x - f->a1 * y + z[1];
        z[1] = f->b2 * x - f->a2 * y;
        x = y;
    }
    return x;
}

/* One gain for both channels, so the stereo picture doesn't move. */
static void compress_frame(EQEngine *e, const EQCompressor *c, double *l, double *r) {
    const double wl = weighted(e, 0, *l), wr = weighted(e, 1, *r);
    e->loudnessPower += (wl * wl + wr * wr - e->loudnessPower) * e->loudnessCoefficient;
    if (e->loudnessPower < 1e-20) e->loudnessPower = 0; /* avoid very slow tiny numbers */

    double target = 0, coefficient = 0;
    int quiet = 0;
    if (c) {
        const double level = -0.691 + 10.0 * log10(e->loudnessPower + 1e-20);
        const double open = fmax(0.0, fmin(1.0, (level - c->floor) / GATE_FADE_DB));
        const double lift = fmin(c->maxLift, past(c->quietBelow - level) * (1.0 - 1.0 / c->liftRatio));
        const double cut = past(level - c->loudAbove) * (1.0 - 1.0 / c->cutRatio);
        target = lift * open - cut;
        quiet = open < 1.0;
    } else if (e->compressorDB == 0) {
        return;
    }
    /* In a pause, hold on and drift. Otherwise drop fast, undo a cut quickly and
     * add lift slowly. */
    coefficient = quiet ? e->idleCoefficient
                : target < e->compressorDB ? e->downCoefficient
                : e->compressorDB < 0 ? e->recoverCoefficient : e->upCoefficient;
    e->compressorDB += (target - e->compressorDB) * coefficient;
    if (!c && fabs(e->compressorDB) < 0.001) e->compressorDB = 0;

    const double gain = pow(10.0, e->compressorDB / 20.0);
    *l *= gain;
    *r *= gain;
}

static void raise_peak(_Atomic float *meter, float value) {
    if (value > atomic_load_explicit(meter, memory_order_relaxed))
        atomic_store_explicit(meter, value, memory_order_relaxed);
}

static void process_chunk(EQEngine *e, const float *inL, const float *inR,
                          float *outL, float *outR, int n) {
    double dryL[CHUNK], dryR[CHUNK], wetL[CHUNK], wetR[CHUNK];
    float inputPeak = 0, outputPeak = 0;

    for (int i = 0; i < n; i++) {
        /* a single NaN would stay inside the filters forever */
        dryL[i] = isfinite(inL[i]) ? inL[i] : 0;
        dryR[i] = isfinite(inR[i]) ? inR[i] : 0;
        inputPeak = fmaxf(inputPeak, (float)fmax(fabs(dryL[i]), fabs(dryR[i])));
    }

    adopt_pending(e);
    run_plan(e->current, dryL, dryR, wetL, wetR, n);

    if (e->previous) {
        double oldL[CHUNK], oldR[CHUNK];
        run_plan(e->previous, dryL, dryR, oldL, oldR, n);
        for (int i = 0; i < n; i++) {
            double t = (double)e->fadePosition / e->fadeLength;
            if (t > 1) t = 1; else e->fadePosition++;
            wetL[i] = oldL[i] + (wetL[i] - oldL[i]) * t;
            wetR[i] = oldR[i] + (wetR[i] - oldR[i]) * t;
        }
        if (e->fadePosition >= e->fadeLength) {
            atomic_store(&e->retired, e->previous);        /* freed by control thread */
            e->previous = NULL;
        }
    }

    const int compensate = e->current && e->current->autoGain && !e->current->bypass;
    /* muting a side mustn't make auto-gain turn the other one up */
    const int soloed = e->current && e->current->listen && !e->current->bypass;
    const uint64_t write = atomic_load_explicit(&e->scopeWrite, memory_order_relaxed);
    const EQCompressor *compressor =
        e->current && e->current->compress && !e->current->bypass ? &e->current->compressor : NULL;

    for (int i = 0; i < n; i++) {
        const double in = 0.5 * (dryL[i] * dryL[i] + dryR[i] * dryR[i]);
        const double out = 0.5 * (wetL[i] * wetL[i] + wetR[i] * wetR[i]);
        if (in > 1e-7 && !soloed) {                        /* hold during silence */
            e->inputPower += (in - e->inputPower) * e->powerCoefficient;
            e->outputPower += (out - e->outputPower) * e->powerCoefficient;
        }
        double target = 1.0;
        if (compensate && e->outputPower > 1e-9 && e->inputPower > 1e-9)
            target = fmax(0.125, fmin(1.0, sqrt(e->inputPower / e->outputPower)));
        e->compensation += (target - e->compensation) * e->compensationCoefficient;

        double l = wetL[i] * e->compensation, r = wetR[i] * e->compensation;
        if (!isfinite(l) || !isfinite(r)) {
            l = r = 0;
            if (e->current) memset(e->current->delay, 0, sizeof(e->current->delay));
        }
        compress_frame(e, compressor, &l, &r);
        limit_frame(e, &l, &r);
        outL[i] = (float)l;
        outR[i] = (float)r;
        outputPeak = fmaxf(outputPeak, (float)fmax(fabs(l), fabs(r)));

        const size_t slot = (size_t)((write + (uint64_t)i) & (SCOPE_SIZE - 1));
        atomic_store_explicit(&e->scope[0][slot], (float)(0.5 * (dryL[i] + dryR[i])), memory_order_relaxed);
        atomic_store_explicit(&e->scope[1][slot], (float)(0.5 * (l + r)), memory_order_relaxed);
    }

    atomic_store_explicit(&e->scopeWrite, write + (uint64_t)n, memory_order_release);
    atomic_store_explicit(&e->autoGainNow, (float)e->compensation, memory_order_relaxed);
    atomic_store_explicit(&e->compressorNow, (float)e->compressorDB, memory_order_relaxed);
    raise_peak(&e->inputPeak, inputPeak);
    raise_peak(&e->outputPeak, outputPeak);
    atomic_fetch_add_explicit(&e->frames, (uint64_t)n, memory_order_relaxed);
}

void eq_engine_process(EQEngine *e, const float *inL, const float *inR,
                       float *outL, float *outR, int frames) {
    while (frames > 0) {
        const int n = frames < CHUNK ? frames : CHUNK;
        process_chunk(e, inL, inR, outL, outR, n);
        inL += n; inR += n; outL += n; outR += n; frames -= n;
    }
}

int eq_engine_latency_frames(const EQEngine *e) { return e->lookahead - 1; }

EQStats eq_engine_take_stats(EQEngine *e) {
    plan_free(atomic_exchange(&e->retired, NULL));
    EQStats s;
    s.inputPeak = atomic_exchange(&e->inputPeak, 0.0f);
    s.outputPeak = atomic_exchange(&e->outputPeak, 0.0f);
    s.limiterGain = atomic_exchange(&e->limiterGain, 1.0f);
    s.autoGain = atomic_load(&e->autoGainNow);
    s.compressorDB = atomic_load(&e->compressorNow);
    s.frames = atomic_load(&e->frames);
    return s;
}

void eq_engine_read_scope(EQEngine *e, int which, float *destination, int count) {
    if (count > SCOPE_SIZE) count = SCOPE_SIZE;
    const uint64_t end = atomic_load_explicit(&e->scopeWrite, memory_order_acquire);
    for (int i = 0; i < count; i++) {
        const uint64_t index = end - (uint64_t)count + (uint64_t)i;
        destination[i] = atomic_load_explicit(&e->scope[which ? 1 : 0][index & (SCOPE_SIZE - 1)],
                                              memory_order_relaxed);
    }
}

/* ---- Core Audio glue --------------------------------------------------- */

/* Finds channel number `channel` across all buffers. Returns NULL if absent. */
static float *find_channel(const AudioBufferList *list, int channel, int *stride, int *frames) {
    if (!list || channel < 0) return NULL;
    for (UInt32 b = 0; b < list->mNumberBuffers; b++) {
        const AudioBuffer *buffer = &list->mBuffers[b];
        const int channels = (int)buffer->mNumberChannels;
        if (channel < channels) {
            if (!buffer->mData) return NULL;
            *stride = channels;
            *frames = (int)(buffer->mDataByteSize / (sizeof(float) * (size_t)channels));
            return (float *)buffer->mData + channel;
        }
        channel -= channels;
    }
    return NULL;
}

OSStatus eq_io_proc(AudioObjectID device, const AudioTimeStamp *now,
                    const AudioBufferList *input, const AudioTimeStamp *inputTime,
                    AudioBufferList *output, const AudioTimeStamp *outputTime,
                    void *clientData) {
    (void)device; (void)now; (void)inputTime; (void)outputTime;
    EQIOContext *context = clientData;

    for (UInt32 b = 0; b < output->mNumberBuffers; b++)
        if (output->mBuffers[b].mData)
            memset(output->mBuffers[b].mData, 0, output->mBuffers[b].mDataByteSize);

    int inStrideL = 0, inStrideR = 0, inFramesL = 0, inFramesR = 0;
    const float *inL = find_channel(input, context->inputFirstChannel, &inStrideL, &inFramesL);
    const float *inR = find_channel(input, context->inputFirstChannel + 1, &inStrideR, &inFramesR);
    if (!inL) return noErr;
    if (!inR) { inR = inL; inStrideR = inStrideL; inFramesR = inFramesL; }

    int outStrideL = 0, outStrideR = 0, outFramesL = 0, outFramesR = 0;
    float *outL = find_channel(output, context->outputLeftChannel, &outStrideL, &outFramesL);
    float *outR = find_channel(output, context->outputRightChannel, &outStrideR, &outFramesR);

    int frames = inFramesL < inFramesR ? inFramesL : inFramesR;
    if (outL && outFramesL < frames) frames = outFramesL;
    if (outR && outFramesR < frames) frames = outFramesR;

    float l[CHUNK], r[CHUNK];
    for (int done = 0; done < frames; done += CHUNK) {
        const int n = frames - done < CHUNK ? frames - done : CHUNK;
        for (int i = 0; i < n; i++) {
            l[i] = inL[(done + i) * inStrideL];
            r[i] = inR[(done + i) * inStrideR];
        }
        eq_engine_process(context->engine, l, r, l, r, n);
        if (context->silentOutput) continue;
        for (int i = 0; i < n; i++) {
            if (outL) outL[(done + i) * outStrideL] = outR ? l[i] : 0.5f * (l[i] + r[i]);
            if (outR) outR[(done + i) * outStrideR] = r[i];
        }
    }
    return noErr;
}

OSStatus eq_keep_last_input_streams(AudioObjectID device, AudioDeviceIOProcID proc, int keep) {
    AudioObjectPropertyAddress address = {
        kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput,
        kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    OSStatus status = AudioObjectGetPropertyDataSize(device, &address, 0, NULL, &size);
    if (status != noErr || size < sizeof(AudioHardwareIOProcStreamUsage)) return status;
    AudioHardwareIOProcStreamUsage *usage = calloc(1, size);
    if (!usage) return kAudioHardwareUnspecifiedError;
    usage->mIOProc = (void *)proc;
    status = AudioObjectGetPropertyData(device, &address, 0, NULL, &size, usage);
    if (status == noErr) {
        const int count = (int)usage->mNumberStreams;
        for (int i = 0; i < count; i++) usage->mStreamIsOn[i] = i >= count - keep;
        status = AudioObjectSetPropertyData(device, &address, 0, NULL, size, usage);
    }
    free(usage);
    return status;
}
