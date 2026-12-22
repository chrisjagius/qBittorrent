#include "CLibtorrent.h"
#include "Loopback.hpp"

#include <chrono>
#include <deque>
#include <limits.h>
#include <string_view>
#include <vector>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/extensions/ut_metadata.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/write_resume_data.hpp>
#include <libtorrent/socket_type.hpp>
#include <libtorrent/version.hpp>

lt::session_params loopbackSettings()
{
    using Settings = lt::settings_pack;
    Settings settings;
    settings.set_str(Settings::listen_interfaces, "127.0.0.1:0");
    settings.set_str(Settings::outgoing_interfaces, "127.0.0.1");
    settings.set_str(Settings::dht_bootstrap_nodes, "");
    for (const auto flag : {Settings::enable_dht, Settings::enable_lsd,
        Settings::enable_upnp, Settings::enable_natpmp, Settings::enable_ip_notifier,
        Settings::enable_outgoing_utp, Settings::enable_incoming_utp})
    {
        settings.set_bool(flag, false);
    }
    settings.set_int(Settings::alert_mask, static_cast<std::uint32_t>(
        lt::alert_category::status | lt::alert_category::error | lt::alert_category::connect | lt::alert_category::storage));

    // No session-wide plugins or peer exchange. Metadata is opt-in per torrent.
    lt::session_params params(std::move(settings), {});
    params.ip_filter.add_rule(lt::make_address("0.0.0.0"), lt::make_address("255.255.255.255"), lt::ip_filter::blocked);
    params.ip_filter.add_rule(lt::make_address("127.0.0.1"), lt::make_address("127.0.0.1"), 0);
    params.ip_filter.add_rule(lt::make_address("::"), lt::make_address("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"), lt::ip_filter::blocked);
    return params;
}

struct QBTSession
{
    lt::session engine {loopbackSettings()};
    lt::torrent_handle torrent;
    std::deque<QBTEvent> pending;
    uint16_t port = 0;

    void collect()
    {
        engine.wait_for_alert(std::chrono::milliseconds(40));
        std::vector<lt::alert *> alerts;
        engine.pop_alerts(&alerts);
        for (const lt::alert *alert : alerts)
        {
            if (const auto *listener = lt::alert_cast<lt::listen_succeeded_alert>(alert))
            {
                if (listener->socket_type == lt::socket_type_t::tcp)
                {
                    port = static_cast<uint16_t>(listener->port);
                    pending.push_back(QBTEventListening);
                }
            }
            else if (lt::alert_cast<lt::torrent_checked_alert>(alert))
            {
                pending.push_back(QBTEventChecked);
            }
            else if (lt::alert_cast<lt::torrent_finished_alert>(alert))
            {
                pending.push_back(QBTEventFinished);
            }
            else if (lt::alert_cast<lt::torrent_paused_alert>(alert))
            {
                pending.push_back(QBTEventPaused);
            }
            else if (lt::alert_cast<lt::torrent_error_alert>(alert)
                || lt::alert_cast<lt::file_error_alert>(alert)
                || lt::alert_cast<lt::fastresume_rejected_alert>(alert)
                || lt::alert_cast<lt::listen_failed_alert>(alert)
                || lt::alert_cast<lt::session_error_alert>(alert)
                || lt::alert_cast<lt::alerts_dropped_alert>(alert))
            {
                pending.push_back(QBTEventFailure);
            }
        }
    }
};

QBTSessionRef qbt_create()
try
{
    if (std::string_view(lt::version()) != LIBTORRENT_VERSION)
        return nullptr;
    return new QBTSession;
}
catch (...)
{
    return nullptr;
}

void qbt_destroy(QBTSessionRef session)
{
    delete session;
}

QBTEvent qbt_poll(QBTSessionRef session)
try
{
    if (session->pending.empty())
        session->collect();
    if (session->pending.empty())
        return QBTEventIdle;

    const QBTEvent event = session->pending.front();
    session->pending.pop_front();
    return event;
}
catch (...)
{
    return QBTEventFailure;
}

uint16_t qbt_port(QBTSessionRef session)
{
    return session->port;
}

namespace
{
    lt::span<char const> buffer(CFDataRef data)
    {
        return {reinterpret_cast<const char *>(CFDataGetBytePtr(data)), CFDataGetLength(data)};
    }
}

QBTAddResult qbt_add(QBTSessionRef session, CFDataRef metadata, CFDataRef resume, CFStringRef directory, const bool firstHalf)
try
{
    if (session->torrent.is_valid())
        return QBTAddResultBusy;
    if ((CFDataGetLength(metadata) == 0) || (CFDataGetLength(metadata) > 1024 * 1024))
        return QBTAddResultMetadata;

    // Start from fresh parameters. Never inherit discovery endpoints, paths or
    // per-file mappings from resume data. This probe accepts only its own layout.
    lt::error_code error;
    const auto parsed = lt::load_torrent_buffer(buffer(metadata), error, {});
    lt::add_torrent_params params;
    params.ti = parsed.ti;
    if (error || !params.ti || (params.ti->num_files() != 1) || (params.ti->name() != "payload.bin")
        || (params.ti->layout().file_path(lt::file_index_t{0}) != "payload.bin")
        || !parsed.trackers.empty() || !parsed.url_seeds.empty())
    {
        return QBTAddResultMetadata;
    }

    char path[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation(directory, path, sizeof(path)) || (path[0] != '/'))
        return QBTAddResultFailure;
    params.save_path = path;
    params.flags &= ~(lt::torrent_flags::auto_managed | lt::torrent_flags::paused);
    params.flags |= lt::torrent_flags::disable_dht | lt::torrent_flags::disable_pex | lt::torrent_flags::disable_lsd;
    // The non-private fixture can supply metadata to a controlled magnet peer.
    if (!params.ti->priv())
        params.extensions.push_back(lt::create_ut_metadata_plugin);
    if (resume)
    {
        if ((CFDataGetLength(resume) == 0) || (CFDataGetLength(resume) > 1024 * 1024))
            return QBTAddResultCheckpoint;

        auto restored = lt::read_resume_data(buffer(resume), error);
        if (error || (restored.info_hashes != params.ti->info_hashes())
            || (restored.have_pieces.size() != params.ti->num_pieces()))
        {
            return QBTAddResultCheckpoint;
        }
        params.have_pieces = std::move(restored.have_pieces);
    }
    if (firstHalf)
    {
        // Selecting complete pieces makes the checkpoint independent of peer speed.
        const int count = params.ti->num_pieces();
        params.piece_priorities.resize(count / 2, lt::default_priority);
        params.piece_priorities.resize(count, lt::dont_download);
    }
    session->torrent = session->engine.add_torrent(std::move(params));
    return QBTAddResultSuccess;
}
catch (...)
{
    return QBTAddResultFailure;
}

bool qbt_connect(QBTSessionRef session, const uint16_t port)
try
{
    if (!port || !session->torrent.is_valid())
        return false;
    session->torrent.connect_peer({lt::address_v4::loopback(), port});
    return true;
}
catch (...)
{
    return false;
}

bool qbt_pause(QBTSessionRef session)
try
{
    if (!session->torrent.is_valid())
        return false;
    session->torrent.pause();
    return true;
}
catch (...)
{
    return false;
}

int32_t qbt_piece_count(QBTSessionRef session)
try
{
    return session->torrent.status({}).num_pieces;
}
catch (...)
{
    return -1;
}

CFDataRef qbt_copy_resume(QBTSessionRef session)
try
{
    const auto data = session->torrent.get_resume_data(lt::torrent_handle::flush_disk_cache);
    const auto bytes = lt::write_resume_data_buf(data);
    return CFDataCreate(nullptr, reinterpret_cast<const UInt8 *>(bytes.data()), bytes.size());
}
catch (...)
{
    return nullptr;
}
