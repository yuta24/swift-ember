#include "RemotePackageHeader.h"
#include "LocalPackageHeader.h"

/// A C source of the app target, so its build also compiles C.
int remote_total(void) { return remote_package_value() + local_package_value(); }
