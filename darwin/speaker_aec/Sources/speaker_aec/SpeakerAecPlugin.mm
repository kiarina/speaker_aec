// Method channel `speaker_aec` (macOS and iOS): the app's one audio output. The voices
// are mixed by speaker_mixer and played through an AVAudioEngine of the
// app's own; what it hands that engine is AEC3's reference, and the
// microphone's PCM (recorded by the caller, 48 kHz mono PCM16) is cleaned by
// the same AEC3. Opens no microphone.
#import "SpeakerAecPlugin.h"

#import <AVFoundation/AVFoundation.h>
#if TARGET_OS_OSX
#import <CoreAudio/CoreAudio.h>
#else
#import <UIKit/UIKit.h>
#endif

#include <vector>

#include "speaker_mixer.h"

#if TARGET_OS_OSX
/// The system's default input or output: its name and whether it is
/// Bluetooth (an input there drops to a 16 kHz headset profile, or stays
/// silent when another device is named).
static NSDictionary* DefaultDevice(bool input) {
  AudioObjectPropertyAddress address = {
      input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
      kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  AudioDeviceID device = 0;
  UInt32 size = sizeof(device);
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &device) != noErr) return @{};
  address.mSelector = kAudioObjectPropertyName;
  CFStringRef name = nullptr;
  size = sizeof(name);
  NSString* label = @"";
  if (AudioObjectGetPropertyData(device, &address, 0, nullptr, &size, &name) == noErr && name)
    label = (__bridge_transfer NSString*)name;
  address.mSelector = kAudioDevicePropertyTransportType;
  UInt32 transport = 0;
  size = sizeof(transport);
  AudioObjectGetPropertyData(device, &address, 0, nullptr, &size, &transport);
  const bool bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE;
  return @{@"name" : label, @"bluetooth" : @(bluetooth)};
}

static NSString* DefaultOutputName(void) {
  AudioObjectPropertyAddress address = {kAudioHardwarePropertyDefaultOutputDevice,
                                        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  AudioDeviceID device = 0;
  UInt32 size = sizeof(device);
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &device) != noErr) return @"";
  address.mSelector = kAudioObjectPropertyName;
  CFStringRef name = nullptr;
  size = sizeof(name);
  if (AudioObjectGetPropertyData(device, &address, 0, nullptr, &size, &name) != noErr || !name) return @"";
  return (__bridge_transfer NSString*)name;
}
#else
/// The route's input or output: its name and whether it is Bluetooth.
static NSDictionary* DefaultDevice(bool input) {
  AVAudioSessionRouteDescription* route = AVAudioSession.sharedInstance.currentRoute;
  AVAudioSessionPortDescription* port = (input ? route.inputs : route.outputs).firstObject;
  if (!port) return @{};
  const bool bluetooth = [port.portType isEqual:AVAudioSessionPortBluetoothHFP] ||
                         [port.portType isEqual:AVAudioSessionPortBluetoothA2DP] ||
                         [port.portType isEqual:AVAudioSessionPortBluetoothLE];
  return @{@"name" : port.portName ?: @"", @"bluetooth" : @(bluetooth)};
}

static NSString* DefaultOutputName(void) {
  return AVAudioSession.sharedInstance.currentRoute.outputs.firstObject.portName ?: @"";
}

/// Whether the device has an earpiece (a receiver): an iPhone, not an iPad
/// (nor an iPhone app on an iPad or a Mac).
static BOOL HasEarpiece(void) {
  static BOOL has;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    has = [UIDevice.currentDevice.model hasPrefix:@"iPhone"] && !NSProcessInfo.processInfo.isiOSAppOnMac;
  });
  return has;
}

/// What the session's route has: a headset (wins over the choice), something
/// else that is not the phone's own (AirPlay, HDMI, a car), or neither.
static NSString* RouteKind(void) {
  NSString* kind = nil;
  for (AVAudioSessionPortDescription* port in AVAudioSession.sharedInstance.currentRoute.outputs) {
    NSString* t = port.portType;
    if ([t isEqual:AVAudioSessionPortHeadphones] || [t isEqual:AVAudioSessionPortBluetoothHFP] ||
        [t isEqual:AVAudioSessionPortBluetoothA2DP] || [t isEqual:AVAudioSessionPortBluetoothLE] ||
        [t isEqual:AVAudioSessionPortUSBAudio])
      return @"headset";
    if (![t isEqual:AVAudioSessionPortBuiltInSpeaker] && ![t isEqual:AVAudioSessionPortBuiltInReceiver])
      kind = @"other";
  }
  return kind;
}

static BOOL RouteOnSpeaker(void) {
  for (AVAudioSessionPortDescription* port in AVAudioSession.sharedInstance.currentRoute.outputs)
    if ([port.portType isEqual:AVAudioSessionPortBuiltInSpeaker]) return YES;
  return NO;
}

/// The session's category for the exit: the loudspeaker by default, the
/// earpiece (the category's own default output) when [earpiece]. A headset
/// wins over either.
static BOOL ApplyCategory(BOOL earpiece, NSError** error) {
  AVAudioSession* session = AVAudioSession.sharedInstance;
  AVAudioSessionCategoryOptions options =
      AVAudioSessionCategoryOptionAllowBluetooth | AVAudioSessionCategoryOptionAllowBluetoothA2DP;
  if (!earpiece) options |= AVAudioSessionCategoryOptionDefaultToSpeaker;
  if (![session setCategory:AVAudioSessionCategoryPlayAndRecord
                       mode:AVAudioSessionModeDefault
                    options:options
                      error:error])
    return NO;
  // An override to the loudspeaker (by someone else) would win over the
  // category's default; the earpiece needs none.
  if (earpiece) [session overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:nil];
  return YES;
}

/// The microphone (recorded by the caller) and the speaker share one session,
/// which this plugin owns while the exit runs.
static BOOL PrepareSession(BOOL earpiece, NSError** error) {
  AVAudioSession* session = AVAudioSession.sharedInstance;
  if (!ApplyCategory(earpiece && HasEarpiece(), error)) return NO;
  [session setPreferredSampleRate:48000 error:nil];
  [session setPreferredIOBufferDuration:0.01 error:nil];
  return [session setActive:YES error:error];
}
#endif

@interface SpeakerAecPlugin () {
  void* _mixer;
  int _delayMs;
  AVAudioEngine* _engine;
  AVAudioSourceNode* _node;
  std::vector<int16_t> _scratch;
  id _configObserver;
  NSString* _error;
  int64_t _restarts;
  int64_t _retries;
  uint64_t _epoch;
  FlutterMethodChannel* _channel;
  // The phone's output: the earpiece chosen (kept across start and stop),
  // the last state sent to Dart, whether this plugin turned the proximity
  // sensor on, and the session-change observer (iOS).
  BOOL _earpiece;
  NSDictionary* _output;
  BOOL _proximity;
  id _routeObserver;
  CFAbsoluteTime _reapplied;
}
@end

@implementation SpeakerAecPlugin
+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  FlutterMethodChannel* channel = [FlutterMethodChannel methodChannelWithName:@"speaker_aec"
                                                              binaryMessenger:registrar.messenger];
  SpeakerAecPlugin* plugin = [SpeakerAecPlugin new];
  plugin->_channel = channel;
#if !TARGET_OS_OSX
  // A headset connected or gone, or the session changed by someone else
  // (audioplayers setting its category): Dart hears of it, and the earpiece
  // is put back while the exit runs.
  __weak SpeakerAecPlugin* weak = plugin;
  plugin->_routeObserver = [[NSNotificationCenter defaultCenter]
      addObserverForName:AVAudioSessionRouteChangeNotification
                  object:nil
                   queue:[NSOperationQueue mainQueue]
              usingBlock:^(NSNotification* note) {
                [weak routeChanged];
              }];
#endif
  [registrar addMethodCallDelegate:plugin channel:channel];
}

- (void)dealloc {
  if (_routeObserver) [[NSNotificationCenter defaultCenter] removeObserver:_routeObserver];
  [self dispose];
}

/// Where the exit sounds, or would sound once it plays (`output`).
- (NSDictionary*)outputState {
#if TARGET_OS_OSX
  return @{@"route" : @"other", @"earpiece" : @(_earpiece), @"hasEarpiece" : @NO};
#else
  NSString* route = RouteKind();
  if (!route) route = _earpiece && HasEarpiece() ? @"earpiece" : @"speaker";
  return @{@"route" : route, @"earpiece" : @(_earpiece), @"hasEarpiece" : @(HasEarpiece())};
#endif
}

/// Sends the output to Dart when it changed, and turns the proximity sensor
/// on while the exit runs on the earpiece (off otherwise). Main thread.
- (void)refreshOutput {
#if TARGET_OS_OSX
  return;  // Not a phone: Dart listens for nothing.
#endif
  if (!NSThread.isMainThread) {
    __weak SpeakerAecPlugin* weak = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      [weak refreshOutput];
    });
    return;
  }
  NSDictionary* output = [self outputState];
#if !TARGET_OS_OSX
  const BOOL proximity = _mixer && [output[@"route"] isEqual:@"earpiece"];
  if (proximity != _proximity) {
    _proximity = proximity;
    UIDevice.currentDevice.proximityMonitoringEnabled = proximity;
  }
#endif
  if ([output isEqual:_output]) return;
  _output = output;
  [_channel invokeMethod:@"output" arguments:output];
}

#if !TARGET_OS_OSX
- (void)routeChanged {
  // Someone else moved the exit to the loudspeaker while the earpiece is
  // chosen (a category with defaultToSpeaker, an override): put it back.
  // At most a few times a second, in case the session will not stay.
  if (_mixer && _earpiece && HasEarpiece() && !RouteKind() && RouteOnSpeaker()) {
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - _reapplied > 0.3) {
      _reapplied = now;
      ApplyCategory(YES, nil);
    }
  }
  [self refreshOutput];
}
#endif

- (void)stopEngine {
  if (_configObserver) [[NSNotificationCenter defaultCenter] removeObserver:_configObserver];
  _configObserver = nil;
  [_engine stop];
  _engine = nil;
  _node = nil;
}

- (void)dispose {
  _epoch++;
  [self stopEngine];
  if (_mixer) mixer_destroy(_mixer);
  _mixer = nullptr;
#if !TARGET_OS_OSX
  if (_proximity) {
    _proximity = NO;
    if (NSThread.isMainThread) {
      UIDevice.currentDevice.proximityMonitoringEnabled = NO;
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{
        UIDevice.currentDevice.proximityMonitoringEnabled = NO;
      });
    }
  }
#endif
}

- (BOOL)startEngine:(NSError**)error {
#if !TARGET_OS_OSX
  if (!PrepareSession(_earpiece, error)) return NO;
#endif
  _engine = [AVAudioEngine new];
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:1];
  _scratch.assign(4096, 0);
  void* mixer = _mixer;
  int16_t* scratch = _scratch.data();
  _node = [[AVAudioSourceNode alloc]
      initWithFormat:format
         renderBlock:^OSStatus(BOOL* silent, const AudioTimeStamp* stamp, AVAudioFrameCount frames,
                               AudioBufferList* out) {
           float* dst = (float*)out->mBuffers[0].mData;
           for (AVAudioFrameCount done = 0; done < frames;) {
             const int n = (int)MIN((AVAudioFrameCount)4096, frames - done);
             mixer_render(mixer, scratch, n);
             for (int i = 0; i < n; ++i) dst[done + i] = scratch[i] / 32768.f;
             done += n;
           }
           *silent = NO;
           return noErr;
         }];
  [_engine attachNode:_node];
  [_engine connect:_node to:_engine.mainMixerNode format:format];
  [_engine prepare];
  if (![_engine startAndReturnError:error]) return NO;
  // The output device changed (headphones, the default output): the engine
  // stopped; it starts again on the new one.
  __weak SpeakerAecPlugin* weak = self;
  _configObserver = [[NSNotificationCenter defaultCenter]
      addObserverForName:AVAudioEngineConfigurationChangeNotification
                  object:_engine
                   queue:[NSOperationQueue mainQueue]
              usingBlock:^(NSNotification* note) {
                [weak restartEngine];
              }];
  return YES;
}

- (void)restartEngine {
  if (!_mixer) return;
  _epoch++;
  _restarts++;
  if (![self startAgain]) [self retryEngine:_epoch attempt:1];
}

- (BOOL)startAgain {
  [self stopEngine];
  NSError* error = nil;
  if ([self startEngine:&error]) {
    _error = nil;
    return YES;
  }
  _error = error.localizedDescription ?: @"the speaker did not start again";
  [self stopEngine];
  return NO;
}

/// The notification can come while the new output has no valid format yet
/// (a Bluetooth headset going away in a call): the start fails. Tries again,
/// waiting longer each time (about 9 s in all), unless the exit was stopped,
/// started or restarted since. macOS only.
- (void)retryEngine:(uint64_t)epoch attempt:(int)attempt {
#if TARGET_OS_OSX
  if (attempt > 8) return;
  __weak SpeakerAecPlugin* weak = self;
  const double delay = MIN(0.1 * (1 << (attempt - 1)), 2.0);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    SpeakerAecPlugin* me = weak;
    if (!me || me->_epoch != epoch || !me->_mixer || me->_engine) return;
    me->_retries++;
    if (![me startAgain]) [me retryEngine:epoch attempt:attempt + 1];
  });
#endif
}

- (NSDictionary*)device {
  const double latency = _engine ? _engine.outputNode.presentationLatency : 0;
  return @{
    @"device" : DefaultOutputName(),
    @"latencyMs" : @(latency * 1000),
    @"sampleRate" : @(_engine ? [_engine.outputNode outputFormatForBus:0].sampleRate : 0),
    @"channels" : @(_engine ? [_engine.outputNode outputFormatForBus:0].channelCount : 0),
  };
}

- (NSDictionary*)stats {
  NSMutableDictionary* m = [[self device] mutableCopy];
  m[@"running"] = @(_engine.isRunning);
  m[@"restarts"] = @(_restarts);
  m[@"retries"] = @(_retries);
  m[@"error"] = _error ?: @"";
  if (_mixer) {
    mixer_stats s;
    mixer_stats_get(_mixer, &s);
    NSMutableArray* voices = [NSMutableArray new];
    for (int i = 0; i < MIXER_VOICES; ++i) {
      const auto& v = s.voice[i];
      [voices addObject:@{
        @"queued" : @(v.queued_samples), @"pushed" : @(v.pushed_samples), @"played" : @(v.played_samples),
        @"underflow" : @(v.underflow_samples), @"overflow" : @(v.overflow_samples), @"primed" : @(v.primed != 0),
      }];
    }
    m[@"voices"] = voices;
    m[@"rendered"] = @(s.rendered_samples);
    m[@"audible"] = @(s.audible_samples);
    m[@"clipped"] = @(s.clipped_samples);
    m[@"referenceBlocks"] = @(s.reference_blocks);
    m[@"referenceDropped"] = @(s.reference_dropped_samples);
    m[@"captured"] = @(s.capture_samples);
    m[@"dspErrors"] = @(s.dsp_errors);
  }
  return m;
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
  NSDictionary* a = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
  NSString* method = call.method;
  if ([method isEqual:@"start"]) {
    [self dispose];
    _delayMs = a[@"delayMs"] ? [a[@"delayMs"] intValue] : 80;
    _error = nil;
    _mixer = mixer_create(_delayMs);
    if (!_mixer) {
      result([FlutterError errorWithCode:@"speaker_aec" message:@"AEC3 could not be created" details:nil]);
      return;
    }
    NSError* error = nil;
    if (![self startEngine:&error]) {
      [self dispose];
      result([FlutterError errorWithCode:@"speaker_aec"
                                 message:error.localizedDescription ?: @"the speaker did not start"
                                 details:nil]);
      return;
    }
    [self refreshOutput];
    result([self device]);
    return;
  }
  if ([method isEqual:@"setEarpiece"]) {
    _earpiece = [a[@"on"] boolValue];
#if !TARGET_OS_OSX
    if (_mixer && HasEarpiece()) ApplyCategory(_earpiece, nil);
#endif
    [self refreshOutput];
    result(nil);
    return;
  }
  if ([method isEqual:@"output"]) {
    result([self outputState]);
    return;
  }
  if ([method isEqual:@"route"]) {
    result(@{@"input" : DefaultDevice(true), @"output" : DefaultDevice(false)});
    return;
  }
  if ([method isEqual:@"stop"]) {
    [self dispose];
    [self refreshOutput];
    result(nil);
    return;
  }
  if (!_mixer) {
    result([FlutterError errorWithCode:@"speaker_aec" message:@"start first" details:nil]);
    return;
  }
  const int voice = [a[@"voice"] intValue];
  if ([method isEqual:@"stats"]) {
    result([self stats]);
    return;
  }
  if ([method isEqual:@"flush"]) {
    mixer_flush(_mixer, voice);
    result(nil);
    return;
  }
  if ([method isEqual:@"pending"]) {
    result(@(mixer_pending(_mixer, voice)));
    return;
  }
  if ([method isEqual:@"prime"]) {
    mixer_set_prime(_mixer, voice, [a[@"samples"] intValue]);
    result(nil);
    return;
  }
  FlutterStandardTypedData* data = a[@"bytes"];
  if (![data isKindOfClass:FlutterStandardTypedData.class] || data.data.length % 2) {
    result([FlutterError errorWithCode:@"speaker_aec" message:@"expected PCM16 bytes" details:nil]);
    return;
  }
  const int n = (int)(data.data.length / 2);
  if ([method isEqual:@"push"]) {
    if (mixer_push(_mixer, voice, (const int16_t*)data.data.bytes, n) != 0) {
      result([FlutterError errorWithCode:@"speaker_aec" message:@"no such voice" details:nil]);
      return;
    }
    result(nil);
    return;
  }
  if ([method isEqual:@"capture"]) {
    const int capacity = n + 480;
    NSMutableData* out = [NSMutableData dataWithLength:capacity * 2];
    const int written = mixer_capture(_mixer, (const int16_t*)data.data.bytes, n, (int16_t*)out.mutableBytes, capacity);
    out.length = written * 2;
    result([FlutterStandardTypedData typedDataWithBytes:out]);
    return;
  }
  result(FlutterMethodNotImplemented);
}
@end
