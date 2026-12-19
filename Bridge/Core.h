#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Core calls these blocks synchronously on its worker thread.
typedef void (^QVEvent)(NSString *name, NSString *detail, BOOL fatal);
/// A nil callback disables posture. A nil response declines the entire request.
typedef NSData * _Nullable (^QVPostureResponder)(NSData *request);
typedef int (^QVEstablish)(NSArray<NSString *> *addresses, NSArray<NSString *> *routes,
                           NSArray<NSString *> *resolvers, NSInteger mtu);

@interface QVCore : NSObject
/// Validate a self-contained certificate profile without connecting.
+ (BOOL)accepts:(NSData *)profile;
- (void)run:(NSData *)profile
 shareDeviceInfo:(BOOL)shareDeviceInfo
 connectIdentity:(BOOL)connectIdentity
    posture:(nullable QVPostureResponder)posture
      event:(QVEvent)event
  establish:(QVEstablish)establish;
- (void)stop;
- (void)pause;
- (void)resume;
- (void)reconnect;
@end
NS_ASSUME_NONNULL_END
