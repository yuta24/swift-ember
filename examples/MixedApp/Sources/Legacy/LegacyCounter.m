#import "LegacyCounter.h"

@implementation LegacyCounter {
    NSInteger _value;
}
- (NSInteger)value { return _value; }
- (void)increment { _value += PROBE_FLAVOR_VALUE; }
@end
