#import <Foundation/Foundation.h>

#if TARGET_OS_IOS
#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
#import <PushKit/PushKit.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * A call that rings while the app is closed or the iPhone is locked. All of this works
 * without the app itself, which needs some seconds to start. Use it on the main thread.
 */
@interface AmarWaveRinging : NSObject <PKPushRegistryDelegate, CXProviderDelegate>

@property (class, readonly) AmarWaveRinging *shared;

/** What the app must hear: AmarWaveCallToken, AmarWaveCallAnswer, AmarWaveCallMute, AmarWaveCallHangUp. */
@property (nonatomic, copy, nullable) void (^tell)(NSString *event, id _Nullable body);

/** The address of this iPhone for calls, or nil as long as Apple did not give one. */
@property (nonatomic, readonly, nullable) NSString *token;

/** The address of AmarWave and the texts of the app. Without an address the iPhone does not ring. */
- (void)setApi:(nullable NSString *)api texts:(nullable NSDictionary *)texts;
- (void)setNames:(NSDictionary *)names;

/** Rings for a call that came over the connection of the app. NO: it cannot, the app must ring. */
- (void)ring:(NSDictionary *)call done:(void (^)(BOOL rings))done;

/** The call that the user answered, once, or nil. */
- (nullable NSDictionary *)takeAnswered;

/** The app says that this call is over. */
- (void)over:(NSString *)callId reason:(NSString *)reason;

/** The user turned the microphone off or on in the app. */
- (void)setMuted:(BOOL)muted;

@end

NS_ASSUME_NONNULL_END

#endif
