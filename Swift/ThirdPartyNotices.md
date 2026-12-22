# Third-party software in the macOS probe

The signed probe bundles this file and the license texts below in `Contents/Resources/Licenses`. The repository license and OpenSSL linking exception are in `COPYING`, alongside `COPYING.GPLv2` and `COPYING.GPLv3`.

- [libtorrent 2.1.3](https://github.com/arvidn/libtorrent/tree/v2.1.3) uses the BSD 3-Clause license. See `libtorrent.txt` for the complete upstream copyright, license, disclaimer and included component notices.
- [try_signal](https://github.com/arvidn/try_signal/tree/105cce59972f925a33aa6b1c3109e4cd3caf583d) uses the BSD 3-Clause license. See `try_signal.txt`.
- [Boost](https://www.boost.org/) headers are used under the Boost Software License 1.0. The license text appears in `libtorrent.txt`.
- [OpenSSL 3.5.10](https://github.com/openssl/openssl/releases/tag/openssl-3.5.10) is linked statically under the Apache License 2.0. See `OpenSSL.txt`.

This build modifies libtorrent's listener ID counter to allocate IDs atomically across sessions and uses the macOS SDK's networking declarations. The upstream license file includes notices for additional platforms and optional components that are absent from this build.
