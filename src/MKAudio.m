// Copyright 2009-2012 The MumbleKit Developers. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

#import <MumbleKit/MKAudio.h>
#import "MKUtils.h"
#import "MKAudioDevice.h"
#import "MKAudioInput.h"
#import "MKAudioOutput.h"
#import "MKAudioOutputSidetone.h"
#import <MumbleKit/MKConnection.h>

#if TARGET_OS_IPHONE == 1
# import "MKVoiceProcessingDevice.h"
# import "MKiOSAudioDevice.h"
#elif TARGET_OS_MAC == 1
# import "MKVoiceProcessingDevice.h"
# import "MKMacAudioDevice.h"
#endif

#import <AudioUnit/AudioUnit.h>
#import <AudioUnit/AUComponent.h>
#import <AudioToolbox/AudioToolbox.h>

#if TARGET_OS_IPHONE == 1
#import <AVFoundation/AVFoundation.h>
#endif

#if TARGET_OS_IPHONE || TARGET_IPHONE_SIMULATOR
#import <UIKit/UIKit.h>
#endif

NSString *MKAudioDidRestartNotification = @"MKAudioDidRestartNotification";

@interface MKAudio () {
    id<MKAudioDelegate>      _delegate;
    MKAudioDevice            *_audioDevice;
    MKAudioInput             *_audioInput;
    MKAudioOutput            *_audioOutput;
    MKAudioOutputSidetone    *_sidetoneOutput;
    MKConnection             *_connection;
    MKAudioSettings          _audioSettings;
    BOOL                     _running;
}
- (BOOL) _audioShouldBeRunning;
@end

#if TARGET_OS_IPHONE == 1
// Audio session handling, built on AVAudioSession.
//
// This replaces the C AudioSession API (deprecated since iOS 7), whose Bluetooth
// handling (kAudioSessionProperty_OverrideCategoryEnableBluetoothInput) doesn't
// work reliably on modern iOS: headsets would often play audio, but the built-in
// mic stayed active, or the route flipped back to the speaker after a reconnect.

// Pick the best available input: a Bluetooth headset (HFP) first, then a wired
// headset or USB mic, otherwise let iOS decide (the built-in mic).
static void MKAudio_SelectPreferredInput(void) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSArray *rank = @[ AVAudioSessionPortBluetoothHFP, AVAudioSessionPortHeadsetMic, AVAudioSessionPortUSBAudio, AVAudioSessionPortCarAudio ];
    AVAudioSessionPortDescription *best = nil;
    NSUInteger bestRank = NSNotFound;
    for (AVAudioSessionPortDescription *port in [session availableInputs]) {
        NSUInteger r = [rank indexOfObject:[port portType]];
        if (r != NSNotFound && r < bestRank) {
            best = port;
            bestRank = r;
        }
    }

    // Only touch the preferred input if it actually changes, so we don't
    // trigger route-change notifications (and audio restarts) in a loop.
    AVAudioSessionPortDescription *current = [session preferredInput];
    if (best == current || [[best UID] isEqualToString:[current UID]]) {
        return;
    }

    NSError *err = nil;
    if (![session setPreferredInput:best error:&err]) {
        NSLog(@"MKAudio: unable to set preferred input %@: %@", [best portName], err);
    } else {
        NSLog(@"MKAudio: preferred input is now %@", best ? [best portName] : @"system default");
    }
}

static void MKAudio_UpdateAudioSessionSettings(MKAudio *audio) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    MKAudioSettings settings;
    [audio readAudioSettings:&settings];

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // AllowBluetooth (renamed AllowBluetoothHFP in the iOS 26 SDK) enables
    // two-way headset audio. AllowBluetoothA2DP lets output-only devices
    // (car stereos, speakers) work when no HFP device is present.
    AVAudioSessionCategoryOptions opts = AVAudioSessionCategoryOptionMixWithOthers
                                       | AVAudioSessionCategoryOptionAllowBluetooth
                                       | AVAudioSessionCategoryOptionAllowBluetoothA2DP;
#pragma clang diagnostic pop
    // Play through the loudspeaker unless a headset is connected, or the user
    // prefers the receiver (earpiece).
    if (!settings.preferReceiverOverSpeaker) {
        opts |= AVAudioSessionCategoryOptionDefaultToSpeaker;
    }

    NSError *err = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault options:opts error:&err]) {
        NSLog(@"MKAudio: unable to set audio session category: %@", err);
    }

    // The session can reject this (e.g. a Bluetooth HFP link runs at 16kHz).
    // That's fine: the audio units convert to SAMPLE_RATE for us.
    if (![session setPreferredSampleRate:SAMPLE_RATE error:&err]) {
        NSLog(@"MKAudio: unable to set preferred sample rate: %@", err);
    }
    // Mumble works in 10ms frames.
    if (![session setPreferredIOBufferDuration:0.01 error:&err]) {
        NSLog(@"MKAudio: unable to set preferred IO buffer duration: %@", err);
    }

    MKAudio_SelectPreferredInput();
}

static void MKAudio_SetupAudioSession(MKAudio *audio) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    NSOperationQueue *main = [NSOperationQueue mainQueue];

    MKAudio_UpdateAudioSessionSettings(audio);

    // Phone calls, Siri, alarms, etc.
    [nc addObserverForName:AVAudioSessionInterruptionNotification object:session queue:main usingBlock:^(NSNotification *note) {
        NSUInteger type = [[[note userInfo] objectForKey:AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeBegan) {
            NSLog(@"MKAudio: interruption began");
            [audio stop];
        } else if (type == AVAudioSessionInterruptionTypeEnded) {
            NSLog(@"MKAudio: interruption ended");
            // Unlike a media app, we resume regardless of the ShouldResume hint:
            // being in a voice channel is an ongoing session the user expects back.
            if ([audio _audioShouldBeRunning]) {
                [audio restart];
            }
        }
    }];

    // Headsets connecting and disconnecting.
    [nc addObserverForName:AVAudioSessionRouteChangeNotification object:session queue:main usingBlock:^(NSNotification *note) {
        NSUInteger reason = [[[note userInfo] objectForKey:AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        switch (reason) {
            case AVAudioSessionRouteChangeReasonNewDeviceAvailable:
            case AVAudioSessionRouteChangeReasonOldDeviceUnavailable:
                break;
            default:
                // Override, CategoryChange, RouteConfigurationChange, etc. are
                // mostly caused by our own session changes. Restarting on them
                // would loop.
                NSLog(@"MKAudio: audio route changed, skipping; reason=%lu", (unsigned long) reason);
                return;
        }
        if ([audio _audioShouldBeRunning]) {
            NSLog(@"MKAudio: audio route changed, restarting audio; reason=%lu", (unsigned long) reason);
            [audio restart];
        } else {
            NSLog(@"MKAudio: audio route changed, stopping audio (because delegate said so); reason=%lu", (unsigned long) reason);
            [audio stop];
        }
    }];

    // The media server crashed: all audio objects are invalid and must be rebuilt.
    [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:session queue:main usingBlock:^(NSNotification *note) {
        NSLog(@"MKAudio: media services were reset");
        if ([audio _audioShouldBeRunning]) {
            [audio restart];
        } else {
            MKAudio_UpdateAudioSessionSettings(audio);
        }
    }];
}
#else
static void MKAudio_SetupAudioSession(MKAudio *audio) {
    (void) audio;
}

static void MKAudio_UpdateAudioSessionSettings(MKAudio *audio) {
    (void) audio;
}
#endif

@implementation MKAudio

+ (MKAudio *) sharedAudio {
    static dispatch_once_t pred;
    static MKAudio *audio;

    dispatch_once(&pred, ^{
        audio = [[MKAudio alloc] init];
        MKAudio_SetupAudioSession(audio);
    });

    return audio;
}

- (void) setDelegate:(id<MKAudioDelegate>)delegate {
    @synchronized(self) {
        _delegate = delegate;
    }
}

- (id<MKAudioDelegate>) delegate {
    id<MKAudioDelegate> delegate;
    @synchronized(self) {
        delegate = _delegate;
    }
    return delegate;
}

// Read the current audio engine settings
- (void) readAudioSettings:(MKAudioSettings *)settings {
    if (settings == NULL)
        return;

    @synchronized(self) {
        memcpy(settings, &_audioSettings, sizeof(MKAudioSettings));
    }
}

// Set new settings for the audio engine
- (void) updateAudioSettings:(MKAudioSettings *)settings {
    @synchronized(self) {
        memcpy(&_audioSettings, settings, sizeof(MKAudioSettings));
    }
}

// Should audio be running?
- (BOOL) _audioShouldBeRunning {
    id<MKAudioDelegate> delegate;
    @synchronized(self) {
        delegate = _delegate;
    }
    // If a delegate is provided, we should call that.
    if ([(id)delegate respondsToSelector:@selector(audioShouldBeRunning:)]) {
        return [delegate audioShouldBeRunning:self];
    }
    
    // If no delegate is available, or the audioShouldBeRunning:
    // method is not implemented in the delegate, fall back to something
    // relatively sane.
#if TARGET_OS_IPHONE == 1
    return [[UIApplication sharedApplication] applicationState] == UIApplicationStateActive;
#else
    return YES;
#endif
}

// Has MKAudio been started?
- (BOOL) isRunning {
    return _running;
}

// Stop the audio engine
- (void) stop {
    @synchronized(self) {
        [_audioInput release];
        _audioInput = nil;
        [_audioOutput release];
        _audioOutput = nil;
        [_audioDevice teardownDevice];
        [_audioDevice release];
        _audioDevice = nil;
        [_sidetoneOutput release];
        _sidetoneOutput = nil;
        _running = NO;
    }
#if TARGET_OS_IPHONE == 1
    [[AVAudioSession sharedInstance] setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
#endif
}

// Start the audio engine
- (void) start {
#if TARGET_OS_IPHONE == 1
    NSError *err = nil;
    if (![[AVAudioSession sharedInstance] setActive:YES error:&err]) {
        NSLog(@"MKAudio: unable to activate audio session: %@", err);
    }
    // Routes are only fully known once the session is active.
    MKAudio_SelectPreferredInput();
#endif
    @synchronized(self) {
#if TARGET_OS_IPHONE == 1
        if ([[MKAudio sharedAudio] echoCancellationAvailable] && _audioSettings.enableEchoCancellation) {
            _audioDevice = [[MKVoiceProcessingDevice alloc] initWithSettings:&_audioSettings];
        } else {
            _audioDevice = [[MKiOSAudioDevice alloc] initWithSettings:&_audioSettings];
        }
#elif TARGET_OS_MAC == 1
        _audioDevice = [[MKMacAudioDevice alloc] initWithSettings:&_audioSettings];
#else
# error Missing MKAudioDevice
#endif
        [_audioDevice setupDevice];
        _audioInput = [[MKAudioInput alloc] initWithDevice:_audioDevice andSettings:&_audioSettings];
        [_audioInput setMainConnectionForAudio:_connection];
        _audioOutput = [[MKAudioOutput alloc] initWithDevice:_audioDevice andSettings:&_audioSettings];
        if (_audioSettings.enableSideTone) {
            _sidetoneOutput = [[MKAudioOutputSidetone alloc] initWithSettings:&_audioSettings];
        }
        _running = YES;
    }
}

// Restart the audio engine
- (void) restart {
    [self stop];
    MKAudio_UpdateAudioSessionSettings(self);
    [self start];
    
    [[NSNotificationCenter defaultCenter] postNotificationName:MKAudioDidRestartNotification object:self];
}

- (void) setMainConnectionForAudio:(MKConnection *)conn {
    @synchronized(self) {
        [conn retain];
        [_audioInput setMainConnectionForAudio:conn];
        [_connection release];
        _connection = conn;
    }
}

- (void) addFrameToBufferWithSession:(NSUInteger)session data:(NSData *)data sequence:(NSUInteger)seq type:(MKUDPMessageType)msgType {
    @synchronized(self) {
        [_audioOutput addFrameToBufferWithSession:session data:data sequence:seq type:msgType];
    }
}

- (MKAudioOutputSidetone *) sidetoneOutput {
    return _sidetoneOutput;
}

- (MKTransmitType) transmitType {
    @synchronized(self) {
        return _audioSettings.transmitType;
    }
}

- (BOOL) forceTransmit {
    @synchronized(self) {
        return [_audioInput forceTransmit];
    }
}

- (void) setForceTransmit:(BOOL)flag {
    @synchronized(self) {
        [_audioInput setForceTransmit:flag];
    }
}

- (float) speechProbablity {
    @synchronized(self) {
        return [_audioInput speechProbability];
    }
}

- (float) peakCleanMic {
    @synchronized(self) {
        return [_audioInput peakCleanMic];
    }
}

- (void) setSelfMuted:(BOOL)selfMuted {
    @synchronized(self) {
        [_audioInput setSelfMuted:selfMuted];
    }
}

- (void) setSuppressed:(BOOL)suppressed {
    @synchronized(self) {
        [_audioInput setSuppressed:suppressed];
    }
}

- (void) setMuted:(BOOL)muted {
    @synchronized(self) {
        [_audioInput setMuted:muted];
    }
}

- (BOOL) echoCancellationAvailable {
#if TARGET_OS_IPHONE || TARGET_IPHONE_SIMULATOR
    // The voice processing unit's echo canceller is tuned for the built-in mic.
    // Headsets do their own echo handling.
    NSArray *inputs = [[[AVAudioSession sharedInstance] currentRoute] inputs];
    if ([inputs count] > 0 && [[[inputs objectAtIndex:0] portType] isEqualToString:AVAudioSessionPortBuiltInMic])
        return YES;
#endif
    return NO;
}

- (NSDictionary *) copyAudioOutputMixerDebugInfo {
    return [_audioOutput copyMixerInfo];
}

@end
