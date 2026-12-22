#include "CLibtorrent.h"
#include "Identity.hpp"

#include <array>
#include <cstring>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/version.hpp>

namespace lt = libtorrent;

static_assert(LIBTORRENT_VERSION_NUM == 20103 && TORRENT_ABI_VERSION == 2,
    "Revalidate the bridge before changing libtorrent 2.1.3 ABI 2");

CFDataRef qbt_copy_identity(CFDataRef input, const bool magnet)
try
{
    const CFIndex size = CFDataGetLength(input);
    if ((size <= 0) || (size > 32 * 1024 * 1024))
        return nullptr;

    const auto *bytes = reinterpret_cast<const char *>(CFDataGetBytePtr(input));
    lt::error_code error;
    const auto params = magnet
        ? lt::parse_magnet_uri({bytes, static_cast<std::size_t>(size)}, error)
        : lt::load_torrent_buffer({bytes, size}, error, {});
    if (error)
        return nullptr;

    return copyHashes(params.ti ? params.ti->info_hashes() : params.info_hashes);
}
catch (...)
{
    return nullptr;
}

CFDataRef copyHashes(const lt::info_hash_t &hashes)
{
    std::array<UInt8, 52> result {};
    int offset = 0;
    if (hashes.has_v1())
    {
        std::memcpy(result.data(), hashes.v1.data(), 20);
        offset += 20;
    }
    if (hashes.has_v2())
    {
        std::memcpy(result.data() + offset, hashes.v2.data(), 32);
        offset += 32;
    }
    return offset ? CFDataCreate(nullptr, result.data(), offset) : nullptr;
}
