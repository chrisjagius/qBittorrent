#include "CLibtorrent.h"
#include "Identity.hpp"
#include "Loopback.hpp"

#include <chrono>
#include <deque>
#include <filesystem>
#include <limits.h>
#include <map>
#include <memory>
#include <stdexcept>
#include <string_view>
#include <vector>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/extensions/ut_metadata.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>

namespace
{
    // Match DownloadPriority::Normal in the Qt client.
    constexpr lt::download_priority_t NormalPriority {1};

    struct Transfer
    {
        lt::torrent_handle handle;
        std::shared_ptr<const lt::torrent_info> info;
    };

    bool validLayout(const lt::torrent_info &info)
    {
        const auto &layout = info.layout();
        if ((layout.num_files() <= 0) || (layout.num_files() > 100000))
            return false;

        for (const auto index : layout.file_range())
        {
            if (layout.file_flags(index) & lt::file_storage::flag_symlink)
                return false;

            const std::filesystem::path path(layout.file_path(index));
            if (path.empty() || path.is_absolute() || (path.string().find('\0') != std::string::npos))
                return false;
            for (const auto &component : path)
            {
                if ((component == "..") || (component == "."))
                    return false;
            }
        }
        return true;
    }
}

struct QBTManager
{
    lt::session engine {loopbackSettings()};
    std::map<uint64_t, Transfer> transfers;
    std::map<lt::torrent_handle, uint64_t> ids;
    std::deque<QBTNotification> pending;
    std::chrono::steady_clock::time_point nextUpdate {};

    void emit(const lt::torrent_handle &handle, const QBTEvent kind, const int64_t bytes = 0)
    {
        if (const auto it = ids.find(handle); it != ids.end())
            pending.push_back({kind, it->second, bytes});
    }

    void collect()
    {
        const auto now = std::chrono::steady_clock::now();
        if (now >= nextUpdate)
        {
            engine.post_torrent_updates({});
            nextUpdate = now + std::chrono::milliseconds(250);
        }

        engine.wait_for_alert(std::chrono::milliseconds(40));
        std::vector<lt::alert *> alerts;
        engine.pop_alerts(&alerts);
        for (const lt::alert *alert : alerts)
        {
            if (const auto *update = lt::alert_cast<lt::state_update_alert>(alert))
            {
                for (const auto &status : update->status)
                    emit(status.handle, QBTEventProgress, status.total_wanted_done);
            }
            else if (const auto *metadata = lt::alert_cast<lt::metadata_received_alert>(alert))
            {
                const auto &handle = metadata->handle;
                const auto it = ids.find(handle);
                if (it == ids.end())
                    continue;

                const auto info = handle.torrent_file();
                if (!info || !validLayout(*info))
                {
                    handle.pause();
                    emit(handle, QBTEventFailure);
                    continue;
                }
                transfers.at(it->second).info = info;
                emit(handle, QBTEventMetadata);
            }
            else if (const auto *failure = lt::alert_cast<lt::metadata_failed_alert>(alert))
            {
                emit(failure->handle, QBTEventFailure);
            }
            else if (const auto *checked = lt::alert_cast<lt::torrent_checked_alert>(alert))
            {
                emit(checked->handle, QBTEventChecked);
            }
            else if (const auto *finished = lt::alert_cast<lt::torrent_finished_alert>(alert))
            {
                emit(finished->handle, QBTEventFinished);
            }
            else if (const auto *error = lt::alert_cast<lt::torrent_error_alert>(alert))
            {
                emit(error->handle, QBTEventFailure);
            }
            else if (const auto *file = lt::alert_cast<lt::file_error_alert>(alert))
            {
                emit(file->handle, QBTEventFailure);
            }
            else if (lt::alert_cast<lt::listen_failed_alert>(alert)
                || lt::alert_cast<lt::session_error_alert>(alert)
                || lt::alert_cast<lt::alerts_dropped_alert>(alert))
            {
                pending.push_back({QBTEventFailure, 0, 0});
            }
        }
    }

    const lt::file_storage &layout(const uint64_t id) const
    {
        const auto &info = transfers.at(id).info;
        if (!info)
            throw std::logic_error("Missing metadata");

        return info->layout();
    }
};

QBTManagerRef qbt_manager_create()
try
{
    if (std::string_view(lt::version()) != LIBTORRENT_VERSION)
        return nullptr;
    return new QBTManager;
}
catch (...)
{
    return nullptr;
}

void qbt_manager_destroy(QBTManagerRef manager)
{
    delete manager;
}

QBTAddResult qbt_manager_add(QBTManagerRef manager, const uint64_t id, CFDataRef input, const bool magnet,
    CFStringRef directory, const bool stopped)
try
{
    const auto size = CFDataGetLength(input);
    if ((size <= 0) || (size > 32 * 1024 * 1024))
        return QBTAddResultMetadata;
    if (!id || manager->transfers.contains(id))
        return QBTAddResultBusy;

    char path[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation(directory, path, sizeof(path)) || (path[0] != '/'))
        return QBTAddResultFailure;

    // Fresh parameters discard trackers, web seeds, peer hints and file mappings.
    lt::add_torrent_params params;
    lt::error_code error;
    const auto *bytes = reinterpret_cast<const char *>(CFDataGetBytePtr(input));
    if (magnet)
    {
        params.info_hashes = lt::parse_magnet_uri({bytes, static_cast<std::size_t>(size)}, error).info_hashes;
        if (error)
            return QBTAddResultMetadata;
        // Fetch metadata only. Enable piece requests after validating the layout.
        params.flags |= lt::torrent_flags::upload_mode;
        params.extensions.push_back(lt::create_ut_metadata_plugin);
    }
    else
    {
        params.ti = lt::load_torrent_buffer({bytes, size}, error, {}).ti;
        if (error || !params.ti || !validLayout(*params.ti))
            return QBTAddResultMetadata;
        params.file_priorities.assign(params.ti->num_files(), NormalPriority);
        if (!params.ti->priv())
            params.extensions.push_back(lt::create_ut_metadata_plugin);
    }
    params.save_path = path;
    params.flags &= ~lt::torrent_flags::auto_managed;
    if (!stopped)
        params.flags &= ~lt::torrent_flags::paused;
    params.flags |= lt::torrent_flags::disable_dht | lt::torrent_flags::disable_pex
        | lt::torrent_flags::disable_lsd | lt::torrent_flags::duplicate_is_error;

    const auto info = params.ti;
    const auto handle = manager->engine.add_torrent(std::move(params));
    try
    {
        manager->transfers.emplace(id, Transfer {handle, info});
        manager->ids.emplace(handle, id);
    }
    catch (...)
    {
        manager->transfers.erase(id);
        manager->engine.remove_torrent(handle);
        throw;
    }
    return QBTAddResultSuccess;
}
catch (...)
{
    return QBTAddResultFailure;
}

bool qbt_command(QBTManagerRef manager, const uint64_t id, const QBTCommand command)
try
{
    const auto handle = manager->transfers.at(id).handle;
    switch (command)
    {
    case QBTCommandAcceptMetadata:
        handle.prioritize_files(std::vector(manager->layout(id).num_files(), NormalPriority));
        handle.unset_flags(lt::torrent_flags::upload_mode);
        break;
    case QBTCommandStart:
        handle.clear_error();
        if (manager->transfers.at(id).info)
            handle.unset_flags(lt::torrent_flags::upload_mode);
        handle.resume();
        break;
    case QBTCommandStop:
        handle.pause();
        break;
    case QBTCommandRecheck:
    {
        const auto position = handle.queue_position();
        handle.force_recheck();
        if (position >= lt::queue_position_t{0})
            handle.queue_position_set(position);
        break;
    }
    case QBTCommandRemove:
        manager->engine.remove_torrent(handle);
        manager->ids.erase(handle);
        manager->transfers.erase(id);
        break;
    case QBTCommandUp:
        handle.queue_position_up();
        break;
    case QBTCommandDown:
        handle.queue_position_down();
        break;
    case QBTCommandTop:
        handle.queue_position_top();
        break;
    case QBTCommandBottom:
        handle.queue_position_bottom();
        break;
    default:
        return false;
    }
    return true;
}
catch (...)
{
    return false;
}

bool qbt_peer(QBTManagerRef manager, const uint64_t id, const uint16_t port)
try
{
    if (!port)
        return false;
    manager->transfers.at(id).handle.connect_peer({lt::address_v4::loopback(), port});
    return true;
}
catch (...)
{
    return false;
}

bool qbt_priority(QBTManagerRef manager, const uint64_t id, const int32_t index, const uint8_t priority)
try
{
    if ((index < 0) || (index >= manager->layout(id).num_files()) || (priority > 7))
        return false;
    manager->transfers.at(id).handle.file_priority(lt::file_index_t{index}, lt::download_priority_t{priority});
    return true;
}
catch (...)
{
    return false;
}

bool qbt_limits(QBTManagerRef manager, const uint64_t id, const int32_t download, const int32_t upload)
try
{
    if ((download < 0) || (upload < 0))
        return false;
    const auto &handle = manager->transfers.at(id).handle;
    handle.set_download_limit(download);
    handle.set_upload_limit(upload);
    return true;
}
catch (...)
{
    return false;
}

bool qbt_trackers(QBTManagerRef manager, const uint64_t id, CFArrayRef urls)
try
{
    std::vector<lt::announce_entry> trackers;
    for (CFIndex i = 0; i < CFArrayGetCount(urls); ++i)
    {
        const auto url = static_cast<CFStringRef>(CFArrayGetValueAtIndex(urls, i));
        char text[4096];
        if ((CFGetTypeID(url) != CFStringGetTypeID())
            || !CFStringGetCString(url, text, sizeof(text), kCFStringEncodingUTF8)
            || !std::string_view(text).starts_with("udp://127.0.0.1:"))
        {
            return false;
        }
        trackers.emplace_back(text);
    }
    manager->transfers.at(id).handle.replace_trackers(trackers);
    return true;
}
catch (...)
{
    return false;
}

int32_t qbt_file_count(QBTManagerRef manager, const uint64_t id)
try
{
    return manager->layout(id).num_files();
}
catch (...)
{
    return -1;
}

int64_t qbt_file_size(QBTManagerRef manager, const uint64_t id, const int32_t index)
try
{
    const auto &layout = manager->layout(id);
    if ((index < 0) || (index >= layout.num_files()))
        return -2;
    const lt::file_index_t file {index};
    return layout.pad_file_at(file) ? -1 : layout.file_size(file);
}
catch (...)
{
    return -2;
}

CFStringRef qbt_copy_path(QBTManagerRef manager, const uint64_t id, const int32_t index)
try
{
    const auto &layout = manager->layout(id);
    if ((index < 0) || (index >= layout.num_files()))
        return nullptr;
    const auto path = layout.file_path(lt::file_index_t{index});
    return CFStringCreateWithBytes(nullptr, reinterpret_cast<const UInt8 *>(path.data()), path.size(),
        kCFStringEncodingUTF8, false);
}
catch (...)
{
    return nullptr;
}

QBTNotification qbt_next(QBTManagerRef manager, const bool wait)
try
{
    if (manager->pending.empty() && wait)
        manager->collect();
    if (manager->pending.empty())
        return {QBTEventIdle, 0, 0};
    const auto result = manager->pending.front();
    manager->pending.pop_front();
    return result;
}
catch (...)
{
    return {QBTEventFailure, 0, 0};
}

CFDataRef qbt_copy_hashes(QBTManagerRef manager, const uint64_t id)
try
{
    const auto &info = manager->transfers.at(id).info;
    return info ? copyHashes(info->info_hashes()) : nullptr;
}
catch (...)
{
    return nullptr;
}
