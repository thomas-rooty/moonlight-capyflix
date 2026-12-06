//
//  SplitAudioMixer.m
//  Moonlight
//
//  Mixeur audio de l'écran partagé (tvOS uniquement).
//

#import "SplitAudioMixer.h"

#if TARGET_OS_TV

#import <AVFoundation/AVFoundation.h>

#define SDL_MAIN_HANDLED
#import <SDL.h>

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define MIXER_CHANNEL_COUNT 2

// How much sound an input can hold, in milliseconds. This is well above what
// is ever left waiting: see MIXER_MAX_PENDING_PACKETS.
#define MIXER_RING_CAPACITY_MS 250

// A writer waits while more than this many audio packets are waiting to be
// played on its input. Same limit as the audio playback of a regular stream.
#define MIXER_MAX_PENDING_PACKETS 10

// A writer never waits longer than this for room, in case the audio device
// stops pulling sound for some reason. The oldest sound is dropped instead.
#define MIXER_MAX_WAIT_MS 100

// Volume changes are spread over this duration to avoid clicks
#define MIXER_GAIN_RAMP_MS 5

// Number of frames mixed at a time by the audio callback
#define MIXER_CHUNK_FRAMES 512

typedef struct {
    bool active;

    // Interleaved stereo samples
    short* ring;
    int capacityFrames;
    int readPos;
    int fillFrames;

    // Above this, writers wait
    int maxPendingFrames;

    float gain;
    float targetGain;
} MIXER_INPUT;

// Serializes opening and closing inputs and the audio device
static pthread_mutex_t setupLock = PTHREAD_MUTEX_INITIALIZER;

// Protects the content of the inputs. Taken by the audio callback, so it is
// only ever held for a short time and never while calling into SDL.
static pthread_mutex_t dataLock = PTHREAD_MUTEX_INITIALIZER;

static MIXER_INPUT inputs[SPLIT_AUDIO_MIXER_INPUT_COUNT];
static SDL_AudioDeviceID audioDevice;
static int deviceSampleRate;
static int openInputCount;

// How much the gain of an input moves towards its target for each frame
static float gainStepPerFrame;

// The gain chosen for each input. It is kept while the input is closed, so it
// can be set before a stream starts.
static float configuredGain[SPLIT_AUDIO_MIXER_INPUT_COUNT] = {
    SPLIT_AUDIO_MIXER_DEFAULT_GAIN,
    SPLIT_AUDIO_MIXER_DEFAULT_GAIN
};

static short ClampSample(float value)
{
    if (value > 32767.0f) {
        return 32767;
    }
    if (value < -32768.0f) {
        return -32768;
    }
    return (short)lrintf(value);
}

// Called by SDL on its audio thread whenever the device needs more sound
static void MixerCallback(void* userdata, Uint8* stream, int len)
{
    short* output = (short*)stream;
    int framesLeft = len / (int)(MIXER_CHANNEL_COUNT * sizeof(short));
    float mix[MIXER_CHUNK_FRAMES * MIXER_CHANNEL_COUNT];

    pthread_mutex_lock(&dataLock);

    while (framesLeft > 0) {
        int chunkFrames = framesLeft < MIXER_CHUNK_FRAMES ? framesLeft : MIXER_CHUNK_FRAMES;

        memset(mix, 0, sizeof(float) * chunkFrames * MIXER_CHANNEL_COUNT);

        for (int i = 0; i < SPLIT_AUDIO_MIXER_INPUT_COUNT; i++) {
            MIXER_INPUT* input = &inputs[i];
            if (!input->active) {
                continue;
            }

            // An input that runs dry simply adds nothing for the missing part
            int frames = input->fillFrames < chunkFrames ? input->fillFrames : chunkFrames;
            for (int f = 0; f < frames; f++) {
                if (input->gain < input->targetGain) {
                    input->gain += gainStepPerFrame;
                    if (input->gain > input->targetGain) {
                        input->gain = input->targetGain;
                    }
                }
                else if (input->gain > input->targetGain) {
                    input->gain -= gainStepPerFrame;
                    if (input->gain < input->targetGain) {
                        input->gain = input->targetGain;
                    }
                }

                const short* source = &input->ring[input->readPos * MIXER_CHANNEL_COUNT];
                mix[f * MIXER_CHANNEL_COUNT] += source[0] * input->gain;
                mix[f * MIXER_CHANNEL_COUNT + 1] += source[1] * input->gain;

                input->readPos++;
                if (input->readPos == input->capacityFrames) {
                    input->readPos = 0;
                }
            }
            input->fillFrames -= frames;
        }

        for (int s = 0; s < chunkFrames * MIXER_CHANNEL_COUNT; s++) {
            output[s] = ClampSample(mix[s]);
        }

        output += chunkFrames * MIXER_CHANNEL_COUNT;
        framesLeft -= chunkFrames;
    }

    pthread_mutex_unlock(&dataLock);
}

// Must be called with setupLock held
static bool OpenAudioDevice(int sampleRate, int samplesPerFrame)
{
    SDL_AudioSpec want, have;

    if (SDL_InitSubSystem(SDL_INIT_AUDIO) < 0) {
        Log(LOG_E, @"Audio mixer: failed to initialize audio subsystem: %s", SDL_GetError());
        return false;
    }

    SDL_zero(want);
    want.freq = sampleRate;
    want.format = AUDIO_S16SYS;
    want.channels = MIXER_CHANNEL_COUNT;
    want.samples = samplesPerFrame;
    want.callback = MixerCallback;

    // No change of format is allowed, so SDL converts for us if it has to and
    // the callback always gets what it asked for.
    audioDevice = SDL_OpenAudioDevice(NULL, 0, &want, &have, 0);
    if (audioDevice == 0) {
        Log(LOG_E, @"Audio mixer: failed to open audio device: %s", SDL_GetError());
        SDL_QuitSubSystem(SDL_INIT_AUDIO);
        return false;
    }

    deviceSampleRate = sampleRate;
    gainStepPerFrame = 1000.0f / (MIXER_GAIN_RAMP_MS * (float)sampleRate);

    // Start playback
    SDL_PauseAudioDevice(audioDevice, 0);

    // Disable lowering volume of other audio streams (SDL sets AVAudioSessionCategoryOptionDuckOthers by default)
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];

    Log(LOG_I, @"Audio mixer: device opened (%d Hz, %d samples per buffer)", have.freq, have.samples);
    return true;
}

bool SplitAudioMixerOpenInput(int input, int sampleRate, int channelCount, int samplesPerFrame)
{
    if (input < 0 || input >= SPLIT_AUDIO_MIXER_INPUT_COUNT) {
        return false;
    }

    if (channelCount != MIXER_CHANNEL_COUNT || sampleRate <= 0 || samplesPerFrame <= 0) {
        Log(LOG_E, @"Audio mixer: unsupported audio format on input %d (%d channels, %d Hz)", input, channelCount, sampleRate);
        return false;
    }

    pthread_mutex_lock(&setupLock);

    if (inputs[input].ring != NULL) {
        Log(LOG_E, @"Audio mixer: input %d is already open", input);
        pthread_mutex_unlock(&setupLock);
        return false;
    }

    if (openInputCount > 0 && sampleRate != deviceSampleRate) {
        Log(LOG_E, @"Audio mixer: input %d is at %d Hz but the device is at %d Hz", input, sampleRate, deviceSampleRate);
        pthread_mutex_unlock(&setupLock);
        return false;
    }

    int capacityFrames = sampleRate * MIXER_RING_CAPACITY_MS / 1000;
    int maxPendingFrames = samplesPerFrame * MIXER_MAX_PENDING_PACKETS;
    if (capacityFrames < maxPendingFrames * 2) {
        capacityFrames = maxPendingFrames * 2;
    }

    short* ring = calloc((size_t)capacityFrames * MIXER_CHANNEL_COUNT, sizeof(short));
    if (ring == NULL) {
        Log(LOG_E, @"Audio mixer: out of memory");
        pthread_mutex_unlock(&setupLock);
        return false;
    }

    if (openInputCount == 0 && !OpenAudioDevice(sampleRate, samplesPerFrame)) {
        free(ring);
        pthread_mutex_unlock(&setupLock);
        return false;
    }

    pthread_mutex_lock(&dataLock);
    inputs[input].ring = ring;
    inputs[input].capacityFrames = capacityFrames;
    inputs[input].readPos = 0;
    inputs[input].fillFrames = 0;
    inputs[input].maxPendingFrames = maxPendingFrames;
    // Start silent and fade in, which avoids a click
    inputs[input].gain = 0.0f;
    inputs[input].targetGain = configuredGain[input];
    inputs[input].active = true;
    pthread_mutex_unlock(&dataLock);

    openInputCount++;

    Log(LOG_I, @"Audio mixer: input %d opened (%d open)", input, openInputCount);

    pthread_mutex_unlock(&setupLock);
    return true;
}

void SplitAudioMixerCloseInput(int input)
{
    if (input < 0 || input >= SPLIT_AUDIO_MIXER_INPUT_COUNT) {
        return;
    }

    pthread_mutex_lock(&setupLock);

    if (inputs[input].ring == NULL) {
        pthread_mutex_unlock(&setupLock);
        return;
    }

    pthread_mutex_lock(&dataLock);
    short* ring = inputs[input].ring;
    inputs[input].active = false;
    inputs[input].ring = NULL;
    inputs[input].fillFrames = 0;
    pthread_mutex_unlock(&dataLock);

    free(ring);

    openInputCount--;

    Log(LOG_I, @"Audio mixer: input %d closed (%d open)", input, openInputCount);

    if (openInputCount == 0) {
        // dataLock must not be held here: closing the device waits for the
        // audio callback, which takes it.
        SDL_CloseAudioDevice(audioDevice);
        audioDevice = 0;
        SDL_QuitSubSystem(SDL_INIT_AUDIO);
        Log(LOG_I, @"Audio mixer: device closed");
    }

    pthread_mutex_unlock(&setupLock);
}

void SplitAudioMixerWrite(int input, const short* samples, int frameCount)
{
    if (input < 0 || input >= SPLIT_AUDIO_MIXER_INPUT_COUNT || frameCount <= 0) {
        return;
    }

    MIXER_INPUT* in = &inputs[input];
    int waitedMs = 0;

    for (;;) {
        pthread_mutex_lock(&dataLock);

        if (!in->active) {
            pthread_mutex_unlock(&dataLock);
            return;
        }

        // Provide backpressure to ensure too much sound doesn't build up,
        // which would be heard as latency.
        if (in->fillFrames <= in->maxPendingFrames || waitedMs >= MIXER_MAX_WAIT_MS) {
            // Keep the lock to write
            break;
        }

        pthread_mutex_unlock(&dataLock);
        SDL_Delay(1);
        waitedMs++;
    }

    // Only the most recent sound is kept if this is more than an input can hold
    if (frameCount > in->capacityFrames) {
        samples += (frameCount - in->capacityFrames) * MIXER_CHANNEL_COUNT;
        frameCount = in->capacityFrames;
    }

    // Make room by dropping the oldest sound
    int freeFrames = in->capacityFrames - in->fillFrames;
    if (frameCount > freeFrames) {
        int dropFrames = frameCount - freeFrames;
        in->readPos = (in->readPos + dropFrames) % in->capacityFrames;
        in->fillFrames -= dropFrames;
    }

    int writePos = (in->readPos + in->fillFrames) % in->capacityFrames;
    int firstFrames = in->capacityFrames - writePos;
    if (firstFrames > frameCount) {
        firstFrames = frameCount;
    }

    memcpy(&in->ring[writePos * MIXER_CHANNEL_COUNT], samples,
           (size_t)firstFrames * MIXER_CHANNEL_COUNT * sizeof(short));
    memcpy(in->ring, &samples[firstFrames * MIXER_CHANNEL_COUNT],
           (size_t)(frameCount - firstFrames) * MIXER_CHANNEL_COUNT * sizeof(short));

    in->fillFrames += frameCount;

    pthread_mutex_unlock(&dataLock);
}

void SplitAudioMixerSetGain(int input, float gain)
{
    if (input < 0 || input >= SPLIT_AUDIO_MIXER_INPUT_COUNT) {
        return;
    }

    if (gain < 0.0f) {
        gain = 0.0f;
    }
    else if (gain > 1.0f) {
        gain = 1.0f;
    }

    pthread_mutex_lock(&dataLock);
    configuredGain[input] = gain;
    inputs[input].targetGain = gain;
    pthread_mutex_unlock(&dataLock);
}

#endif
