//
//  SplitStreamViewController.m
//  Moonlight
//
//  Écran partagé (tvOS uniquement) : deux streams l'un au-dessus de l'autre,
//  un par PC, chacun sur toute la largeur de l'écran.
//

#import "SplitStreamViewController.h"

#if TARGET_OS_TV

#import "StreamManager.h"
#import "DataManager.h"
#import "TemporarySettings.h"
#import "SplitAudioMixer.h"

#import <AVFoundation/AVDisplayCriteria.h>
#import <AVKit/AVDisplayManager.h>
#import <AVKit/UIWindow.h>

#include <Limelight.h>

#define SPLIT_PANE_COUNT 2

// Débit minimum de chaque stream en écran partagé, en kbps
#define SPLIT_MIN_BITRATE_KBPS 500

// Réglages tvOS (Settings.bundle) : volume de chaque stream, en pourcentage
static NSString* const kSplitVolumeKeys[SPLIT_PANE_COUNT] = { @"splitTopVolume", @"splitBottomVolume" };

// Same private initializer as the one used by the regular stream screen
@interface AVDisplayCriteria()
- (id)initWithRefreshRate:(float)arg1 videoDynamicRange:(int)arg2;
@end

#pragma mark - Une moitié d'écran

// Une moitié de l'écran partagé : sa vue, son stream et l'affichage de son état.
// Elle reçoit les callbacks de sa propre connexion, donc un problème sur un
// stream ne touche que sa moitié.
@interface SplitStreamPane : NSObject <ConnectionCallbacks>

@property (nonatomic, readonly) UIView* view;

// YES once the stream has failed or ended on its own, until it is restarted
@property (nonatomic, readonly) BOOL ended;

- (instancetype)initWithSlot:(int)slot
                      config:(StreamConfiguration*)config
                        name:(NSString*)name
                       frame:(CGRect)frame
                   showStats:(BOOL)showStats;

- (void)startOnQueue:(NSOperationQueue*)queue;
- (void)restartOnQueue:(NSOperationQueue*)queue;
- (void)stop;
- (void)setStatsVisible:(BOOL)visible;

@end

@implementation SplitStreamPane {
    int _slot;
    char _tag;
    StreamConfiguration* _config;
    NSString* _name;
    BOOL _showStats;
    BOOL _connected;
    BOOL _stopped;

    UIView* _videoView;
    UILabel* _statusLabel;
    UILabel* _statsLabel;
    UIActivityIndicatorView* _spinner;

    StreamManager* _streamMan;
    NSTimer* _statsTimer;
}

- (instancetype)initWithSlot:(int)slot
                      config:(StreamConfiguration*)config
                        name:(NSString*)name
                       frame:(CGRect)frame
                   showStats:(BOOL)showStats
{
    self = [super init];

    _slot = slot;
    _tag = 'A' + slot;
    _config = config;
    _name = name;
    _showStats = showStats;

    _view = [[UIView alloc] initWithFrame:frame];
    _view.backgroundColor = [UIColor blackColor];
    _view.clipsToBounds = YES;

    [self createVideoView];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhiteLarge];
    _spinner.center = CGPointMake(CGRectGetMidX(_view.bounds), CGRectGetMidY(_view.bounds) - 80);
    [_spinner startAnimating];
    [_view addSubview:_spinner];

    _statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(40, CGRectGetMidY(_view.bounds) - 40, _view.bounds.size.width - 80, 240)];
    _statusLabel.numberOfLines = 0;
    _statusLabel.textAlignment = NSTextAlignmentCenter;
    _statusLabel.textColor = [UIColor whiteColor];
    _statusLabel.font = [UIFont systemFontOfSize:28];
    [_view addSubview:_statusLabel];

    _statsLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _statsLabel.numberOfLines = 0;
    _statsLabel.textAlignment = NSTextAlignmentLeft;
    _statsLabel.textColor = [UIColor lightGrayColor];
    _statsLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.5];
    _statsLabel.font = [UIFont systemFontOfSize:18];
    _statsLabel.hidden = YES;
    [_view addSubview:_statsLabel];

    [self showStatus:[NSString stringWithFormat:@"Starting %@...", _name]];

    return self;
}

// The video layer is added to this view by the renderer. It must have its
// final size before the stream starts, because the renderer sizes its layer
// when it is created. Each stream gets a fresh view, so the layer of a
// previous stream never stays behind.
- (void)createVideoView
{
    [_videoView removeFromSuperview];

    _videoView = [[UIView alloc] initWithFrame:_view.bounds];
    _videoView.backgroundColor = [UIColor blackColor];
    _videoView.userInteractionEnabled = NO;
    [_view insertSubview:_videoView atIndex:0];
}

// Must be called on the main thread
- (void)startOnQueue:(NSOperationQueue*)queue
{
    Log(LOG_I, @"[%c] Split screen: starting %@ (%dx%d, %d FPS, %d kbps)",
        _tag, _name, _config.width, _config.height, _config.frameRate, _config.bitRate);

    _streamMan = [[StreamManager alloc] initWithConfig:_config
                                            renderView:_videoView
                                   connectionCallbacks:self
                                                  slot:_slot];
    [queue addOperation:_streamMan];
}

// Starts the stream again after it failed or ended on its own.
// Must be called on the main thread.
- (void)restartOnQueue:(NSOperationQueue*)queue
{
    if (_stopped || !_ended) {
        return;
    }

    Log(LOG_I, @"[%c] Split screen: reconnecting %@", _tag, _name);

    _ended = NO;
    _connected = NO;

    [self createVideoView];
    [_spinner startAnimating];
    _statusLabel.backgroundColor = [UIColor clearColor];
    [self showStatus:[NSString stringWithFormat:@"Reconnecting to %@...", _name]];

    [self startOnQueue:queue];
}

// Must be called on the main thread
- (void)stop
{
    if (_stopped) {
        return;
    }
    _stopped = YES;

    Log(LOG_I, @"[%c] Split screen: stopping %@", _tag, _name);

    [_statsTimer invalidate];
    _statsTimer = nil;

    [_streamMan stopStream];

    // The stream manager keeps a strong reference to us (its callbacks), so
    // drop ours to let both go away once the stream has finished stopping.
    _streamMan = nil;
}

// Stops the stream after it failed or ended on its own, and shows why
- (void)streamEndedWithMessage:(NSString*)message
{
    // This is called on a thread of the library. Everything is done on the main
    // thread, the only one that touches the stream manager and the views.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_stopped || self->_ended) {
            return;
        }
        self->_ended = YES;
        self->_connected = NO;

        [self->_streamMan stopStream];

        [self->_statsTimer invalidate];
        self->_statsTimer = nil;
        self->_statsLabel.hidden = YES;
        [self->_spinner stopAnimating];

        // Dim the last picture so the message can be read over it
        self->_statusLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.7];
        [self showStatus:[NSString stringWithFormat:@"%@\n\n%@\n\nPress Select on the remote to reconnect.", self->_name, message]];
    });
}

// Must be called on the main thread
- (void)setStatsVisible:(BOOL)visible
{
    _showStats = visible;

    if (!visible) {
        [_statsTimer invalidate];
        _statsTimer = nil;
        _statsLabel.hidden = YES;
    }
    else if (_connected) {
        [self startStatsTimer];
        [self updateStats];
    }
}

// Must be called on the main thread
- (void)startStatsTimer
{
    if (_statsTimer != nil) {
        return;
    }

    __weak SplitStreamPane* weakSelf = self;
    _statsTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer* timer) {
        [weakSelf updateStats];
    }];
}

// Must be called on the main thread
- (void)showStatus:(NSString*)text
{
    if (text == nil) {
        _statusLabel.hidden = YES;
        return;
    }

    CGFloat maxWidth = _view.bounds.size.width - 80;
    _statusLabel.text = text;
    CGSize size = [_statusLabel sizeThatFits:CGSizeMake(maxWidth, CGFLOAT_MAX)];
    _statusLabel.frame = CGRectMake((_view.bounds.size.width - maxWidth) / 2,
                                    CGRectGetMidY(_view.bounds) - 40,
                                    maxWidth,
                                    size.height + 20);
    _statusLabel.hidden = NO;
}

// Must be called on the main thread
- (void)showOverlay:(NSString*)text
{
    if (text == nil) {
        _statsLabel.hidden = YES;
        return;
    }

    CGFloat maxWidth = _view.bounds.size.width - 40;
    _statsLabel.text = text;
    CGSize size = [_statsLabel sizeThatFits:CGSizeMake(maxWidth, CGFLOAT_MAX)];
    _statsLabel.frame = CGRectMake((_view.bounds.size.width - MIN(size.width, maxWidth)) / 2,
                                   20,
                                   MIN(size.width, maxWidth),
                                   size.height);
    _statsLabel.hidden = NO;
}

- (void)updateStats
{
    if (_stopped || !_connected || !_showStats || _streamMan == nil) {
        return;
    }

    NSString* stats = [_streamMan getStatsOverlayText];
    if (stats != nil) {
        [self showOverlay:[NSString stringWithFormat:@"%@\n%@", _name, stats]];
    }
}

#pragma mark ConnectionCallbacks

- (void)connectionStarted
{
    Log(LOG_I, @"[%c] Connection started", _tag);

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_stopped || self->_ended) {
            return;
        }
        self->_connected = YES;

        // The spinner keeps spinning until the first picture hides it
        [self showStatus:nil];

        if (self->_showStats) {
            [self startStatsTimer];
        }
    });
}

- (void)connectionTerminated:(int)errorCode
{
    Log(LOG_I, @"[%c] Connection terminated: %d", _tag, errorCode);

    NSString* message;
    switch (errorCode) {
        case ML_ERROR_GRACEFUL_TERMINATION:
            message = @"The stream was ended by the PC.";
            break;
        case ML_ERROR_NO_VIDEO_TRAFFIC:
            message = @"No video received from the PC.";
            break;
        case ML_ERROR_NO_VIDEO_FRAME:
            message = @"The network connection isn't performing well enough for this stream.";
            break;
        case ML_ERROR_UNEXPECTED_EARLY_TERMINATION:
        case ML_ERROR_PROTECTED_CONTENT:
            message = @"Something went wrong on the PC when starting the stream.";
            break;
        case ML_ERROR_FRAME_CONVERSION:
            message = @"The PC reported a fatal video encoding error.";
            break;
        default:
            message = [NSString stringWithFormat:@"The connection was terminated (error %d).", errorCode];
            break;
    }

    [self streamEndedWithMessage:message];
}

- (void)stageStarting:(const char*)stageName
{
    Log(LOG_I, @"[%c] Starting %s", _tag, stageName);

    NSString* text = [NSString stringWithFormat:@"%@\n%s in progress...", _name, stageName];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_stopped && !self->_ended) {
            [self showStatus:text];
        }
    });
}

- (void)stageComplete:(const char*)stageName
{
}

- (void)stageFailed:(const char*)stageName withError:(int)errorCode portTestFlags:(int)portTestFlags
{
    Log(LOG_E, @"[%c] Stage %s failed: %d", _tag, stageName, errorCode);

    [self streamEndedWithMessage:[NSString stringWithFormat:@"Connection failed: %s failed with error %d.", stageName, errorCode]];
}

- (void)launchFailed:(NSString*)message
{
    Log(LOG_E, @"[%c] Launch failed: %@", _tag, message);

    [self streamEndedWithMessage:[NSString stringWithFormat:@"Connection error: %@", message]];
}

- (void)connectionStatusUpdate:(int)status
{
    Log(LOG_W, @"[%c] Connection status update: %d", _tag, status);

    dispatch_async(dispatch_get_main_queue(), ^{
        // The stats overlay takes precedence over this warning
        if (self->_stopped || self->_ended || self->_showStats) {
            return;
        }
        [self showOverlay:status == CONN_STATUS_POOR ? @"Poor connection to PC" : nil];
    });
}

- (void)setHdrMode:(bool)enabled
{
    // HDR is never requested in split screen
    Log(LOG_I, @"[%c] HDR is now: %s (ignored in split screen)", _tag, enabled ? "active" : "inactive");
}

- (void)videoContentShown
{
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_spinner stopAnimating];
    });
}

// No controller is handled by the Apple TV in split screen: they are plugged
// into the PCs, so there is nothing to do with the feedback sent by the hosts.
- (void)rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor
{
}

- (void)rumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTrigger rightTrigger:(uint16_t)rightTrigger
{
}

- (void)setMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz
{
}

- (void)setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b
{
}

@end

#pragma mark - L'écran partagé

@implementation SplitStreamViewController {
    NSArray<StreamConfiguration*>* _configs;
    NSArray<NSString*>* _names;
    NSMutableArray<SplitStreamPane*>* _panes;
    NSOperationQueue* _launchQueue;
    UILabel* _tipLabel;
    BOOL _showStats;
    BOOL _stopped;
}

+ (void)applySplitProfileToConfig:(StreamConfiguration*)config
{
    // The streams are stacked, each one as wide as the screen and half its
    // height (32:9 on a 16:9 TV). The host renders exactly that shape, so the
    // picture fills its half without black bars and without being stretched.
    CGSize screenSize = [UIScreen mainScreen].bounds.size;
    if (screenSize.width <= 0 || screenSize.height <= 0) {
        screenSize = CGSizeMake(1920, 1080);
    }

    // The width is the one of the resolution chosen by the user (1280, 1920,
    // 2560 or 3840), and the height follows from the shape of half a screen.
    int width = config.width;
    int height = (int)lround(width * (screenSize.height / SPLIT_PANE_COUNT) / screenSize.width);

    // Video encoders need even dimensions
    config.width = width & ~1;
    config.height = height & ~1;

    if (config.frameRate > 60) {
        config.frameRate = 60;
    }

    // Each stream has half the pixels of a full screen picture of that width,
    // so it gets half the bitrate: both streams together use the bitrate
    // chosen by the user.
    config.bitRate = MAX(config.bitRate / SPLIT_PANE_COUNT, SPLIT_MIN_BITRATE_KBPS);

    // Both streams end up on the same output: keep them in stereo
    config.audioConfiguration = AUDIO_CONFIGURATION_STEREO;

    // No HDR: the display mode is shared by both streams
    config.supportedVideoFormats &= ~VIDEO_FORMAT_MASK_10BIT;

    // The controllers are plugged into the PCs, so don't announce any to the host
    config.gamepadMask = 0;
    config.multiController = NO;
}

- (instancetype)initWithConfigs:(NSArray<StreamConfiguration*>*)configs
                          names:(NSArray<NSString*>*)names
{
    self = [super initWithNibName:nil bundle:nil];

    _configs = configs;
    _names = names;
    _panes = [[NSMutableArray alloc] init];

    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor blackColor];

    [self.navigationController setNavigationBarHidden:YES animated:YES];

    [UIApplication sharedApplication].idleTimerDisabled = YES;

    if (_configs.count != SPLIT_PANE_COUNT || _names.count != SPLIT_PANE_COUNT) {
        Log(LOG_E, @"Split screen needs exactly %d streams", SPLIT_PANE_COUNT);
        return;
    }

    // Reading the settings also registers the default values of the tvOS
    // settings, which the volumes below rely on.
    _showStats = [[[DataManager alloc] init] getSettings].statsOverlay;

    CGRect bounds = self.view.bounds;
    CGFloat paneHeight = floor(bounds.size.height / SPLIT_PANE_COUNT);
    int frameRate = 0;

    for (int i = 0; i < SPLIT_PANE_COUNT; i++) {
        // Only one audio output device can be open at a time, so both streams
        // play through the split screen audio mixer.
        _configs[i].mixedAudioOutput = YES;

        // Volume of this stream, from the tvOS settings
        NSInteger volume = [[NSUserDefaults standardUserDefaults] integerForKey:kSplitVolumeKeys[i]];
        volume = MAX(0, MIN(volume, 100));
        SplitAudioMixerSetGain(i, SPLIT_AUDIO_MIXER_DEFAULT_GAIN * volume / 100.0f);
        Log(LOG_I, @"[%c] Split screen: volume %d%%", 'A' + i, (int)volume);

        frameRate = MAX(frameRate, _configs[i].frameRate);

        CGRect frame = CGRectMake(bounds.origin.x, bounds.origin.y + i * paneHeight, bounds.size.width, paneHeight);
        SplitStreamPane* pane = [[SplitStreamPane alloc] initWithSlot:i
                                                               config:_configs[i]
                                                                 name:_names[i]
                                                                frame:frame
                                                            showStats:_showStats];
        [_panes addObject:pane];
        [self.view addSubview:pane.view];
    }

    _tipLabel = [[UILabel alloc] init];
    _tipLabel.text = @"Menu: leave split screen  -  Play/Pause: show or hide statistics";
    _tipLabel.textColor = [UIColor whiteColor];
    _tipLabel.textAlignment = NSTextAlignmentCenter;
    _tipLabel.font = [UIFont systemFontOfSize:24];
    [_tipLabel sizeToFit];
    _tipLabel.center = CGPointMake(CGRectGetMidX(bounds), bounds.size.height * 0.92);
    [self.view addSubview:_tipLabel];

    __weak SplitStreamViewController* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SplitStreamViewController* strongSelf = weakSelf;
        if (strongSelf != nil) {
            strongSelf->_tipLabel.hidden = YES;
        }
    });

    UITapGestureRecognizer* menuRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(menuPressed:)];
    menuRecognizer.allowedPressTypes = @[@(UIPressTypeMenu)];
    [self.view addGestureRecognizer:menuRecognizer];

    UITapGestureRecognizer* playPauseRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(playPausePressed:)];
    playPauseRecognizer.allowedPressTypes = @[@(UIPressTypePlayPause)];
    [self.view addGestureRecognizer:playPauseRecognizer];

    UITapGestureRecognizer* selectRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(selectPressed:)];
    selectRecognizer.allowedPressTypes = @[@(UIPressTypeSelect)];
    [self.view addGestureRecognizer:selectRecognizer];

    // The main frame keeps its own Menu recognizer on the navigation controller's
    // view (it goes back to the host list). Ours must win while we are on screen.
    for (UIGestureRecognizer* other in self.navigationController.view.gestureRecognizers) {
        if ([other isKindOfClass:[UITapGestureRecognizer class]] &&
            [other.allowedPressTypes containsObject:@(UIPressTypeMenu)]) {
            [other requireGestureRecognizerToFail:menuRecognizer];
        }
    }

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationDidEnterBackground:)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];

    // Ask for a display mode that matches the streams, as a regular stream does
    [self updatePreferredDisplayModeForFrameRate:frameRate];

    // The two streams are launched one after the other (top, then bottom), so
    // their logs don't interleave during the launch. Each connection then runs
    // on its own threads.
    _launchQueue = [[NSOperationQueue alloc] init];
    _launchQueue.maxConcurrentOperationCount = 1;
    for (SplitStreamPane* pane in _panes) {
        [pane startOnQueue:_launchQueue];
    }
}

// There is nothing to focus on this screen. Being the first responder makes
// sure the presses of the remote are delivered to our gesture recognizers.
- (BOOL)canBecomeFirstResponder
{
    return YES;
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    [self becomeFirstResponder];
}

// frameRate > 0 asks for an SDR mode at that refresh rate (tvOS only switches
// if the user allowed it in its settings); 0 goes back to the default mode.
- (void)updatePreferredDisplayModeForFrameRate:(int)frameRate
{
    if (@available(tvOS 11.2, *)) {
        UIWindow* window = [[[UIApplication sharedApplication] delegate] window];
        AVDisplayManager* displayManager = [window avDisplayManager];

        if (frameRate > 0) {
            // 0 is SDR: HDR is never requested in split screen
            AVDisplayCriteria* displayCriteria = [[AVDisplayCriteria alloc] initWithRefreshRate:(float)frameRate
                                                                              videoDynamicRange:0];
            displayManager.preferredDisplayCriteria = displayCriteria;
        }
        else {
            displayManager.preferredDisplayCriteria = nil;
        }
    }
}

- (void)stopStreams
{
    if (_stopped) {
        return;
    }
    _stopped = YES;

    // Reset display mode back to default
    [self updatePreferredDisplayModeForFrameRate:0];

    [UIApplication sharedApplication].idleTimerDisabled = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:self];

    for (SplitStreamPane* pane in _panes) {
        [pane stop];
    }
}

- (void)willMoveToParentViewController:(UIViewController*)parent
{
    [super willMoveToParentViewController:parent];

    // Only clean up when we're being removed from the navigation stack
    if (parent == nil) {
        [self stopStreams];
    }
}

- (void)returnToMainFrame
{
    [self stopStreams];
    [self.navigationController popToRootViewControllerAnimated:YES];
}

- (BOOL)anyStreamRunning
{
    for (SplitStreamPane* pane in _panes) {
        if (!pane.ended) {
            return YES;
        }
    }
    return NO;
}

// Menu leaves the split screen, after a confirmation while a stream is running:
// a single press must not end two game sessions by accident.
- (void)menuPressed:(id)sender
{
    if (_stopped) {
        return;
    }

    if (![self anyStreamRunning]) {
        Log(LOG_I, @"Menu pressed with no stream running -- leaving split screen");
        [self returnToMainFrame];
        return;
    }

    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Leave Split Screen?"
                                                                   message:@"Both streams will be disconnected. The games keep running on the PCs."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Leave" style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
        Log(LOG_I, @"Leaving split screen");
        [self returnToMainFrame];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Stay" style:UIAlertActionStyleCancel handler:^(UIAlertAction* action) {
        // Make sure the presses of the remote come back to us
        [self becomeFirstResponder];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Play/Pause shows or hides the statistics of both streams
- (void)playPausePressed:(id)sender
{
    if (_stopped) {
        return;
    }

    _showStats = !_showStats;
    for (SplitStreamPane* pane in _panes) {
        [pane setStatsVisible:_showStats];
    }
}

// Select reconnects the streams that failed or ended on their own
- (void)selectPressed:(id)sender
{
    if (_stopped) {
        return;
    }

    for (SplitStreamPane* pane in _panes) {
        [pane restartOnQueue:_launchQueue];
    }
}

// This fires when the home button is pressed
- (void)applicationDidEnterBackground:(NSNotification*)notification
{
    Log(LOG_I, @"Leaving split screen immediately for backgrounding");

    // The confirmation may be on screen
    if (self.presentedViewController != nil) {
        [self dismissViewControllerAnimated:NO completion:nil];
    }
    [self returnToMainFrame];
}

@end

#endif
