#import "LocalObjCModule.h"

@implementation LOMCounter {
    NSInteger _value;
}
- (NSInteger)value { return _value; }
- (void)bump { _value += 5; }
@end
