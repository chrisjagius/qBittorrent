#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <libtorrent/info_hash.hpp>

CFDataRef copyHashes(const libtorrent::info_hash_t &hashes) CF_RETURNS_RETAINED;
