#import "AppModel.h"
#import "RemotePackageHeader.h"

@implementation AppModel
- (NSInteger)total {
    LOMCounter *counter = [LOMCounter new];
    [counter bump];
    return counter.value + local_package_value() + remote_package_value();
}
@end
