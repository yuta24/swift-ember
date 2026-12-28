#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface LOMCounter : NSObject
@property (nonatomic, readonly) NSInteger value;
- (void)bump;
@end
NS_ASSUME_NONNULL_END
