#import "AmarWaveRinging.h"

#if TARGET_OS_IOS
#import <UIKit/UIKit.h>

static NSString *const kStore = @"amarwave-calls";
static const NSTimeInterval kAsk = 2;
/** So long CallKit may take to show a call, and to turn on the sound. Sometimes it never says so. */
static const NSTimeInterval kCallKit = 3;
/** So long the app may take to start and to take the answered call. */
static const NSTimeInterval kConnect = 60;

/** The audio session of LiveKit. By name, as apps without calls do not have it. */
@protocol AmarWaveMediaSession
+ (id<AmarWaveMediaSession>)sharedInstance;
- (void)audioSessionDidActivate:(AVAudioSession *)session;
- (void)audioSessionDidDeactivate:(AVAudioSession *)session;
@end

static id<AmarWaveMediaSession> mediaSession(void) {
  Class<AmarWaveMediaSession> kind = NSClassFromString(@"LKRTCAudioSession") ?: NSClassFromString(@"RTCAudioSession");
  return [kind sharedInstance];
}

static void onMain(void (^what)(void)) {
  if (NSThread.isMainThread) what();
  else dispatch_async(dispatch_get_main_queue(), what);
}

static void after(NSTimeInterval seconds, void (^what)(void)) {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), what);
}

@implementation AmarWaveRinging {
  PKPushRegistry *_registry;
  CXProvider *_provider;
  CXCallController *_controller;

  // The call that CallKit shows now.
  NSUUID *_uuid;
  NSDictionary *_call;
  BOOL _answered; // the user answered
  BOOL _ready;    // and the sound is on
  BOOL _taken;    // and the app has the call
  BOOL _muted;

  NSTimer *_timer;
  BOOL _asking;
  UIBackgroundTaskIdentifier _awake;

  // The last one that stopped ringing, as its push can come later.
  NSString *_overId;
  NSInteger _overVersion;
}

+ (AmarWaveRinging *)shared {
  static AmarWaveRinging *shared;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ shared = [self new]; });
  return shared;
}

/** The push starts a closed app, and iOS wants to see the call before the rest of the app runs. */
+ (void)load {
  [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:nil
                                              usingBlock:^(NSNotification *note) {
    // After a restart of the iPhone nothing can be read until it is unlocked once.
    if (self.shared.store[@"api"] || !UIApplication.sharedApplication.protectedDataAvailable) [self.shared listen];
  }];
}

- (instancetype)init {
  if (self = [super init]) _awake = UIBackgroundTaskInvalid;
  return self;
}

// ─── What the app wants ──────────────────────────────────────────────────────

- (NSDictionary *)store {
  return [NSUserDefaults.standardUserDefaults dictionaryForKey:kStore] ?: @{};
}

- (void)keep:(nullable id)value as:(NSString *)name {
  NSMutableDictionary *store = [self.store mutableCopy];
  store[name] = value;
  [NSUserDefaults.standardUserDefaults setObject:store forKey:kStore];
}

/** Is this app built for it? Without `voip` iOS ends an app that asks for the address. */
- (BOOL)canRing {
#if TARGET_OS_SIMULATOR
  return NO; // it has no CallKit
#else
  NSArray *modes = [NSBundle.mainBundle objectForInfoDictionaryKey:@"UIBackgroundModes"];
  return [modes isKindOfClass:NSArray.class] && [modes containsObject:@"voip"];
#endif
}

- (void)setApi:(NSString *)api texts:(NSDictionary *)texts {
  [self keep:api as:@"api"];
  [self keep:texts as:@"texts"];
  if (api) {
    [self listen];
    _provider.configuration = self.configuration;
  } else {
    _registry.desiredPushTypes = nil; // Apple tells AmarWave that the address is gone
    _token = nil;
  }
}

- (void)setNames:(NSDictionary *)names {
  [self keep:names as:@"names"];
}

// ─── Messages of AmarWave ────────────────────────────────────────────────────

- (void)listen {
  if (!self.canRing) return;
  if (!_registry) {
    _registry = [[PKPushRegistry alloc] initWithQueue:dispatch_get_main_queue()];
    _registry.delegate = self;
  }
  _registry.desiredPushTypes = [NSSet setWithObject:PKPushTypeVoIP];
}

- (void)pushRegistry:(PKPushRegistry *)registry didUpdatePushCredentials:(PKPushCredentials *)credentials forType:(PKPushType)type {
  NSMutableString *token = [NSMutableString string];
  const uint8_t *bytes = credentials.token.bytes;
  for (NSUInteger i = 0; i < credentials.token.length; i++) [token appendFormat:@"%02x", bytes[i]];
  _token = token;
  if (self.tell) self.tell(@"AmarWaveCallToken", token);
}

- (void)pushRegistry:(PKPushRegistry *)registry didInvalidatePushTokenForType:(PKPushType)type {
  _token = nil;
}

- (void)pushRegistry:(PKPushRegistry *)registry didReceiveIncomingPushWithPayload:(PKPushPayload *)payload
             forType:(PKPushType)type withCompletionHandler:(void (^)(void))completion {
  [self pushed:payload.dictionaryPayload[@"amarwave_call"] done:completion];
}

/** iOS ends the app, and later sends nothing more, when a push does not show a call. So each one does. */
- (void)pushed:(id)news done:(void (^)(void))done {
  NSDictionary *call = [self read:news];
  BOOL same = call && [call[@"id"] isEqual:_call[@"id"]];
  if (!same && call && ![self isOver:call] && !_answered) {
    [self show:call done:^(BOOL shown) { done(); }];
    return;
  }
  // The call that CallKit has already: it refuses the second one, and nobody sees that.
  // Or one that is over, unknown, or comes during another call.
  NSUUID *uuid = same ? _uuid : NSUUID.UUID;
  CXProvider *provider = self.provider;
  [provider reportNewIncomingCallWithUUID:uuid update:[self update:call] completion:^(NSError *error) {
    onMain(^{
      if (!same) [provider reportCallWithUUID:uuid endedAtDate:nil reason:CXCallEndedReasonRemoteEnded];
      done();
    });
  }];
}

- (void)ring:(NSDictionary *)news done:(void (^)(BOOL))done {
  NSDictionary *call = [self read:news];
  if (!self.canRing || !self.store[@"api"] || !call) return done(NO);
  if ([call[@"id"] isEqual:_call[@"id"]]) return done(YES);
  if (_answered) return done(NO);
  // The app has asked AmarWave, or just heard from it. But the user may have declined a moment ago.
  if ([self isOver:call]) return done(YES);
  __block BOOL told = NO;
  void (^once)(BOOL) = ^(BOOL rings) {
    if (told) return;
    told = YES;
    done(rings);
  };
  [self show:call done:once];
  NSUUID *uuid = _uuid;
  after(kCallKit, ^{
    if (told) return;
    if ([uuid isEqual:self->_uuid]) { // no answer of CallKit
      [self forget:NO];
      [self.provider reportCallWithUUID:uuid endedAtDate:nil reason:CXCallEndedReasonFailed];
    }
    once(NO);
  });
}

/** A call with everything that is used here, or nil. */
- (nullable NSDictionary *)read:(id)news {
  if (![news isKindOfClass:NSDictionary.class]) return nil;
  for (NSString *name in @[@"id", @"by", @"user", @"key"]) {
    if (![news[name] isKindOfClass:NSString.class]) return nil;
  }
  NSMutableDictionary *call = [NSMutableDictionary dictionary];
  for (NSString *name in @[@"id", @"by", @"user", @"key"]) call[name] = news[name];
  for (NSString *name in @[@"video", @"version", @"seconds"]) {
    call[name] = [news[name] isKindOfClass:NSNumber.class] ? news[name] : @0;
  }
  return call;
}

- (BOOL)isOver:(NSDictionary *)call {
  return [call[@"id"] isEqual:_overId] && [call[@"version"] integerValue] <= _overVersion;
}

// ─── What the user sees ──────────────────────────────────────────────────────

- (CXProvider *)provider {
  if (!_provider) {
    _provider = [[CXProvider alloc] initWithConfiguration:self.configuration];
    [_provider setDelegate:self queue:nil];
  }
  return _provider;
}

- (CXProviderConfiguration *)configuration {
  CXProviderConfiguration *c;
  if (@available(iOS 14.0, *)) {
    c = [CXProviderConfiguration new];
  } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    c = [[CXProviderConfiguration alloc] initWithLocalizedName:[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: @""];
#pragma clang diagnostic pop
  }
  c.supportsVideo = YES;
  c.maximumCallGroups = 1;
  c.maximumCallsPerCallGroup = 1;
  c.supportedHandleTypes = [NSSet setWithObject:@(CXHandleTypeGeneric)];
  NSString *icon = self.store[@"texts"][@"icon"];
  UIImage *image = icon ? [UIImage imageNamed:icon] : nil;
  if (image) c.iconTemplateImageData = UIImagePNGRepresentation(image);
  return c;
}

- (CXCallUpdate *)update:(nullable NSDictionary *)call {
  NSString *by = call[@"by"] ?: @"";
  id name = self.store[@"names"][by];
  CXCallUpdate *update = [CXCallUpdate new];
  update.remoteHandle = [[CXHandle alloc] initWithType:CXHandleTypeGeneric value:by];
  update.localizedCallerName = [name isKindOfClass:NSString.class] ? name : by;
  update.hasVideo = [call[@"video"] boolValue];
  update.supportsHolding = NO; // for a normal phone call the user ends this one
  update.supportsGrouping = NO;
  update.supportsUngrouping = NO;
  update.supportsDTMF = NO;
  return update;
}

- (void)show:(NSDictionary *)call done:(void (^)(BOOL))done {
  [self end:CXCallEndedReasonUnanswered]; // one that rang before
  NSUUID *uuid = _uuid = NSUUID.UUID;
  _call = call;
  [self watch];
  [self.provider reportNewIncomingCallWithUUID:uuid update:[self update:call] completion:^(NSError *error) {
    onMain(^{
      if (error) NSLog(@"[AmarWave] The iPhone does not ring: %@", error); // as with Do Not Disturb
      if (error && [uuid isEqual:self->_uuid]) [self forget:NO];
      done(!error);
    });
  }];
}

/** Apple wants no second push when the caller gives up. So the iPhone asks while it rings. */
- (void)watch {
  [self stayAwake];
  NSUUID *uuid = _uuid;
  NSDate *last = [NSDate dateWithTimeIntervalSinceNow:[_call[@"seconds"] doubleValue] ?: 45];
  __weak typeof(self) weak = self;
  _timer = [NSTimer scheduledTimerWithTimeInterval:kAsk repeats:YES block:^(NSTimer *timer) {
    typeof(self) me = weak;
    if (!me || ![uuid isEqual:me->_uuid]) return [timer invalidate];
    if (last.timeIntervalSinceNow <= 0) [me end:CXCallEndedReasonUnanswered];
    else [me ask];
  }];
  [self ask];
}

- (void)ask {
  if (_asking) return;
  NSUUID *uuid = _uuid;
  NSString *user = _call[@"user"];
  _asking = [self post:@"state" call:_call done:^(NSInteger status, NSDictionary *call) {
    self->_asking = NO;
    if (![uuid isEqual:self->_uuid] || self->_answered) return;
    if (status == 404 || status == 410) return [self end:CXCallEndedReasonRemoteEnded];
    NSDictionary *people = call[@"people"];
    NSString *state = [people isKindOfClass:NSDictionary.class] ? people[user] : nil;
    if (![state isKindOfClass:NSString.class] || [state isEqual:@"ringing"]) return;
    [self end:[state isEqual:@"in"] ? CXCallEndedReasonAnsweredElsewhere
             : [state isEqual:@"rejected"] ? CXCallEndedReasonDeclinedElsewhere : CXCallEndedReasonRemoteEnded];
  }];
}

- (void)end:(CXCallEndedReason)reason {
  NSUUID *uuid = _uuid;
  if (!uuid) return;
  [self forget:YES];
  [self.provider reportCallWithUUID:uuid endedAtDate:nil reason:reason];
}

- (void)forget:(BOOL)over {
  if (over) {
    _overId = _call[@"id"];
    _overVersion = [_call[@"version"] integerValue];
  }
  [_timer invalidate];
  _timer = nil;
  _uuid = nil;
  _call = nil;
  _answered = _ready = _taken = _muted = _asking = NO;
  [self rest];
}

// ─── What the user does ──────────────────────────────────────────────────────

- (void)provider:(CXProvider *)provider performAnswerCallAction:(CXAnswerCallAction *)action {
  if (![action.callUUID isEqual:_uuid]) return [action fail];
  NSUUID *uuid = _uuid;
  [_timer invalidate];
  _timer = nil;
  _answered = YES;
  // Only prepared: CallKit turns it on.
  BOOL video = [_call[@"video"] boolValue];
  NSError *error;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  AVAudioSessionCategoryOptions options = AVAudioSessionCategoryOptionAllowBluetooth;
#pragma clang diagnostic pop
  if (video) options |= AVAudioSessionCategoryOptionDefaultToSpeaker;
  if (![AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayAndRecord
                                             mode:video ? AVAudioSessionModeVideoChat : AVAudioSessionModeVoiceChat
                                          options:options error:&error]) NSLog(@"[AmarWave] sound: %@", error);
  [action fulfill];
  after(kCallKit, ^{
    if (![uuid isEqual:self->_uuid] || self->_ready) return;
    NSLog(@"[AmarWave] CallKit did not turn on the sound");
    [AVAudioSession.sharedInstance setActive:YES error:nil];
    [self ready];
  });
  after(kConnect, ^{ if ([uuid isEqual:self->_uuid] && !self->_taken) [self end:CXCallEndedReasonFailed]; });
}

/** The app starts the microphone, and behind the lock screen that works only when the sound is on. */
- (void)ready {
  if (!_answered || _ready) return;
  _ready = YES;
  if (self.tell) self.tell(@"AmarWaveCallAnswer", nil);
}

- (NSDictionary *)takeAnswered {
  if (!_ready || _taken) return nil;
  _taken = YES;
  return _call;
}

- (void)provider:(CXProvider *)provider performEndCallAction:(CXEndCallAction *)action {
  if ([action.callUUID isEqual:_uuid]) {
    NSDictionary *call = _call;
    BOOL taken = _taken;
    [self forget:YES];
    if (taken) {
      if (self.tell) self.tell(@"AmarWaveCallHangUp", nil);
    } else { // without opening the app
      [self stayAwake];
      if (![self post:@"reject" call:call done:^(NSInteger status, NSDictionary *view) { if (!self->_uuid) [self rest]; }]) [self rest];
    }
  }
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performSetMutedCallAction:(CXSetMutedCallAction *)action {
  if (![action.callUUID isEqual:_uuid]) return [action fail];
  if (action.muted != _muted) {
    _muted = action.muted;
    if (self.tell) self.tell(@"AmarWaveCallMute", @(_muted));
  }
  [action fulfill];
}

- (void)providerDidReset:(CXProvider *)provider {
  BOOL taken = _taken;
  [self forget:YES];
  if (taken && self.tell) self.tell(@"AmarWaveCallHangUp", nil);
}

- (void)provider:(CXProvider *)provider didActivateAudioSession:(AVAudioSession *)session {
  [mediaSession() audioSessionDidActivate:session];
  [self ready];
}

- (void)provider:(CXProvider *)provider didDeactivateAudioSession:(AVAudioSession *)session {
  [mediaSession() audioSessionDidDeactivate:session];
}

// ─── What the app says ────────────────────────────────────────────────────

- (void)over:(NSString *)callId reason:(NSString *)reason {
  if (![callId isEqual:_call[@"id"]]) return;
  NSNumber *known = @{
    @"missed": @(CXCallEndedReasonUnanswered),
    @"answered on another device": @(CXCallEndedReasonAnsweredElsewhere),
    @"could not connect": @(CXCallEndedReasonFailed),
    @"connection lost": @(CXCallEndedReasonFailed),
  }[reason];
  [self end:known ? known.integerValue : CXCallEndedReasonRemoteEnded];
}

- (void)setMuted:(BOOL)muted {
  if (!_taken || muted == _muted) return;
  _muted = muted;
  [self request:[[CXSetMutedCallAction alloc] initWithCallUUID:_uuid muted:muted]];
}

- (void)request:(CXAction *)action {
  if (!_controller) _controller = [CXCallController new];
  [_controller requestTransactionWithAction:action completion:^(NSError *error) {
    if (error) NSLog(@"[AmarWave] CallKit: %@", error);
  }];
}

// ─── Inside ──────────────────────────────────────────────────────────────────

/** `done` comes on the main thread, with status 0 when there is no answer. NO: the address is not known. */
- (BOOL)post:(NSString *)what call:(NSDictionary *)call done:(void (^)(NSInteger status, NSDictionary *_Nullable call))done {
  NSString *api = self.store[@"api"];
  NSString *callId = [call[@"id"] stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
  NSURL *url = api ? [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/v1/calls/%@/%@", api, callId, what]] : nil;
  if (!url) return NO;
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:8];
  request.HTTPMethod = @"POST";
  [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"user_id": call[@"user"], @"key": call[@"key"]} options:0 error:nil];
  [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    id answer = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    for (NSString *name in @[@"data", @"call"]) answer = [answer isKindOfClass:NSDictionary.class] ? answer[name] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{ done(status, [answer isKindOfClass:NSDictionary.class] ? answer : nil); });
  }] resume];
  return YES;
}

/** Without this, iOS may stop the app in the background before it has asked or declined. */
- (void)stayAwake {
  if (_awake != UIBackgroundTaskInvalid) return;
  _awake = [UIApplication.sharedApplication beginBackgroundTaskWithName:kStore expirationHandler:^{ [self rest]; }];
}

- (void)rest {
  if (_awake == UIBackgroundTaskInvalid) return;
  UIBackgroundTaskIdentifier awake = _awake;
  _awake = UIBackgroundTaskInvalid;
  [UIApplication.sharedApplication endBackgroundTask:awake];
}

@end

#endif
