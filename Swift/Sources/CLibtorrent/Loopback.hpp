#pragma once

#include <libtorrent/session_params.hpp>

// Both the checkpoint probe and the managed session use the same network boundary.
libtorrent::session_params loopbackSettings();
