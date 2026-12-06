//
//  Connection.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/19/14.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "Connection.h"
#import "Utils.h"
#import "SplitAudioMixer.h"

#import <VideoToolbox/VideoToolbox.h>

#define SDL_MAIN_HANDLED
#import <SDL.h>

#include "Limelight.h"
#include "opus_multistream.h"

// moonlight-common-c keeps the state of a connection in globals, so one copy of
// the library drives one stream. Each Connection is bound to a slot, and each slot
// has its own copy of the library (see LiApi.h). Slot 0 is the regular copy and is
// the only one used outside of tvOS split screen.
//
// The library's callbacks carry no context pointer, so each slot gets its own set
// of C trampolines that look up the Connection currently bound to that slot.
#if TARGET_OS_TV
#define CONNECTION_SLOT_COUNT 2
#else
#define CONNECTION_SLOT_COUNT 1
#endif

// Serializes session starts across all slots
static NSLock* startLock;

// Serializes starting and stopping the library copy of one slot. Stopping a slot
// never waits for another slot to finish starting.
static NSLock* slotLocks[CONNECTION_SLOT_COUNT];

// The Connection that receives the callbacks of each slot. Weak, so a Connection
// must stay alive on its own until its library copy has been stopped: see -terminate.
static __weak Connection* slotConnections[CONNECTION_SLOT_COUNT];

// SDL's audio subsystem is shared by all slots, and its initialization and
// shutdown are not thread-safe: opening and closing the audio device of a slot
// is serialized by this lock. Recursive, since a failed open cleans up after itself.
static NSRecursiveLock* audioSetupLock;

@implementation Connection {
    SERVER_INFORMATION _serverInfo;
    STREAM_CONFIGURATION _streamConfig;
    CONNECTION_LISTENER_CALLBACKS _clCallbacks;
    DECODER_RENDERER_CALLBACKS _drCallbacks;
    AUDIO_RENDERER_CALLBACKS _arCallbacks;
    char _hostString[256];
    char _appVersionString[32];
    char _gfeVersionString[32];
    char _rtspSessionUrl[128];

    int _slot;
    const LI_API* _api;

    OpusMSDecoder* _opusDecoder;
    id<ConnectionCallbacks> _callbacks;
    int _lastFrameNumber;
    int _activeVideoFormat;
    video_stats_t _currentVideoStats;
    video_stats_t _lastVideoStats;
    NSLock* _videoStatsLock;

    // Split screen only: this stream plays through the audio mixer shared by
    // both streams instead of its own audio device
    BOOL _mixedAudioOutput;
    BOOL _mixerInputOpen;

    SDL_AudioDeviceID _audioDevice;
    OPUS_MULTISTREAM_CONFIGURATION _audioConfig;
    void* _audioBuffer;
    int _audioFrameSize;

    VideoDecoderRenderer* _renderer;
}

-(int) drSetupWithVideoFormat:(int)videoFormat width:(int)width height:(int)height frameRate:(int)redrawRate
{
    [_renderer setupWithVideoFormat:videoFormat width:width height:height frameRate:redrawRate];
    _lastFrameNumber = 0;
    _activeVideoFormat = videoFormat;
    memset(&_currentVideoStats, 0, sizeof(_currentVideoStats));
    memset(&_lastVideoStats, 0, sizeof(_lastVideoStats));
    return 0;
}

-(void) drStart
{
    [_renderer start];
}

-(void) drStop
{
    [_renderer stop];
}

-(BOOL) getVideoStats:(video_stats_t*)stats
{
    // We return lastVideoStats because it is a complete 1 second window
    [_videoStatsLock lock];
    if (_lastVideoStats.endTime != 0) {
        memcpy(stats, &_lastVideoStats, sizeof(*stats));
        [_videoStatsLock unlock];
        return YES;
    }

    // No stats yet
    [_videoStatsLock unlock];
    return NO;
}

-(NSString*) getActiveCodecName
{
    switch (_activeVideoFormat)
    {
        case VIDEO_FORMAT_H264:
            return @"H.264";
        case VIDEO_FORMAT_H264_HIGH8_444:
            return @"H.264 (4:4:4)";
        case VIDEO_FORMAT_H265:
            return @"HEVC";
        case VIDEO_FORMAT_H265_REXT8_444:
            return @"HEVC (4:4:4)";
        case VIDEO_FORMAT_H265_MAIN10:
            if (_api->LiGetCurrentHostDisplayHdrMode()) {
                return @"HEVC Main 10 HDR";
            }
            else {
                return @"HEVC Main 10 SDR";
            }
        case VIDEO_FORMAT_H265_REXT10_444:
            if (_api->LiGetCurrentHostDisplayHdrMode()) {
                return @"HEVC Main 10 HDR (4:4:4)";
            }
            else {
                return @"HEVC Main 10 SDR (4:4:4)";
            }
        case VIDEO_FORMAT_AV1_MAIN8:
            return @"AV1";
        case VIDEO_FORMAT_AV1_HIGH8_444:
            return @"AV1 (4:4:4)";
        case VIDEO_FORMAT_AV1_MAIN10:
            if (_api->LiGetCurrentHostDisplayHdrMode()) {
                return @"AV1 10-bit HDR";
            }
            else {
                return @"AV1 10-bit SDR";
            }
        case VIDEO_FORMAT_AV1_HIGH10_444:
            if (_api->LiGetCurrentHostDisplayHdrMode()) {
                return @"AV1 10-bit HDR (4:4:4)";
            }
            else {
                return @"AV1 10-bit SDR (4:4:4)";
            }
        default:
            return @"UNKNOWN";
    }
}

-(int) submitDecodeUnit:(PDECODE_UNIT)decodeUnit
{
    int offset = 0;
    int ret;
    unsigned char* data = (unsigned char*) malloc(decodeUnit->fullLength);
    if (data == NULL) {
        // A frame was lost due to OOM condition
        return DR_NEED_IDR;
    }

    CFTimeInterval now = CACurrentMediaTime();
    if (!_lastFrameNumber) {
        _currentVideoStats.startTime = now;
        _lastFrameNumber = decodeUnit->frameNumber;
    }
    else {
        // Flip stats roughly every second
        if (now - _currentVideoStats.startTime >= 1.0f) {
            _currentVideoStats.endTime = now;

            [_videoStatsLock lock];
            _lastVideoStats = _currentVideoStats;
            [_videoStatsLock unlock];

            memset(&_currentVideoStats, 0, sizeof(_currentVideoStats));
            _currentVideoStats.startTime = now;
        }

        // Any frame number greater than m_LastFrameNumber + 1 represents a dropped frame
        _currentVideoStats.networkDroppedFrames += decodeUnit->frameNumber - (_lastFrameNumber + 1);
        _currentVideoStats.totalFrames += decodeUnit->frameNumber - (_lastFrameNumber + 1);
        _lastFrameNumber = decodeUnit->frameNumber;
    }

    if (decodeUnit->frameHostProcessingLatency != 0) {
        if (_currentVideoStats.minHostProcessingLatency == 0 || decodeUnit->frameHostProcessingLatency < _currentVideoStats.minHostProcessingLatency) {
            _currentVideoStats.minHostProcessingLatency = decodeUnit->frameHostProcessingLatency;
        }

        if (decodeUnit->frameHostProcessingLatency > _currentVideoStats.maxHostProcessingLatency) {
            _currentVideoStats.maxHostProcessingLatency = decodeUnit->frameHostProcessingLatency;
        }

        _currentVideoStats.framesWithHostProcessingLatency++;
        _currentVideoStats.totalHostProcessingLatency += decodeUnit->frameHostProcessingLatency;
    }

    _currentVideoStats.receivedFrames++;
    _currentVideoStats.totalFrames++;

    PLENTRY entry = decodeUnit->bufferList;
    while (entry != NULL) {
        // Submit parameter set NALUs directly since no copy is required by the decoder
        if (entry->bufferType != BUFFER_TYPE_PICDATA) {
            ret = [_renderer submitDecodeBuffer:(unsigned char*)entry->data
                                         length:entry->length
                                     bufferType:entry->bufferType
                                     decodeUnit:decodeUnit];
            if (ret != DR_OK) {
                free(data);
                return ret;
            }
        }
        else {
            memcpy(&data[offset], entry->data, entry->length);
            offset += entry->length;
        }

        entry = entry->next;
    }

    // This function will take our picture data buffer
    return [_renderer submitDecodeBuffer:data
                                  length:offset
                              bufferType:BUFFER_TYPE_PICDATA
                              decodeUnit:decodeUnit];
}

-(int) arInitWithOpusConfig:(POPUS_MULTISTREAM_CONFIGURATION)opusConfig
{
    int ret;

    [audioSetupLock lock];
    ret = [self openAudioWithOpusConfig:opusConfig];
    [audioSetupLock unlock];

    return ret;
}

-(int) openAudioWithOpusConfig:(POPUS_MULTISTREAM_CONFIGURATION)opusConfig
{
    int err;
    SDL_AudioSpec want, have;

#if TARGET_OS_TV
    if (_mixedAudioOutput) {
        return [self openMixedAudioWithOpusConfig:opusConfig];
    }
#endif

    if (SDL_InitSubSystem(SDL_INIT_AUDIO) < 0) {
        Log(LOG_E, @"Failed to initialize audio subsystem: %s\n", SDL_GetError());
        return -1;
    }

    SDL_zero(want);
    want.freq = opusConfig->sampleRate;
    want.format = AUDIO_S16;
    want.channels = opusConfig->channelCount;
    want.samples = opusConfig->samplesPerFrame;

    _audioDevice = SDL_OpenAudioDevice(NULL, 0, &want, &have, 0);
    if (_audioDevice == 0) {
        Log(LOG_E, @"Failed to open audio device: %s\n", SDL_GetError());
        [self arCleanup];
        return -1;
    }

    _audioConfig = *opusConfig;
    _audioFrameSize = opusConfig->samplesPerFrame * sizeof(short) * opusConfig->channelCount;
    _audioBuffer = SDL_malloc(_audioFrameSize);
    if (_audioBuffer == NULL) {
        Log(LOG_E, @"Failed to allocate audio frame buffer");
        [self arCleanup];
        return -1;
    }

    _opusDecoder = opus_multistream_decoder_create(opusConfig->sampleRate,
                                                   opusConfig->channelCount,
                                                   opusConfig->streams,
                                                   opusConfig->coupledStreams,
                                                   opusConfig->mapping,
                                                   &err);
    if (_opusDecoder == NULL) {
        Log(LOG_E, @"Failed to create Opus decoder");
        [self arCleanup];
        return -1;
    }

    // Start playback
    SDL_PauseAudioDevice(_audioDevice, 0);

    // Disable lowering volume of other audio streams (SDL sets AVAudioSessionCategoryOptionDuckOthers by default)
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];

    return 0;
}

#if TARGET_OS_TV
// Split screen: same as above, except that the decoded sound goes to the
// shared audio mixer instead of an audio device of our own.
-(int) openMixedAudioWithOpusConfig:(POPUS_MULTISTREAM_CONFIGURATION)opusConfig
{
    int err;

    _audioConfig = *opusConfig;
    _audioFrameSize = opusConfig->samplesPerFrame * sizeof(short) * opusConfig->channelCount;
    _audioBuffer = SDL_malloc(_audioFrameSize);
    if (_audioBuffer == NULL) {
        Log(LOG_E, @"[%c] Failed to allocate audio frame buffer", 'A' + _slot);
        [self arCleanup];
        return -1;
    }

    _opusDecoder = opus_multistream_decoder_create(opusConfig->sampleRate,
                                                   opusConfig->channelCount,
                                                   opusConfig->streams,
                                                   opusConfig->coupledStreams,
                                                   opusConfig->mapping,
                                                   &err);
    if (_opusDecoder == NULL) {
        Log(LOG_E, @"[%c] Failed to create Opus decoder", 'A' + _slot);
        [self arCleanup];
        return -1;
    }

    _mixerInputOpen = SplitAudioMixerOpenInput(_slot,
                                               opusConfig->sampleRate,
                                               opusConfig->channelCount,
                                               opusConfig->samplesPerFrame);
    if (!_mixerInputOpen) {
        // Not fatal: better a silent stream than no stream at all
        Log(LOG_E, @"[%c] Audio mixer input unavailable: this stream will be silent", 'A' + _slot);
    }

    return 0;
}
#endif

-(void) arCleanup
{
    [audioSetupLock lock];

#if TARGET_OS_TV
    if (_mixedAudioOutput) {
        if (_mixerInputOpen) {
            SplitAudioMixerCloseInput(_slot);
            _mixerInputOpen = NO;
        }

        if (_opusDecoder != NULL) {
            opus_multistream_decoder_destroy(_opusDecoder);
            _opusDecoder = NULL;
        }

        if (_audioBuffer != NULL) {
            SDL_free(_audioBuffer);
            _audioBuffer = NULL;
        }

        [audioSetupLock unlock];
        return;
    }
#endif

    if (_opusDecoder != NULL) {
        opus_multistream_decoder_destroy(_opusDecoder);
        _opusDecoder = NULL;
    }

    if (_audioDevice != 0) {
        SDL_CloseAudioDevice(_audioDevice);
        _audioDevice = 0;
    }

    if (_audioBuffer != NULL) {
        SDL_free(_audioBuffer);
        _audioBuffer = NULL;
    }

    SDL_QuitSubSystem(SDL_INIT_AUDIO);

    [audioSetupLock unlock];
}

-(void) arDecodeAndPlaySample:(char*)sampleData length:(int)sampleLength
{
    int decodeLen;

#if TARGET_OS_TV
    if (_mixedAudioOutput) {
        if (!_mixerInputOpen) {
            return;
        }

        // Same rule as below: don't add to a queue that is already too long
        if (_api->LiGetPendingAudioDuration() > 30) {
            return;
        }

        decodeLen = opus_multistream_decode(_opusDecoder, (unsigned char *)sampleData, sampleLength,
                                            (short*)_audioBuffer, _audioConfig.samplesPerFrame, 0);
        if (decodeLen > 0) {
            // The mixer provides the backpressure on its own queue
            SplitAudioMixerWrite(_slot, (const short*)_audioBuffer, decodeLen);
        }
        return;
    }
#endif

    // Don't queue if there's already more than 30 ms of audio data waiting
    // in Moonlight's audio queue.
    if (_api->LiGetPendingAudioDuration() > 30) {
        return;
    }

    decodeLen = opus_multistream_decode(_opusDecoder, (unsigned char *)sampleData, sampleLength,
                                        (short*)_audioBuffer, _audioConfig.samplesPerFrame, 0);
    if (decodeLen > 0) {
        // Provide backpressure on the queue to ensure too many frames don't build up
        // in SDL's audio queue.
        while (SDL_GetQueuedAudioSize(_audioDevice) / _audioFrameSize > 10) {
            SDL_Delay(1);
        }

        if (SDL_QueueAudio(_audioDevice,
                           _audioBuffer,
                           sizeof(short) * decodeLen * _audioConfig.channelCount) < 0) {
            Log(LOG_E, @"Failed to queue audio sample: %s\n", SDL_GetError());
        }
    }
}

-(void) clStageStarting:(int)stage
{
    [_callbacks stageStarting:_api->LiGetStageName(stage)];
}

-(void) clStageComplete:(int)stage
{
    [_callbacks stageComplete:_api->LiGetStageName(stage)];
}

-(void) clStageFailed:(int)stage errorCode:(int)errorCode
{
    [_callbacks stageFailed:_api->LiGetStageName(stage) withError:errorCode portTestFlags:_api->LiGetPortFlagsFromStage(stage)];
}

-(void) clConnectionStarted
{
    [_callbacks connectionStarted];
}

-(void) clConnectionTerminated:(int)errorCode
{
    [_callbacks connectionTerminated: errorCode];
}

-(void) clRumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor
{
    [_callbacks rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
}

-(void) clConnectionStatusUpdate:(int)status
{
    [_callbacks connectionStatusUpdate:status];
}

-(void) clSetHdrMode:(bool)enabled
{
    [_renderer setHdrMode:enabled];
    [_callbacks setHdrMode:enabled];
}

-(void) clRumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTriggerMotor rightTrigger:(uint16_t)rightTriggerMotor
{
    [_callbacks rumbleTriggers:controllerNumber leftTrigger:leftTriggerMotor rightTrigger:rightTriggerMotor];
}

-(void) clSetMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz
{
    [_callbacks setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
}

-(void) clSetControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b
{
    [_callbacks setControllerLed:controllerNumber r:r g:g b:b];
}

// One set of C callbacks per slot. Each forwards to the Connection bound to that
// slot; a callback that arrives when no Connection is bound is dropped.
#define DEFINE_SLOT_CALLBACKS(SLOT) \
static int DrDecoderSetup##SLOT(int videoFormat, int width, int height, int redrawRate, void* context, int drFlags) \
{ \
    Connection* connection = slotConnections[SLOT]; \
    if (connection == nil) { \
        return -1; \
    } \
    return [connection drSetupWithVideoFormat:videoFormat width:width height:height frameRate:redrawRate]; \
} \
static void DrStart##SLOT(void) \
{ \
    [slotConnections[SLOT] drStart]; \
} \
static void DrStop##SLOT(void) \
{ \
    [slotConnections[SLOT] drStop]; \
} \
static int ArInit##SLOT(int audioConfiguration, POPUS_MULTISTREAM_CONFIGURATION opusConfig, void* context, int flags) \
{ \
    Connection* connection = slotConnections[SLOT]; \
    if (connection == nil) { \
        return -1; \
    } \
    return [connection arInitWithOpusConfig:opusConfig]; \
} \
static void ArCleanup##SLOT(void) \
{ \
    [slotConnections[SLOT] arCleanup]; \
} \
static void ArDecodeAndPlaySample##SLOT(char* sampleData, int sampleLength) \
{ \
    [slotConnections[SLOT] arDecodeAndPlaySample:sampleData length:sampleLength]; \
} \
static void ClStageStarting##SLOT(int stage) \
{ \
    [slotConnections[SLOT] clStageStarting:stage]; \
} \
static void ClStageComplete##SLOT(int stage) \
{ \
    [slotConnections[SLOT] clStageComplete:stage]; \
} \
static void ClStageFailed##SLOT(int stage, int errorCode) \
{ \
    [slotConnections[SLOT] clStageFailed:stage errorCode:errorCode]; \
} \
static void ClConnectionStarted##SLOT(void) \
{ \
    [slotConnections[SLOT] clConnectionStarted]; \
} \
static void ClConnectionTerminated##SLOT(int errorCode) \
{ \
    [slotConnections[SLOT] clConnectionTerminated:errorCode]; \
} \
static void ClLogMessage##SLOT(const char* format, ...) \
{ \
    va_list va; \
    va_start(va, format); \
    if (SLOT == 0) { \
        vfprintf(stderr, format, va); \
    } \
    else { \
        /* Tag the output of the other library copies so both can be told apart */ \
        char message[1024]; \
        vsnprintf(message, sizeof(message), format, va); \
        fprintf(stderr, "[%c] %s", 'A' + SLOT, message); \
    } \
    va_end(va); \
} \
static void ClRumble##SLOT(unsigned short controllerNumber, unsigned short lowFreqMotor, unsigned short highFreqMotor) \
{ \
    [slotConnections[SLOT] clRumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor]; \
} \
static void ClConnectionStatusUpdate##SLOT(int status) \
{ \
    [slotConnections[SLOT] clConnectionStatusUpdate:status]; \
} \
static void ClSetHdrMode##SLOT(bool enabled) \
{ \
    [slotConnections[SLOT] clSetHdrMode:enabled]; \
} \
static void ClRumbleTriggers##SLOT(uint16_t controllerNumber, uint16_t leftTriggerMotor, uint16_t rightTriggerMotor) \
{ \
    [slotConnections[SLOT] clRumbleTriggers:controllerNumber leftTrigger:leftTriggerMotor rightTrigger:rightTriggerMotor]; \
} \
static void ClSetMotionEventState##SLOT(uint16_t controllerNumber, uint8_t motionType, uint16_t reportRateHz) \
{ \
    [slotConnections[SLOT] clSetMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz]; \
} \
static void ClSetControllerLED##SLOT(uint16_t controllerNumber, uint8_t r, uint8_t g, uint8_t b) \
{ \
    [slotConnections[SLOT] clSetControllerLed:controllerNumber r:r g:g b:b]; \
} \
static void InstallSlotCallbacks##SLOT(PDECODER_RENDERER_CALLBACKS drCallbacks, \
                                       PAUDIO_RENDERER_CALLBACKS arCallbacks, \
                                       PCONNECTION_LISTENER_CALLBACKS clCallbacks) \
{ \
    drCallbacks->setup = DrDecoderSetup##SLOT; \
    drCallbacks->start = DrStart##SLOT; \
    drCallbacks->stop = DrStop##SLOT; \
    \
    arCallbacks->init = ArInit##SLOT; \
    arCallbacks->cleanup = ArCleanup##SLOT; \
    arCallbacks->decodeAndPlaySample = ArDecodeAndPlaySample##SLOT; \
    \
    clCallbacks->stageStarting = ClStageStarting##SLOT; \
    clCallbacks->stageComplete = ClStageComplete##SLOT; \
    clCallbacks->stageFailed = ClStageFailed##SLOT; \
    clCallbacks->connectionStarted = ClConnectionStarted##SLOT; \
    clCallbacks->connectionTerminated = ClConnectionTerminated##SLOT; \
    clCallbacks->logMessage = ClLogMessage##SLOT; \
    clCallbacks->rumble = ClRumble##SLOT; \
    clCallbacks->connectionStatusUpdate = ClConnectionStatusUpdate##SLOT; \
    clCallbacks->setHdrMode = ClSetHdrMode##SLOT; \
    clCallbacks->rumbleTriggers = ClRumbleTriggers##SLOT; \
    clCallbacks->setMotionEventState = ClSetMotionEventState##SLOT; \
    clCallbacks->setControllerLED = ClSetControllerLED##SLOT; \
}

DEFINE_SLOT_CALLBACKS(0)
#if CONNECTION_SLOT_COUNT > 1
DEFINE_SLOT_CALLBACKS(1)
#endif

-(void) terminate
{
    // If this connection has not started yet (it may be waiting for another
    // slot to finish starting), this keeps it from starting at all: see -main.
    [self cancel];

    // Interrupt any action blocking LiStartConnection(). This is
    // thread-safe and done outside the slot lock on purpose, since we
    // won't be able to acquire it if LiStartConnection is in
    // progress.
    _api->LiInterruptConnection();

    // We dispatch this async to get out because this can be invoked
    // on a thread inside common and we don't want to deadlock. It also avoids
    // blocking on the caller's thread waiting to acquire the slot lock.
    //
    // This Connection is kept alive until the library has stopped: the library
    // invokes our callbacks while it stops (audio cleanup, renderer stop), and
    // they only reach us for as long as we are alive. It is then let go on the
    // main thread, because it may be the last owner of the renderer and of the
    // UIKit objects behind it.
    CFTypeRef keepAlive = CFBridgingRetain(self);
    __unsafe_unretained Connection* connection = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        NSLock* slotLock = slotLocks[connection->_slot];
        [slotLock lock];
        connection->_api->LiStopConnection();
        [slotLock unlock];

        dispatch_async(dispatch_get_main_queue(), ^{
            CFRelease(keepAlive);
        });
    });
}

-(id) initWithConfig:(StreamConfiguration*)config renderer:(VideoDecoderRenderer*)myRenderer connectionCallbacks:(id<ConnectionCallbacks>)callbacks
{
    return [self initWithConfig:config renderer:myRenderer connectionCallbacks:callbacks slot:0];
}

-(id) initWithConfig:(StreamConfiguration*)config renderer:(VideoDecoderRenderer*)myRenderer connectionCallbacks:(id<ConnectionCallbacks>)callbacks slot:(int)slot
{
    self = [super init];

    // Use locks to ensure that only one thread is initializing
    // or deinitializing a connection at a time.
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        startLock = [[NSLock alloc] init];
        audioSetupLock = [[NSRecursiveLock alloc] init];
        for (int i = 0; i < CONNECTION_SLOT_COUNT; i++) {
            slotLocks[i] = [[NSLock alloc] init];
        }
    });

    if (slot < 0 || slot >= CONNECTION_SLOT_COUNT) {
        Log(LOG_E, @"Invalid connection slot %d, using slot 0", slot);
        slot = 0;
    }

    _slot = slot;
    _api = LiApiForSlot(slot);
    _videoStatsLock = [[NSLock alloc] init];

    NSString *rawAddress = [Utils addressPortStringToAddress:config.host];
    strncpy(_hostString,
            [rawAddress cStringUsingEncoding:NSUTF8StringEncoding],
            sizeof(_hostString) - 1);
    strncpy(_appVersionString,
            [config.appVersion cStringUsingEncoding:NSUTF8StringEncoding],
            sizeof(_appVersionString) - 1);
    if (config.gfeVersion != nil) {
        strncpy(_gfeVersionString,
                [config.gfeVersion cStringUsingEncoding:NSUTF8StringEncoding],
                sizeof(_gfeVersionString) - 1);
    }
    if (config.rtspSessionUrl != nil) {
        strncpy(_rtspSessionUrl,
                [config.rtspSessionUrl cStringUsingEncoding:NSUTF8StringEncoding],
                sizeof(_rtspSessionUrl) - 1);
    }

    _api->LiInitializeServerInformation(&_serverInfo);
    _serverInfo.address = _hostString;
    _serverInfo.serverInfoAppVersion = _appVersionString;
    if (config.gfeVersion != nil) {
        _serverInfo.serverInfoGfeVersion = _gfeVersionString;
    }
    if (config.rtspSessionUrl != nil) {
        _serverInfo.rtspSessionUrl = _rtspSessionUrl;
    }
    _serverInfo.serverCodecModeSupport = config.serverCodecModeSupport;

    _renderer = myRenderer;
    _callbacks = callbacks;
    _mixedAudioOutput = config.mixedAudioOutput;

    // The renderer pulls its frames from the same library copy as this connection
    [_renderer bindToConnection:self api:_api];

    _api->LiInitializeStreamConfiguration(&_streamConfig);
    _streamConfig.width = config.width;
    _streamConfig.height = config.height;
    _streamConfig.fps = config.frameRate;
    _streamConfig.bitrate = config.bitRate;
    _streamConfig.supportedVideoFormats = config.supportedVideoFormats;
    _streamConfig.audioConfiguration = config.audioConfiguration;

    // Since we require iOS 12 or above, we're guaranteed to be running
    // on a 64-bit device with ARMv8 crypto instructions, so we don't
    // need to check for that here.
    _streamConfig.encryptionFlags = ENCFLG_ALL;

    if ([Utils isActiveNetworkVPN]) {
        // Force remote streaming mode when a VPN is connected
        _streamConfig.streamingRemotely = STREAM_CFG_REMOTE;
        _streamConfig.packetSize = 1024;
    }
    else {
        // Detect remote streaming automatically based on the IP address of the target
        _streamConfig.streamingRemotely = STREAM_CFG_AUTO;
        _streamConfig.packetSize = 1392;
    }

    memcpy(_streamConfig.remoteInputAesKey, [config.riKey bytes], [config.riKey length]);
    memset(_streamConfig.remoteInputAesIv, 0, 16);
    int riKeyId = htonl(config.riKeyId);
    memcpy(_streamConfig.remoteInputAesIv, &riKeyId, sizeof(riKeyId));

    _api->LiInitializeVideoCallbacks(&_drCallbacks);
    _drCallbacks.capabilities = CAPABILITY_PULL_RENDERER |
                                CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC |
                                CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1;

    _api->LiInitializeAudioCallbacks(&_arCallbacks);
    _arCallbacks.capabilities = CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;

    _api->LiInitializeConnectionCallbacks(&_clCallbacks);

#if CONNECTION_SLOT_COUNT > 1
    if (_slot == 1) {
        InstallSlotCallbacks1(&_drCallbacks, &_arCallbacks, &_clCallbacks);
    }
    else
#endif
    {
        InstallSlotCallbacks0(&_drCallbacks, &_arCallbacks, &_clCallbacks);
    }

    return self;
}

-(void) main
{
    NSLock* slotLock = slotLocks[_slot];

    [startLock lock];
    [slotLock lock];

    if (self.isCancelled) {
        // Terminated while waiting for the locks. Starting now would leave the
        // stream running with nobody to stop it.
        Log(LOG_I, @"[%c] Connection terminated before it started", 'A' + _slot);
        [slotLock unlock];
        [startLock unlock];
        return;
    }

    // From now on, the callbacks of this slot are delivered to this connection.
    // This is done under the slot lock, so a previous connection on this slot
    // that is still stopping keeps receiving its own callbacks until it is done.
    slotConnections[_slot] = self;

    Log(LOG_I, @"[%c] Starting connection", 'A' + _slot);
    _api->LiStartConnection(&_serverInfo,
                            &_streamConfig,
                            &_clCallbacks,
                            &_drCallbacks,
                            &_arCallbacks,
                            NULL, 0,
                            NULL, 0);
    [slotLock unlock];
    [startLock unlock];
}

@end
