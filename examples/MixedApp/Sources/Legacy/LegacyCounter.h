#import <Foundation/Foundation.h>
#import "ProbeConfig.h"

NS_ASSUME_NONNULL_BEGIN
@interface LegacyCounter : NSObject
@property (nonatomic, readonly) NSInteger value;
- (void)increment;
@end
NS_ASSUME_NONNULL_END
