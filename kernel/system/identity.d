module kernel.system.identity;

import abi.native : UtsName;
import arch.target : machineName;

/// Stable project identity, independent of the build host and wall clock.
/// Increment the release when publishing a new kernel version.
UtsName systemIdentity() @nogc nothrow
{
    UtsName value;
    value.sysname[] = 0;
    value.nodename[] = 0;
    value.release[] = 0;
    value.version_[] = 0;
    value.machine[] = 0;
    foreach (i, c; "L4-Core")
        value.sysname[i] = c;
    foreach (i, c; "l4-core")
        value.nodename[i] = c;
    foreach (i, c; "0.1.0-dev")
        value.release[i] = c;
    foreach (i, c; "SMP BetterC")
        value.version_[i] = c;
    foreach (i, c; machineName)
        value.machine[i] = c;
    return value;
}
