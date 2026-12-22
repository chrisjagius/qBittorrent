cmake_minimum_required(VERSION 3.24)
project(TorrentEngineDependencies LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(BUILD_SHARED_LIBS OFF)
set(webtorrent OFF) # Loopback peers use TCP, without libdatachannel.
set(deprecated-functions ON) # ABI 2
set(CMAKE_POLICY_DEFAULT_CMP0167 NEW)
set(CMAKE_POLICY_DEFAULT_CMP0183 NEW)
set(CMAKE_DISABLE_FIND_PACKAGE_PkgConfig TRUE)
set(OPENSSL_USE_STATIC_LIBS TRUE)
find_package(OpenSSL 3.5 REQUIRED COMPONENTS SSL Crypto)
find_package(Boost 1.83 CONFIG REQUIRED)

# Each session has a network thread, but 2.1.3 assigns listener IDs with
# one unsynchronized counter. Patch a private build copy, never the submodule.
set(upstream "${CMAKE_CURRENT_SOURCE_DIR}/../Dependencies/libtorrent")
set(header "libtorrent/aux_/session_impl.hpp")
set(fix "${CMAKE_CURRENT_SOURCE_DIR}/atomic-listener-id.patch")
file(SHA256 "${upstream}/include/${header}" header_hash)
if(NOT header_hash STREQUAL "74caa236d502c46b003df166635856b295671222a6a4a7f825cb1c379d67ad39")
    message(FATAL_ERROR "Review the listener ID fix before changing libtorrent versions")
endif()
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${upstream}/include/${header}" "${fix}")
execute_process(
    COMMAND /usr/bin/patch -s -F 0 -o session_impl.hpp "${upstream}/include/${header}" "${fix}"
    WORKING_DIRECTORY "${CMAKE_BINARY_DIR}"
    COMMAND_ERROR_IS_FATAL ANY
)
configure_file("${CMAKE_BINARY_DIR}/session_impl.hpp" "${CMAKE_BINARY_DIR}/include/${header}" COPYONLY)

add_subdirectory("${upstream}" libtorrent EXCLUDE_FROM_ALL)
target_include_directories(torrent-rasterbar BEFORE PRIVATE
    "${CMAKE_BINARY_DIR}/include" "${CMAKE_CURRENT_SOURCE_DIR}/macOS")

# SwiftPM compiles the bridge with the exact public settings of this build.
set(definitions "$<TARGET_PROPERTY:torrent-rasterbar,INTERFACE_COMPILE_DEFINITIONS>")
set(headers "$<REMOVE_DUPLICATES:$<TARGET_PROPERTY:torrent-rasterbar,INTERFACE_INCLUDE_DIRECTORIES>>")
file(GENERATE OUTPUT "${CMAKE_BINARY_DIR}/bridge.rsp"
    CONTENT "-D$<JOIN:${definitions},\n-D>\n-isystem \"$<JOIN:${headers},\"\n-isystem \">\"\n")
