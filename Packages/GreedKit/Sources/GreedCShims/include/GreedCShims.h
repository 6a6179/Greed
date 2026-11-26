#ifndef GREED_C_SHIMS_H
#define GREED_C_SHIMS_H

#ifdef __cplusplus
extern "C" {
#endif

/// Functional type of a network interface as the kernel reports it. Values are fixed
/// here (not copied from the SDK) so Swift code can rely on them on every platform.
typedef enum {
    GREED_IF_UNKNOWN = 0,
    GREED_IF_LOOPBACK = 1,
    GREED_IF_WIRED = 2,
    GREED_IF_WIFI = 3,
    GREED_IF_CELLULAR = 4,
    GREED_IF_AWDL = 5,
    GREED_IF_OTHER = 6,
} greed_if_functional_type_t;

/// Asks the kernel for the functional type of `name` (SIOCGIFFUNCTIONALTYPE).
/// Swift cannot import that request (a function-like _IOWR macro) or call variadic ioctl.
/// Returns GREED_IF_UNKNOWN when the name is NULL or too long, the socket cannot be
/// opened, or the kernel does not know the interface.
greed_if_functional_type_t greed_if_functional_type(const char *name);

#ifdef __cplusplus
}
#endif

#endif
