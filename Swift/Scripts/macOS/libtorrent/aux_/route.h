#pragma once

// libtorrent 2.1.3 tests whether TARGET_OS_IPHONE is defined, even when
// its value is zero. Use the macOS SDK instead of the bundled iPhone fallback.
#include <net/route.h>
