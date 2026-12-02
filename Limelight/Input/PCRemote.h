//
//  PCRemote.h
//  Moonlight
//
//  PC Remote additions: a client for the PC Remote Companion service on the
//  PC (status, restart, file transfer over Tailscale) and clipboard sync with
//  Apollo while streaming.
//

#import <UIKit/UIKit.h>

@class StreamConfiguration;

NS_ASSUME_NONNULL_BEGIN

// NSUserDefaults key for the experimental "Sharper Text" (HEVC 4:4:4) option.
extern NSString* const PCRemoteYUV444Key;

typedef void (^PCRemoteJSONHandler)(NSDictionary* _Nullable json, NSString* _Nullable error);

@interface PCRemoteCompanion : NSObject

@property (nonatomic, readonly) NSString* host;

+ (NSString*)hostnameFromAddress:(NSString*)address;
- (instancetype)initWithAddress:(NSString*)address;
- (BOOL)hasToken;
- (void)setToken:(nullable NSString*)token;
- (NSMutableURLRequest*)requestWithMethod:(NSString*)method
                                     path:(NSString*)path
                                    query:(nullable NSDictionary<NSString*, NSString*>*)query;
- (void)sendRequest:(NSURLRequest*)request completion:(PCRemoteJSONHandler)completion;
- (void)getJSON:(NSString*)path
          query:(nullable NSDictionary<NSString*, NSString*>*)query
     completion:(PCRemoteJSONHandler)completion;
// Blocking version for background threads. Returns the HTTP status (0 on network error).
- (NSInteger)sendSynchronously:(NSURLRequest*)request json:(NSDictionary* _Nullable * _Nullable)json;

@end

@interface PCRemoteUI : NSObject

+ (void)showStatusForAddress:(NSString*)address from:(UIViewController*)vc;
+ (void)confirmRestartForAddress:(NSString*)address from:(UIViewController*)vc;
+ (void)showFilesForAddress:(NSString*)address from:(UIViewController*)vc;
+ (void)forgetHelperCodeForAddress:(NSString*)address from:(UIViewController*)vc;

+ (void)sendPhoneClipboardToStream:(StreamConfiguration*)config
                              from:(UIViewController*)vc
                        pasteAfter:(BOOL)paste;
+ (void)copyPCClipboardFromStream:(StreamConfiguration*)config from:(UIViewController*)vc;

+ (void)showMessage:(NSString*)message title:(nullable NSString*)title from:(UIViewController*)vc;

@end

NS_ASSUME_NONNULL_END
