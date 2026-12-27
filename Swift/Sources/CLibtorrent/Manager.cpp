#include "CLibtorrent.h"
#include "Identity.hpp"
#include "Loopback.hpp"

#include <algorithm>
#include <chrono>
#include <deque>
#include <filesystem>
#include <limits.h>
#include <map>
#include <memory>
#include <set>
#include <stdexcept>
#include <string_view>
#include <vector>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/extensions/ut_metadata.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>

namespace
{
    // Match DownloadPriority::Normal in the Qt client.
    constexpr lt::download_priority_t NormalPriority {1};

    struct Transfer
    {
        lt::torrent_handle handle;
        std::shared_ptr<const lt::torrent_info> info;
    };

    lt::session_params settings(const bool offline)
    {
        auto params = loopbackSettings();
        if (offline)
        {
            params.settings.set_str(lt::settings_pack::listen_interfaces, "");
            params.settings.set_bool(lt::settings_pack::enable_incoming_tcp, false);
            params.settings.set_bool(lt::settings_pack::enable_outgoing_tcp, false);
        }
        return params;
    }

    // A legacy hybrid record may have only v1. Every supplied hash must
    // match, even if a different hash already established identity.
    bool matches(const lt::info_hash_t &metadata, const lt::info_hash_t &resume)
    {
        return (!resume.has_v1() || (resume.v1 == metadata.v1))
            && (!resume.has_v2() || (resume.v2 == metadata.v2));
    }

    lt::add_torrent_params readCheckpoint(CFDataRef resume)
    {
        const auto size = CFDataGetLength(resume);
        if ((size <= 0) || (size > 64 * 1024 * 1024))
            throw std::invalid_argument("Invalid resume size");

        const auto *bytes = reinterpret_cast<const char *>(CFDataGetBytePtr(resume));
        auto saved = lt::read_resume_data(lt::span<char const>{bytes, size});
        if ((!saved.info_hashes.has_v1() && !saved.info_hashes.has_v2())
            || (saved.ti && !matches(saved.ti->info_hashes(), saved.info_hashes))
            || (saved.file_priorities.size() > 100000))
        {
            throw std::invalid_argument("Invalid resume identity or layout");
        }
        return saved;
    }

    // Only accept a caller-owned, exclusive tree of ordinary payload files,
    // their parents and libtorrent's own part file. Missing files are rechecked.
    bool validDestination(const lt::torrent_info &info, const std::filesystem::path &root)
    {
        namespace fs = std::filesystem;
        const auto &layout = info.layout();
        std::map<fs::path, std::uintmax_t> files;
        std::set<fs::path> directories;
        for (const auto index : layout.file_range())
        {
            if (layout.pad_file_at(index))
                continue;
            const fs::path path(layout.file_path(index));
            if (!files.emplace(path, layout.file_size(index)).second)
                return false;
            for (auto parent = path.parent_path(); !parent.empty(); parent = parent.parent_path())
                directories.insert(parent);
        }

        const auto hash = info.info_hashes().get_best();
        std::string part = ".";
        constexpr std::string_view hex = "0123456789abcdef";
        for (const auto byte : hash)
        {
            part += hex[byte >> 4];
            part += hex[byte & 15];
        }
        part += ".parts";

        for (const auto &entry : fs::recursive_directory_iterator(root))
        {
            const auto path = entry.path().lexically_relative(root);
            const auto status = entry.symlink_status();
            if (fs::is_directory(status) && directories.contains(path))
                continue;
            if (!fs::is_regular_file(status) || (entry.hard_link_count() != 1))
                return false;
            if (path == part)
                continue;
            const auto it = files.find(path);
            if ((it == files.end()) || (entry.file_size() > it->second))
                return false;
        }
        return true;
    }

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
    explicit QBTManager(const bool offline)
        : engine(settings(offline))
    {
    }

    lt::session engine;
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

QBTManagerRef qbt_manager_create(const bool offline)
try
{
    if (std::string_view(lt::version()) != LIBTORRENT_VERSION)
        return nullptr;
    return new QBTManager(offline);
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
    CFStringRef directory, const bool stopped, CFDataRef resume)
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
        auto parsed = lt::load_torrent_buffer({bytes, size}, error, {});
        params.ti = std::move(parsed.ti);
        params.merkle_trees = std::move(parsed.merkle_trees);
        params.merkle_tree_mask = std::move(parsed.merkle_tree_mask);
        params.verified_leaf_hashes = std::move(parsed.verified_leaf_hashes);
        if (error || !params.ti || !validLayout(*params.ti))
            return QBTAddResultMetadata;
        params.file_priorities.assign(params.ti->num_files(), NormalPriority);
        if (!params.ti->priv())
            params.extensions.push_back(lt::create_ut_metadata_plugin);
    }
    if (resume)
    {
        try
        {
            auto saved = readCheckpoint(resume);
            // Only discard a mapping if libtorrent already uses that exact
            // path at the native index, including gaps for padding files.
            for (const auto &[index, mappedPath] : saved.renamed_files)
            {
                if (!params.ti || (index < lt::file_index_t{0}) || (index >= params.ti->layout().end_file())
                    || params.ti->layout().pad_file_at(index) || (params.ti->layout().file_path(index) != mappedPath))
                {
                    return QBTAddResultCheckpoint;
                }
            }
            const auto hashes = params.ti ? params.ti->info_hashes() : params.info_hashes;
            if (!matches(hashes, saved.info_hashes)
                || (params.ti && !validDestination(*params.ti, path))
                || (!params.ti && !std::filesystem::is_empty(path)))
            {
                return QBTAddResultCheckpoint;
            }
            if (params.ti && params.ti->v2() && params.merkle_trees.empty() && !saved.merkle_trees.empty())
            {
                // Qt can separate the info dictionary from the v2 piece
                // layers. Reparse to verify each layer against the file root.
                saved.ti = params.ti;
                const auto metadata = lt::write_torrent_file_buf(saved, lt::write_flags::allow_missing_piece_layer);
                auto validated = lt::load_torrent_buffer(metadata, error, {});
                if (error || !validated.ti)
                    return QBTAddResultCheckpoint;
                params.merkle_trees = std::move(validated.merkle_trees);
                params.merkle_tree_mask = std::move(validated.merkle_tree_mask);
            }
            // Never trust a piece bitmap, moved file path, peer list, or flags
            // from a profile. Libtorrent hashes the bytes in the selected tree.
            params.total_uploaded = std::max<int64_t>(0, saved.total_uploaded);
            params.total_downloaded = std::max<int64_t>(0, saved.total_downloaded);
            params.active_time = std::max(0, saved.active_time);
            params.finished_time = std::max(0, saved.finished_time);
            params.seeding_time = std::max(0, saved.seeding_time);
            params.added_time = saved.added_time;
            params.completed_time = saved.completed_time;
            params.last_upload = saved.last_upload;
            params.last_download = saved.last_download;
            params.last_seen_complete = saved.last_seen_complete;
        }
        catch (...)
        {
            return QBTAddResultCheckpoint;
        }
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

bool qbt_accept_metadata(QBTManagerRef manager, const uint64_t id, CFDataRef priorities)
try
{
    const auto &layout = manager->layout(id);
    const auto count = CFDataGetLength(priorities);
    const auto *bytes = CFDataGetBytePtr(priorities);
    CFIndex visible = 0;
    std::vector<lt::download_priority_t> selection;
    selection.reserve(layout.num_files());
    for (const auto index : layout.file_range())
    {
        if (layout.pad_file_at(index))
        {
            selection.push_back(NormalPriority);
            continue;
        }
        if ((visible >= count) || (bytes[visible] > 7))
            return false;
        selection.emplace_back(bytes[visible++]);
    }
    if (visible != count)
        return false;

    const auto &handle = manager->transfers.at(id).handle;
    handle.prioritize_files(selection);
    handle.unset_flags(lt::torrent_flags::upload_mode);
    return true;
}
catch (...)
{
    return false;
}

bool qbt_command(QBTManagerRef manager, const uint64_t id, const QBTCommand command)
try
{
    const auto handle = manager->transfers.at(id).handle;
    switch (command)
    {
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

CFDataRef qbt_manager_copy_resume(QBTManagerRef manager, const uint64_t id)
try
{
    const auto &handle = manager->transfers.at(id).handle;
    auto saved = handle.get_resume_data(lt::torrent_handle::flush_disk_cache | lt::torrent_handle::save_info_dict);
    saved.save_path.clear();
    saved.peers.clear();
    saved.banned_peers.clear();
    saved.trackers.clear();
    saved.tracker_tiers.clear();
    const auto bytes = lt::write_resume_data_buf(saved);
    return CFDataCreate(nullptr, reinterpret_cast<const UInt8 *>(bytes.data()), bytes.size());
}
catch (...)
{
    return nullptr;
}

CFDataRef qbt_copy_resume_source(CFDataRef resume)
try
{
    const auto saved = readCheckpoint(resume);
    if (saved.ti)
    {
        const auto bytes = lt::write_torrent_file_buf(saved, lt::write_flags::allow_missing_piece_layer);
        return CFDataCreate(nullptr, reinterpret_cast<const UInt8 *>(bytes.data()), bytes.size());
    }
    lt::add_torrent_params topic;
    topic.info_hashes = saved.info_hashes;
    const auto magnet = lt::make_magnet_uri(topic);
    return CFDataCreate(nullptr, reinterpret_cast<const UInt8 *>(magnet.data()), magnet.size());
}
catch (...)
{
    return nullptr;
}

CFDataRef qbt_copy_resume_priorities(CFDataRef resume, QBTResumePolicy *policy)
try
{
    const auto saved = readCheckpoint(resume);
    policy->stopped = (saved.flags & lt::torrent_flags::paused) && !(saved.flags & lt::torrent_flags::auto_managed);
    policy->downloadLimit = std::max(0, saved.download_limit);
    policy->uploadLimit = std::max(0, saved.upload_limit);
    policy->recordedPieces = saved.have_pieces.count();
    std::vector<UInt8> priorities;
    priorities.reserve(saved.file_priorities.size());
    for (const auto priority : saved.file_priorities)
        priorities.push_back(static_cast<UInt8>(priority));
    return CFDataCreate(nullptr, priorities.data(), priorities.size());
}
catch (...)
{
    return nullptr;
}
