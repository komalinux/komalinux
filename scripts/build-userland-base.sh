#!/usr/bin/env bash
set -Eeuo pipefail

# Build the Koma OS Phase 4b base userland from pinned upstream artifacts.
#
# The result is a relocatable artifact tree:
#
#   <artifacts>/linux/resources/bin/                 POSIX tools, PAM/shadow,
#                                                    util-linux, e2fsprogs,
#                                                    dosfstools, sudo-rs,
#                                                    dbus-daemon, nmcli and iwctl
#   <artifacts>/linux/resources/libexec/             iwd and NetworkManager helpers
#   <artifacts>/linux/resources/lib/                 glibc loader + runtime libs
#   <artifacts>/linux/resources/lib/security/        PAM modules
#   <artifacts>/linux/resources/lib/NetworkManager/  NetworkManager data/plugins
#   <artifacts>/linux/resources/lib/dbus-1.0/       setuid D-Bus launch helper
#   <artifacts>/linux/resources/lib/ssl/certs/       Mozilla CA bundle
#   <artifacts>/linux/resources/lib/firmware/        essential linux-firmware blobs
#   <artifacts>/linux/resources/share/dbus-1/        system bus configuration
#   <artifacts>/userland-base-manifest.json          pinned versions and hashes
#
# uutils/coreutils and sudo-rs come from their pinned upstream release
# artifacts. The remaining tools come from the pinned Debian Stable package
# set, extracted without host root and bundled with their glibc runtime so the
# guest never downloads anything during boot.
#
# Cache key: build/cache/userland-base/debian-<suite>-uutils-<ver>-sudo-rs-<ver>-
#            net-<stack-version>. A cached tree is only reused when the build
# configuration hash matches.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

UUTILS_VERSION="0.13.0"
UUTILS_SHA256="2f457e5cc3d29bf7b75de5bb2ef60dd6276d1df8b90694bd52b5ec818c738fa6"
UUTILS_URL="https://github.com/uutils/coreutils/releases/download/${UUTILS_VERSION}/coreutils-${UUTILS_VERSION}-x86_64-unknown-linux-musl.tar.gz"

SUDO_RS_VERSION="0.2.15"
SUDO_RS_SHA256="efcc91119e46e4d05d076732e433f0b0b3a2af954ff7f1b56643803ba6fffdc7"
SUDO_RS_URL="https://github.com/trifectatechfoundation/sudo-rs/releases/download/v${SUDO_RS_VERSION}/sudo-${SUDO_RS_VERSION}.tar.gz"

DEBIAN_SUITE="trixie"
DEBIAN_MIRROR="https://deb.debian.org/debian"

# Phase 4b network, trust and firmware stack. The versions are the exact
# Debian 13 (trixie) packages used to produce the base; every source artifact
# is pinned by SHA256 below.
DBUS_VERSION="1.16.2-2"
NETWORK_MANAGER_VERSION="1.52.1-1"
IWD_VERSION="3.8-2"
CA_CERTIFICATES_VERSION="20250419+deb13u1"
LINUX_FIRMWARE_VERSION="20250410-2"
NETWORK_STACK_VERSION="4b-r2"

# name version pool-path sha256
DEBIAN_PACKAGES=(
    "util-linux 2.41.5-0+deb13u1 pool/main/u/util-linux/util-linux_2.41.5-0+deb13u1_amd64.deb 7d5b1176cc3d8cc6b290b3ec17af458f362d9200845f30da22057a8198744430"
    "mount 2.41.5-0+deb13u1 pool/main/u/util-linux/mount_2.41.5-0+deb13u1_amd64.deb eb70a615114ac40123768beb20e302554d5cb7edb33290be7e418ebe1075c878"
    "fdisk 2.41.5-0+deb13u1 pool/main/u/util-linux/fdisk_2.41.5-0+deb13u1_amd64.deb 7f37094ca3f63c3a07b4431532b0bcc4aa64291e75c48cabebf41bf42ad706b1"
    "login 1:4.16.0-2+really2.41.5-0+deb13u1 pool/main/u/util-linux/login_4.16.0-2+really2.41.5-0+deb13u1_amd64.deb 8fc5869532a73d577c4abb5ed917e048bbd72148702ea1dcadd3817064f3e887"
    "e2fsprogs 1.47.2-3+b12 pool/main/e/e2fsprogs/e2fsprogs_1.47.2-3+b12_amd64.deb e9e638eb3e22b5f14d01ce0b28aa512a5a22fcc0e70d1c733444579b67ea236b"
    "dosfstools 4.2-1.2 pool/main/d/dosfstools/dosfstools_4.2-1.2_amd64.deb 628551496a02e80eee83054b9c696b06ba8177159bf0afe9a5b4ab2fb94b1b41"
    "passwd 1:4.17.4-2 pool/main/s/shadow/passwd_4.17.4-2_amd64.deb c5eaef41c6947d2888fa3462f787a7e02158b997bd0119154283f425ba57b8b8"
    "libpam-modules 1.7.0-5 pool/main/p/pam/libpam-modules_1.7.0-5_amd64.deb 9679ade117f8775ac0471f48a92652ab8e8dcda4e2ff06de75158cded9cfd83c"
    "libpam-modules-bin 1.7.0-5 pool/main/p/pam/libpam-modules-bin_1.7.0-5_amd64.deb cc72066d008444317738e8e931d6131b301466b4e2dd5ef5baa75fb1a45d61a7"
    "libpam0g 1.7.0-5 pool/main/p/pam/libpam0g_1.7.0-5_amd64.deb 4f5bde27d8df2de6ea8990319b42d9974f56a3ba9907ce7296fd0f8964fc9fb1"
    "libaudit1 1:4.0.2-2+deb13u1 pool/main/a/audit/libaudit1_4.0.2-2+deb13u1_amd64.deb 3d1dd3f031a56f01b747e2acc0e14575212580e6fa63d800c44cb0a31f1edfd7"
    "libcap-ng0 0.8.5-4+b1 pool/main/libc/libcap-ng/libcap-ng0_0.8.5-4+b1_amd64.deb 20a9e4b0619a3eb2566338223bed135dde5a601eaa2f8fdd5f20b94506addcac"
    "libcap2 1:2.75-10+deb13u1+b3 pool/main/libc/libcap2/libcap2_2.75-10+deb13u1+b3_amd64.deb 89fc4d34fc7a28ad6f0fcd0c561ab253b9dedf6f77f5a000b47c276c8295bf67"
    "libmount1 2.41.5-0+deb13u1 pool/main/u/util-linux/libmount1_2.41.5-0+deb13u1_amd64.deb 6d00f45f2e80e078e906e3eedecd3ba6913e39fef49bff361ee583f17f00ec05"
    "libfdisk1 2.41.5-0+deb13u1 pool/main/u/util-linux/libfdisk1_2.41.5-0+deb13u1_amd64.deb 7f96d173cc01787201691f80ca9b335b8c7d6cdcc6fb81011302d4a005ff5089"
    "libblkid1 2.41.5-0+deb13u1 pool/main/u/util-linux/libblkid1_2.41.5-0+deb13u1_amd64.deb 81535f3c2c0efc732965907c8749103a0a26377c761622c9ce39b4c92dcde52f"
    "libuuid1 2.41.5-0+deb13u1 pool/main/u/util-linux/libuuid1_2.41.5-0+deb13u1_amd64.deb c1bf4c4c3ff48c57fabf93307dfb56996b60cfa33927afc4158b5db36fb2721e"
    "libsmartcols1 2.41.5-0+deb13u1 pool/main/u/util-linux/libsmartcols1_2.41.5-0+deb13u1_amd64.deb d96bac9c8805685f2734885098a214b82950da6ebb182c27a6b7a124a0323392"
    "libcom-err2 1.47.2-3+b12 pool/main/e/e2fsprogs/libcom-err2_1.47.2-3+b12_amd64.deb bd43e020b8fed399db3eebf098111f10fba4c436fff99ccad72cc7e27c9764ec"
    "libss2 1.47.2-3+b12 pool/main/e/e2fsprogs/libss2_1.47.2-3+b12_amd64.deb c5d38d71984c1bf774c1254238636e605fc4e0dc24d853f709921eb740327f4a"
    "libext2fs2t64 1.47.2-3+b12 pool/main/e/e2fsprogs/libext2fs2t64_1.47.2-3+b12_amd64.deb 9f5783fa48239e42260d41846fbc6c8b19c233251063524456096195660eaa09"
    "libtinfo6 6.5+20250216-2 pool/main/n/ncurses/libtinfo6_6.5+20250216-2_amd64.deb 8b9f6a7983e9418564e48a627518de4c03917b56efe68d7f3e93bd8fffa1cc10"
    "libselinux1 3.8.1-1 pool/main/libs/libselinux/libselinux1_3.8.1-1_amd64.deb 68bb8d32bd8d6d7d2f5952a169db03d1484b46ae1e52abccdec42a19dccea5d5"
    "libpcre2-8-0 10.46-1~deb13u3 pool/main/p/pcre2/libpcre2-8-0_10.46-1~deb13u3_amd64.deb e226f661d918f04daf38cdbc4806b7ed7d6ef95c7eb0ade692fc350e31970040"
    "libedit2 3.1-20250104-1 pool/main/libe/libedit/libedit2_3.1-20250104-1_amd64.deb b002ea172b9c1e34a67bc497c523c67bb74c3f0a4e98113cb083990a1f1d3bfe"
    "libncursesw6 6.5+20250216-2 pool/main/n/ncurses/libncursesw6_6.5+20250216-2_amd64.deb 47baa2e11579583654583a066b69bd5a5d2f22423081f707ed6c0c3ba6d538b7"
    "libcrypt1 1:4.4.38-1 pool/main/libx/libxcrypt/libcrypt1_4.4.38-1_amd64.deb 0ebc144d662e3197982d1bf3a7b8b35ca845e54c68811de0328b1f0d7c67585c"
    "libc6 2.41-12+deb13u5 pool/main/g/glibc/libc6_2.41-12+deb13u5_amd64.deb b59b0625cd1a791375d40dab23a4d5d3d0641e3d0a773501becdc3725b7f99cf"
    "libgcc-s1 14.2.0-19 pool/main/g/gcc-14/libgcc-s1_14.2.0-19_amd64.deb 3c71917b490d1a17aed43196a2787a256ecf060526cdb20216a74bedc061b150"
    "zlib1g 1:1.3.dfsg+really1.3.1-1+deb13u1 pool/main/z/zlib/zlib1g_1.3.dfsg+really1.3.1-1+deb13u1_amd64.deb 8c27c342230503b73dfde629642c3b352e87b554e06d60cf58772f236a305ceb"
    "libzstd1 1.5.7+dfsg-1 pool/main/libz/libzstd/libzstd1_1.5.7+dfsg-1_amd64.deb 2f6a2aeacfc925eba8b00ac9139bc4bfccf8cacb09eb93de067074b26948eef9"
    "liblz4-1 1.10.0-4 pool/main/l/lz4/liblz4-1_1.10.0-4_amd64.deb c31ec4c7c82755a38b2f3fe066fc0c5518cc91a601a268fbcd19bdacb1f22e1e"
    "liblzma5 5.8.1-1+deb13u2 pool/main/x/xz-utils/liblzma5_5.8.1-1+deb13u2_amd64.deb b38acab30f295bf1066a6632e31cbd0a1980f2924b38040cda131d5dea5384ec"
    "libsystemd0 257.13-1~deb13u1 pool/main/s/systemd/libsystemd0_257.13-1~deb13u1_amd64.deb ab0d4127b5e46e6f8c015a1db15a62ba9ae274cdefa150083adf90ada0600ea1"
    "libudev1 257.13-1~deb13u1 pool/main/s/systemd/libudev1_257.13-1~deb13u1_amd64.deb 5d41c284f5a93b05bc7d648b61a02dd2bb9ff05b2261ad1a8b7d96044a0cfa88"
    "libsubid5 1:4.17.4-2 pool/main/s/shadow/libsubid5_4.17.4-2_amd64.deb 4d4faef8143c117a055a9041a7e99f8ba014c420a9b6e2fef5c693482581a204"

    # Phase 4b: D-Bus system bus runtime.
    "dbus-bin ${DBUS_VERSION} pool/main/d/dbus/dbus-bin_${DBUS_VERSION}_amd64.deb a7c0785f89d3763bb83e2912237135a7d1c610e06f487c39b1d6408e88d46fb5"
    "dbus-daemon ${DBUS_VERSION} pool/main/d/dbus/dbus-daemon_${DBUS_VERSION}_amd64.deb c91558cbd019bd5ec3e9fde0084976d5f61977f4ef0a9ed1ff48fe3a129b91d4"
    "dbus ${DBUS_VERSION} pool/main/d/dbus/dbus_${DBUS_VERSION}_amd64.deb f5c47639614324dac9a4c0baf5081676f698f815dd846060952b1d2e6e50f274"
    "dbus-session-bus-common ${DBUS_VERSION} pool/main/d/dbus/dbus-session-bus-common_${DBUS_VERSION}_all.deb 98bd27836c7170839ed9c84b00daad9ed7155bd3d42e3f0ec3faf497aafa5f5f"
    "dbus-system-bus-common ${DBUS_VERSION} pool/main/d/dbus/dbus-system-bus-common_${DBUS_VERSION}_all.deb 262e9ec8aae4e38bfa341648f9498b29280a81458601e1c265a36a24771d120a"
    "libdbus-1-3 ${DBUS_VERSION} pool/main/d/dbus/libdbus-1-3_${DBUS_VERSION}_amd64.deb bbcb711daff7e104b5f80f9b05475b6142674bfe65518a36a56e96a91068a3f5"
    # The D-Bus system bus activates services through the setuid launch helper.
    "libgcrypt20 1.11.0-7+deb13u1 pool/main/libg/libgcrypt20/libgcrypt20_1.11.0-7+deb13u1_amd64.deb f0eb41f8cb40896e0822e9ab65611e8383c12b721c76c54764f744abb4a8c247"
    "libgpg-error0 1.51-4 pool/main/libg/libgpg-error/libgpg-error0_1.51-4_amd64.deb 22b95570fd41c113ef6f5651563b4d748292844baab1278a46eb940c1dec2322"

    # Phase 4b: NetworkManager + iwd (the only network owners).
    "network-manager ${NETWORK_MANAGER_VERSION} pool/main/n/network-manager/network-manager_${NETWORK_MANAGER_VERSION}_amd64.deb 1e1f7aab8916b1346d39c844688409184a589a9e7f8377f9932ad95ebb7aafea"
    "libnm0 ${NETWORK_MANAGER_VERSION} pool/main/n/network-manager/libnm0_${NETWORK_MANAGER_VERSION}_amd64.deb 6d394ef5bf05c82e10abc5a79c96f9aeb5719601212a9728b43c006e4d4ad146"
    "iwd ${IWD_VERSION} pool/main/i/iwd/iwd_${IWD_VERSION}_amd64.deb 3eb7927d5a0ec4ada17fb90fe06a46d512a53bd0269b2120d961fa57c3bc9053"
    "libell0 0.77-1 pool/main/e/ell/libell0_0.77-1_amd64.deb 8f1ca795337fe0c2990a34dca608b76a4c94db580cc7173d730f82bc14375af5"

    # Phase 4b: runtime dependencies of D-Bus/NetworkManager/iwd.
    "libapparmor1 4.1.0-1 pool/main/a/apparmor/libapparmor1_4.1.0-1_amd64.deb 4158976c77038b93021967f425b4cc505df18c4f5e3f444732399e7ed4af4419"
    "libaudit-common 1:4.0.2-2+deb13u1 pool/main/a/audit/libaudit-common_4.0.2-2+deb13u1_all.deb b9d32e5ff04fd747aacb7d6b3ebbbbf734ddefb2f1695f0b1b2a4b5e51b1052e"
    "libbluetooth3 5.82-1.1 pool/main/b/bluez/libbluetooth3_5.82-1.1_amd64.deb 36e8ab3e964ae05d2c5282db8cf907f6e03dd5c98d70dfe9639a107eb791ff7e"
    "libbrotli1 1.1.0-2+deb13u1 pool/main/b/brotli/libbrotli1_1.1.0-2+deb13u1_amd64.deb db46824c60fee46aff3cc0be3e5f736bc606cae669b1fb17516a41e8073251a9"
    "libcurl3t64-gnutls 8.14.1-2+deb13u7 pool/main/c/curl/libcurl3t64-gnutls_8.14.1-2+deb13u7_amd64.deb 9475c591b338b81859ee6d06bf2a9fbb01b52f184c235afa7f6e7f1652136e55"
    "libdb5.3t64 5.3.28+dfsg2-9 pool/main/d/db5.3/libdb5.3t64_5.3.28+dfsg2-9_amd64.deb 18d02510ee78b67e4504ba050176797a200ff24214a7cd318082ab60ad7bf3fc"
    "libexpat1 2.9.0-1~deb13u1 pool/main/e/expat/libexpat1_2.9.0-1~deb13u1_amd64.deb feff874772cae904ae4d24e917b35664952bec4b4ae9100a4edda5a7fa746832"
    "libffi8 3.4.8-2 pool/main/libf/libffi/libffi8_3.4.8-2_amd64.deb 0ebdc340de33333639c3c63874cd4b15ac2e83dfa1ef3053b7eefaf4919f4f68"
    "libglib2.0-0t64 2.84.4-3~deb13u5 pool/main/g/glib2.0/libglib2.0-0t64_2.84.4-3~deb13u5_amd64.deb e2baf92c57d1db1753e5781a61450d9a01e7833c7bd2dfe87776a6811c11ecc2"
    "libgmp10 2:6.3.0+dfsg-3 pool/main/g/gmp/libgmp10_6.3.0+dfsg-3_amd64.deb d0d0265eb01770f17afd0f7c8c0622f80479dcfbbe13653a0debeec61464e622"
    "libgnutls30t64 3.8.9-3+deb13u4 pool/main/g/gnutls28/libgnutls30t64_3.8.9-3+deb13u4_amd64.deb 18a8bdfd91c7e3bcb01719d55a2b56849c7160b34f1f52b1c4fdfdd41bf1352b"
    "libgssapi-krb5-2 1.21.3-5+deb13u1 pool/main/k/krb5/libgssapi-krb5-2_1.21.3-5+deb13u1_amd64.deb 30847c1fde4240567d7ed3aeab4f655dd591203758b857e85e824045aae70299"
    "libhogweed6t64 3.10.1-1 pool/main/n/nettle/libhogweed6t64_3.10.1-1_amd64.deb b059ed155115ac09da295322de48ee1ed58ef5fa45edcc9e12ff0e94636ef25f"
    "libidn2-0 2.3.8-2 pool/main/libi/libidn2/libidn2-0_2.3.8-2_amd64.deb 90b039bcdc4578f8e1c4935adf8dbb525e36a164deefdbbb8c45bac347d48278"
    "libjansson4 2.14-2+b3 pool/main/j/jansson/libjansson4_2.14-2+b3_amd64.deb 60707a62fe6c1228c3389b12a13ca4efd76defc5532473e547a29e99cf7d2a6e"
    "libk5crypto3 1.21.3-5+deb13u1 pool/main/k/krb5/libk5crypto3_1.21.3-5+deb13u1_amd64.deb 7da07ee674b47f1f0be7cc89317c25310086a1f1761217d0f72e6ae2c5a69b84"
    "libkeyutils1 1.6.3-6 pool/main/k/keyutils/libkeyutils1_1.6.3-6_amd64.deb 0b11ad17be0300b63ad4eeb4c6450fed24d34b7b740f23e5363dcb29ee6d5eba"
    "libkrb5-3 1.21.3-5+deb13u1 pool/main/k/krb5/libkrb5-3_1.21.3-5+deb13u1_amd64.deb 47d71d6a7f2e59b9bae5f89602397594805113b95889ad18fa703cd53abafc97"
    "libkrb5support0 1.21.3-5+deb13u1 pool/main/k/krb5/libkrb5support0_1.21.3-5+deb13u1_amd64.deb 3a0acd8b37955c0e102c756b52c97df2a31f67b96453c35dab70df218d309117"
    "libldap2 2.6.10+dfsg-1 pool/main/o/openldap/libldap2_2.6.10+dfsg-1_amd64.deb 60069e4a550ca890113fa89d3001417781b18e146ec5d637d31e368dec9909bd"
    "libmm-glib0 1.24.0-1+deb13u1 pool/main/m/modemmanager/libmm-glib0_1.24.0-1+deb13u1_amd64.deb 7443ef1adddf02956be3ab9f4003a0e4f60bf167e92243594bcbdd7e06af0a82"
    "libndp0 1.9-1+b1 pool/main/libn/libndp/libndp0_1.9-1+b1_amd64.deb 0fb30f4ea50198ead2a49d594b0951c455ac351051cb7dd7d2df5ce3e6d4954d"
    "libnettle8t64 3.10.1-1 pool/main/n/nettle/libnettle8t64_3.10.1-1_amd64.deb 1b03d4a9cd9c8143ba50fe6396f36937e901a317d492d179f4596862c1731cfe"
    "libnewt0.52 0.52.25-1 pool/main/n/newt/libnewt0.52_0.52.25-1_amd64.deb 083faa786377345d00669886b50eb4b3767d572518a668e94cda1ae34d027d28"
    "libnghttp2-14 1.64.0-1.1+deb13u2 pool/main/n/nghttp2/libnghttp2-14_1.64.0-1.1+deb13u2_amd64.deb a5c10b427f9dc625754a9f323b07f2a76932a10161888e6e040c8f9448c13f05"
    "libnghttp3-9 1.8.0-1 pool/main/n/nghttp3/libnghttp3-9_1.8.0-1_amd64.deb 388e4c33b72829cbf0d098afdc8539fa5ba7458eddb077f5538fdb4d5538716b"
    "libngtcp2-16 1.11.0-1+deb13u1 pool/main/n/ngtcp2/libngtcp2-16_1.11.0-1+deb13u1_amd64.deb 627eec81ebbd48c4e6091f5cd9dc5070b792b7075000eed60ab08c7daa961caf"
    "libngtcp2-crypto-gnutls8 1.11.0-1+deb13u1 pool/main/n/ngtcp2/libngtcp2-crypto-gnutls8_1.11.0-1+deb13u1_amd64.deb 2a7f109c0c4db6a800e4661c5e5e34e1f1f83c8162482276183d1ada9da7c96c"
    "libp11-kit0 0.25.5-3 pool/main/p/p11-kit/libp11-kit0_0.25.5-3_amd64.deb 784bf2063e166c8bc851a32623b74ebd85c499043a9d57c5bbd64fa63447f45a"
    "libpsl5t64 0.21.2-1.1+b1 pool/main/libp/libpsl/libpsl5t64_0.21.2-1.1+b1_amd64.deb 59d42bb1f9ebc0d1776fe616efb08a7a8568b05982e00f70b03c63863db768ab"
    "libreadline8t64 8.2-6 pool/main/r/readline/libreadline8t64_8.2-6_amd64.deb eeadf2b5e755c9f183883feea2d9b5b28560284275d5f54d3e55d0923b1d0967"
    "librtmp1 2.4+20151223.gitfa8646d.1-2+b5 pool/main/r/rtmpdump/librtmp1_2.4+20151223.gitfa8646d.1-2+b5_amd64.deb 93baa2004cbe6c8721b9e81beed078612540aef120970b4751305c51c6697368"
    "libsasl2-2 2.1.28+dfsg1-9 pool/main/c/cyrus-sasl2/libsasl2-2_2.1.28+dfsg1-9_amd64.deb 66e49d7ae026811b49a0050f18b0325960a2625ffd1ff60d91b7844a815fa9d2"
    "libsasl2-modules-db 2.1.28+dfsg1-9 pool/main/c/cyrus-sasl2/libsasl2-modules-db_2.1.28+dfsg1-9_amd64.deb a5c38659fbd62c33c6d9bfa2be43e75a572d1818531aad32dd74d0a58cc4bd19"
    "libslang2 2.3.3-5+b2 pool/main/s/slang2/libslang2_2.3.3-5+b2_amd64.deb 49b52a2cbe0f2257f4f7c68a0eaecd90962edabf08097611548b3ea4bd73292e"
    "libssh2-1t64 1.11.1-1+deb13u2 pool/main/libs/libssh2/libssh2-1t64_1.11.1-1+deb13u2_amd64.deb dbb1024c192d4d292b7cfa902b96076cfe81b56a5eed4fb28da36e8bf543e49a"
    "libssl3t64 3.5.9-1~deb13u1 pool/main/o/openssl/libssl3t64_3.5.9-1~deb13u1_amd64.deb ffefb9af363e0e4592251b2533eb06453c8e470f7772e40263c4b2129251a6d5"
    "libtasn1-6 4.20.0-2+deb13u1 pool/main/libt/libtasn1-6/libtasn1-6_4.20.0-2+deb13u1_amd64.deb 23fec6e06583ce2bad9b2c04c9b485e90440e259b1abf8677cd80d3ce60831ad"
    "libteamdctl0 1.31-1+b2 pool/main/libt/libteam/libteamdctl0_1.31-1+b2_amd64.deb 05deaf3ed534c32213071e7e2d1b804117bd767e8fb52c5560d9cb8d4253008d"
    "libunistring5 1.3-2 pool/main/libu/libunistring/libunistring5_1.3-2_amd64.deb 6dd3490bef06ea1096f32d10766b7e016cf579bfae8451d1b7df15ce05b8aa46"
    "openssl-provider-legacy 3.5.9-1~deb13u1 pool/main/o/openssl/openssl-provider-legacy_3.5.9-1~deb13u1_amd64.deb 67c70904c8d494b4631e136a6bdb692cbb44515757d63c55e7bd1d2016f9f09f"
    "readline-common 8.2-6 pool/main/r/readline/readline-common_8.2-6_all.deb f77e8aa0bf0de618f11cb0b21658a4ed60f177d63b3cf26d7fc3706b6d0eaaa9"
    "gcc-14-base 14.2.0-19 pool/main/g/gcc-14/gcc-14-base_14.2.0-19_amd64.deb 5b6825de4263824b78c4c51f6476414f3b4e89c2ab63e81dc8b9b5501e867cf6"
    "libatomic1 14.2.0-19 pool/main/g/gcc-14/libatomic1_14.2.0-19_amd64.deb 212b399aae2f7299203d261a57e49372e09565a9a5ea971905f94a3960366c05"

    # Phase 4b: Mozilla trust store (the bundle is generated in assemble_artifacts).
    "ca-certificates ${CA_CERTIFICATES_VERSION} pool/main/c/ca-certificates/ca-certificates_${CA_CERTIFICATES_VERSION}_all.deb c10585ac22c7f617a73d394eea29ba71d0356f350ae973b19043d1b017f80f54"

    # Phase 4b: essential linux-firmware blobs (Debian splits the upstream tree).
    "firmware-linux-free 20241210-2 pool/main/f/firmware-free/firmware-linux-free_20241210-2_all.deb 0b7c194014d9344363c6be5fabbb808cf72a3099b4ba57ec3af2144c29f56db3"
    "firmware-iwlwifi ${LINUX_FIRMWARE_VERSION} pool/non-free-firmware/f/firmware-nonfree/firmware-iwlwifi_${LINUX_FIRMWARE_VERSION}_all.deb ec0e18c0214abb1402b244c41e8f6769ffb3f4d75486536c007c5bef95f08cf5"
    "firmware-realtek ${LINUX_FIRMWARE_VERSION} pool/non-free-firmware/f/firmware-nonfree/firmware-realtek_${LINUX_FIRMWARE_VERSION}_all.deb 925755a9b0891c7dc39bbb73d28ab8f7193d37303b5022e8bc9d458b9b4aaa4e"
    "firmware-atheros ${LINUX_FIRMWARE_VERSION} pool/non-free-firmware/f/firmware-nonfree/firmware-atheros_${LINUX_FIRMWARE_VERSION}_all.deb 8387a45e9307052858185620ab30efebbf9660b072d6c8309673bf112e291f35"
    "firmware-brcm80211 ${LINUX_FIRMWARE_VERSION} pool/non-free-firmware/f/firmware-nonfree/firmware-brcm80211_${LINUX_FIRMWARE_VERSION}_all.deb 266cc703e2299f5253fd1ff9a1fd625d85a2c8e5a88b1a65fcc190ac384ce3d7"
)

CACHE_ROOT="${KOMA_USERLAND_CACHE:-$ROOT/build/cache/userland-base}"
CACHE_KEY="debian-${DEBIAN_SUITE}-uutils-${UUTILS_VERSION}-sudo-rs-${SUDO_RS_VERSION}-net-${NETWORK_STACK_VERSION}"
CACHE_DIR="$CACHE_ROOT/$CACHE_KEY"
DOWNLOAD_DIR="$CACHE_ROOT/downloads"
ARTIFACT_DIR="$CACHE_DIR/artifacts"
MANIFEST="$ARTIFACT_DIR/userland-base-manifest.json"

BUILD_CONFIG_SIGNATURE="koma-4b-userland-base-r2"
BUILD_CONFIG_SHA256="$(
    printf '%s\n' \
        "$BUILD_CONFIG_SIGNATURE" \
        "uutils=$UUTILS_VERSION" \
        "sudo-rs=$SUDO_RS_VERSION" \
        "debian=$DEBIAN_SUITE" \
        "dbus=$DBUS_VERSION" \
        "network-manager=$NETWORK_MANAGER_VERSION" \
        "iwd=$IWD_VERSION" \
        "ca-certificates=$CA_CERTIFICATES_VERSION" \
        "linux-firmware=$LINUX_FIRMWARE_VERSION" \
        "network-stack=$NETWORK_STACK_VERSION" \
        "${DEBIAN_PACKAGES[@]}" | sha256sum | awk '{print $1}'
)"

FORCE=0
PRINT_ARTIFACTS=0

usage() {
    echo "usage: $0 [--force] [--print-artifacts]"
    echo
    echo "  Builds the Phase 4a/4b base userland from pinned upstream artifacts"
    echo "  into a versioned local cache."
    echo
    echo "  env: KOMA_USERLAND_CACHE (default build/cache/userland-base)"
}

for argument in "$@"; do
    case "$argument" in
        --force)
            FORCE=1
            ;;
        --print-artifacts)
            PRINT_ARTIFACTS=1
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "[FAIL] unknown argument: $argument" >&2
            usage >&2
            exit 2
            ;;
    esac
done

log() {
    if [[ "$PRINT_ARTIFACTS" -eq 1 ]]; then
        echo "[INFO] $*" >&2
    else
        echo "[INFO] $*"
    fi
}

fail() {
    echo "[FAIL] $*" >&2
    exit 1
}

for command in curl tar sha256sum dpkg-deb python3 find; do
    if ! command -v "$command" >/dev/null 2>&1; then
        fail "required command is missing: $command"
    fi
done

mkdir -p "$CACHE_ROOT" "$DOWNLOAD_DIR" "$CACHE_DIR"

fetch_verified() {
    local url="$1"
    local expected="$2"
    local destination="$3"

    if [[ -s "$destination" ]] && printf '%s  %s\n' "$expected" "$destination" | sha256sum -c --status; then
        return 0
    fi
    rm -f "$destination"
    log "downloading $(basename "$destination")"
    curl -fsSL --retry 3 --continue-at - --max-time 600 "$url" -o "$destination" ||
        fail "cannot download $url"
    printf '%s  %s\n' "$expected" "$destination" | sha256sum -c --status ||
        fail "SHA256 mismatch for $destination"
}

cache_is_valid() {
    [[ "$FORCE" -eq 0 ]] || return 1
    [[ -s "$MANIFEST" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/coreutils" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/sudo" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/mount" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/setpriv" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/agetty" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/getty" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/mke2fs" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/mkfs.fat" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/dbus-daemon" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/NetworkManager" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/nmcli" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/libexec/iwd" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/bin/iwctl" ]] || return 1
    [[ -x "$ARTIFACT_DIR/linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper" ]] || return 1
    [[ -s "$ARTIFACT_DIR/linux/resources/lib/ssl/certs/ca-certificates.crt" ]] || return 1
    [[ -d "$ARTIFACT_DIR/linux/resources/lib/firmware/rtl_nic" ]] || return 1
    [[ -d "$ARTIFACT_DIR/linux/resources/lib/NetworkManager" ]] || return 1
    [[ -s "$ARTIFACT_DIR/linux/resources/lib/ld-linux-x86-64.so.2" ]] || return 1
    [[ -d "$ARTIFACT_DIR/linux/resources/lib/security" ]] || return 1
    [[ -L "$ARTIFACT_DIR/linux/resources/sbin" ]] || return 1
    python3 - "$MANIFEST" "$BUILD_CONFIG_SHA256" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
raise SystemExit(0 if manifest.get("build_config_sha256") == sys.argv[2] else 1)
PY
}

copy_binary() {
    local source="$1"
    local destination="$2"
    local mode="${3:-0755}"
    [[ -f "$source" ]] || fail "expected binary from pinned package is missing: $source"
    install -m "$mode" "$source" "$ARTIFACT_DIR/linux/resources/bin/$destination"
}

copy_debian_runtime() {
    local stage="$1"
    local resources="$ARTIFACT_DIR/linux/resources"
    local lib="$resources/lib"
    local loader

    mkdir -p "$lib/x86_64-linux-gnu/security"
    loader="$(find "$stage" -type f -name 'ld-linux-x86-64.so.2' | head -n 1)"
    [[ -n "$loader" ]] || fail "glibc loader is missing from the pinned libc6 package"
    cp -L "$loader" "$lib/ld-linux-x86-64.so.2"
    chmod 0755 "$lib/ld-linux-x86-64.so.2"

    local library
    while IFS= read -r library; do
        cp -L "$library" "$lib/$(basename "$library")"
        chmod 0644 "$lib/$(basename "$library")"
    done < <(
        find "$stage" \( -type f -o -type l \) \
            \( -path '*/lib/x86_64-linux-gnu/*.so*' \
            -o -path '*/usr/lib/x86_64-linux-gnu/*.so*' \
            -o -path '*/lib64/*.so*' \) \
            ! -path '*/security/*' | sort -u
    )
    chmod 0755 "$lib/ld-linux-x86-64.so.2"

    local pam_module
    while IFS= read -r pam_module; do
        cp -L "$pam_module" "$lib/x86_64-linux-gnu/security/$(basename "$pam_module")"
        chmod 0644 "$lib/x86_64-linux-gnu/security/$(basename "$pam_module")"
    done < <(find "$stage" -type f -path '*/security/*.so' | sort -u)
    ln -sfn x86_64-linux-gnu/security "$lib/security"

    # Debian's loader searches the multiarch directory first. Expose the flat
    # runtime tree there without duplicating bytes in the image.
    local flat
    while IFS= read -r flat; do
        ln -sfn "../$(basename "$flat")" "$lib/x86_64-linux-gnu/$(basename "$flat")"
    done < <(find "$lib" -maxdepth 1 -type f -name 'lib*.so*' | sort -u)

    # NSS is loaded through dlopen and does not appear in ldd output.
    [[ -e "$lib/libnss_files.so.2" ]] || fail "libnss_files.so.2 is missing from the pinned libc6 package"
}

install_uutils() {
    local resources="$ARTIFACT_DIR/linux/resources"
    local archive="$DOWNLOAD_DIR/coreutils-${UUTILS_VERSION}-x86_64-unknown-linux-musl.tar.gz"
    local unpack="$CACHE_DIR/uutils"

    fetch_verified "$UUTILS_URL" "$UUTILS_SHA256" "$archive"
    rm -rf "$unpack"
    mkdir -p "$unpack"
    tar -xzf "$archive" -C "$unpack" --strip-components=1
    [[ -x "$unpack/coreutils" ]] || fail "uutils coreutils binary is missing from the release archive"
    install -m 0755 "$unpack/coreutils" "$resources/bin/coreutils"

    local applet
    while IFS= read -r applet; do
        [[ -n "$applet" ]] || continue
        ln -sfn coreutils "$resources/bin/$applet"
    done < <(
        "$resources/bin/coreutils" --list |
            tr -d '[]", ' |
            sed '/^$/d'
    )
}

install_sudo_rs() {
    local resources="$ARTIFACT_DIR/linux/resources"
    local archive="$DOWNLOAD_DIR/sudo-${SUDO_RS_VERSION}.tar.gz"
    local unpack="$CACHE_DIR/sudo-rs"

    fetch_verified "$SUDO_RS_URL" "$SUDO_RS_SHA256" "$archive"
    rm -rf "$unpack"
    mkdir -p "$unpack"
    tar -xzf "$archive" -C "$unpack" --strip-components=0
    install -m 4755 "$unpack/bin/sudo" "$resources/bin/sudo"
    install -m 0755 "$unpack/bin/sudoedit" "$resources/bin/sudoedit"
    install -m 0755 "$unpack/bin/visudo" "$resources/bin/visudo"
}

install_network_stack() {
    local stage="$1"
    local resources="$ARTIFACT_DIR/linux/resources"

    # D-Bus system bus and diagnostics.
    copy_binary "$stage/usr/bin/dbus-daemon" dbus-daemon
    copy_binary "$stage/usr/bin/dbus-send" dbus-send
    copy_binary "$stage/usr/bin/dbus-monitor" dbus-monitor
    copy_binary "$stage/usr/bin/dbus-uuidgen" dbus-uuidgen
    mkdir -p "$resources/share/dbus-1/system.d" "$resources/share/dbus-1/session.d"
    cp "$stage/usr/share/dbus-1/system.conf" "$resources/share/dbus-1/system.conf"
    cp "$stage/usr/share/dbus-1/session.conf" "$resources/share/dbus-1/session.conf"
    cp "$stage/usr/share/dbus-1/system.d/"*.conf "$resources/share/dbus-1/system.d/"
    chmod 0644 "$resources/share/dbus-1/"*.conf "$resources/share/dbus-1/system.d/"*.conf

    # NetworkManager binary, CLI and data/plugins. The CLI is the diagnostic and
    # provisioning interface used by the network E2E test.
    copy_binary "$stage/usr/sbin/NetworkManager" NetworkManager
    copy_binary "$stage/usr/bin/nmcli" nmcli
    copy_binary "$stage/usr/bin/nm-online" nm-online
    copy_binary "$stage/usr/bin/nmtui" nmtui
    mkdir -p "$resources/lib/NetworkManager" "$resources/lib/x86_64-linux-gnu/NetworkManager"
    cp -a "$stage/usr/lib/NetworkManager/." "$resources/lib/NetworkManager/"
    cp -a "$stage/usr/lib/x86_64-linux-gnu/NetworkManager/." \
        "$resources/lib/x86_64-linux-gnu/NetworkManager/"

    # NetworkManager helpers and the iwd daemon live in libexec so the upstream
    # /usr/libexec paths resolve through the /usr -> /linux/resources symlink.
    mkdir -p "$resources/libexec"
    local helper
    for helper in nm-daemon-helper nm-dhcp-helper nm-dispatcher nm-priv-helper; do
        if [[ -f "$stage/usr/libexec/$helper" ]]; then
            install -m 0755 "$stage/usr/libexec/$helper" "$resources/libexec/$helper"
        fi
    done
    install -m 0755 "$stage/usr/libexec/iwd" "$resources/libexec/iwd"
    ln -sfn ../libexec/iwd "$resources/bin/iwd"
    copy_binary "$stage/usr/bin/iwctl" iwctl

    # Copy the upstream D-Bus activation files only for services whose binaries
    # are actually present. The system bus itself is started by komad, so these
    # files are a diagnostic/compatibility aid, not the boot mechanism.
    mkdir -p "$resources/share/dbus-1/system-services"
    local service
    for service in "$stage/usr/share/dbus-1/system-services/"*.service; do
        [[ -f "$service" ]] || continue
        cp "$service" "$resources/share/dbus-1/system-services/"
    done
    chmod 0644 "$resources/share/dbus-1/system-services/"*.service 2>/dev/null || true

    # dbus-daemon runs as the unprivileged messagebus user and cannot exec
    # root services directly. The upstream setuid launch helper lives in
    # the "dbus" package (not in "dbus-daemon") and is required for
    # org.freedesktop.nm_dispatcher activation. /usr -> /linux/resources, so the
    # configured path /usr/lib/dbus-1.0/... resolves to this file. Ownership and
    # the final 4754 root:messagebus mode are applied when the disk image is
    # assembled.
    mkdir -p "$resources/lib/dbus-1.0"
    install -m 4754 \
        "$stage/usr/lib/dbus-1.0/dbus-daemon-launch-helper" \
        "$resources/lib/dbus-1.0/dbus-daemon-launch-helper"

    # Keep the versions discoverable by humans and by the image manifest.
    {
        echo "dbus=${DBUS_VERSION}"
        echo "network-manager=${NETWORK_MANAGER_VERSION}"
        echo "iwd=${IWD_VERSION}"
    } > "$resources/share/koma-network-stack.txt"
}

install_ca_certificates() {
    local stage="$1"
    local resources="$ARTIFACT_DIR/linux/resources"
    local bundle="$resources/lib/ssl/certs/ca-certificates.crt"
    local sources="$resources/share/ca-certificates/mozilla"

    mkdir -p "$resources/lib/ssl/certs" "$resources/share/ca-certificates"
    cp -a "$stage/usr/share/ca-certificates/." "$resources/share/ca-certificates/"

    local certificate
    : > "$bundle"
    while IFS= read -r certificate; do
        [[ -f "$certificate" ]] || continue
        cat "$certificate" >> "$bundle"
    done < <(find "$sources" -maxdepth 1 -type f -name '*.crt' | sort)
    chmod 0644 "$bundle"

    local count
    count="$(grep -c '^-----BEGIN CERTIFICATE-----' "$bundle" || true)"
    [[ "$count" -ge 100 ]] || fail "CA bundle contains only $count certificates"
    printf '%s\n' "$count" > "$resources/share/ca-certificates/bundle-certificate-count"
}

install_firmware() {
    local stage="$1"
    local resources="$ARTIFACT_DIR/linux/resources"
    local firmware="$resources/lib/firmware"

    mkdir -p "$firmware"
    if [[ -d "$stage/usr/lib/firmware" ]]; then
        cp -a "$stage/usr/lib/firmware/." "$firmware/"
    fi
    if [[ -d "$stage/lib/firmware" ]]; then
        cp -a "$stage/lib/firmware/." "$firmware/"
    fi
    rm -f "$firmware/README"

    compgen -G "$firmware/iwlwifi-*.ucode" >/dev/null \
        || fail "essential iwlwifi firmware is missing"
    [[ -f "$firmware/rtl_nic/rtl8168h-2.fw" ]] \
        || fail "essential Realtek NIC firmware is missing"
    compgen -G "$firmware/brcm/brcmfmac*" >/dev/null \
        || fail "essential Broadcom Wi-Fi firmware is missing"
    if ! compgen -G "$firmware/ath10k/*" >/dev/null && ! compgen -G "$firmware/ath11k/*" >/dev/null; then
        fail "essential Atheros Wi-Fi firmware is missing"
    fi

    local count
    count="$(find "$firmware" -type f | wc -l | tr -d '[:space:]')"
    printf '%s\n' "$count" > "$resources/share/linux-firmware-file-count"
}

assemble_artifacts() {
    local stage="$CACHE_DIR/stage"
    local resources="$ARTIFACT_DIR/linux/resources"

    rm -rf "$ARTIFACT_DIR" "$stage"
    mkdir -p "$resources/bin" "$resources/lib"

    local entry name version pool_path sha archive destination
    for entry in "${DEBIAN_PACKAGES[@]}"; do
        read -r name version pool_path sha <<<"$entry"
        destination="$DOWNLOAD_DIR/$(basename "$pool_path")"
        fetch_verified "$DEBIAN_MIRROR/$pool_path" "$sha" "$destination"
        dpkg-deb -x "$destination" "$stage"
    done

    install_uutils

    # util-linux and the split mount/fdisk/login packages.
    copy_binary "$stage/usr/bin/findmnt" findmnt
    copy_binary "$stage/usr/bin/lsblk" lsblk
    copy_binary "$stage/usr/bin/setpriv" setpriv
    copy_binary "$stage/usr/bin/su" su 4755
    copy_binary "$stage/usr/sbin/agetty" agetty
    copy_binary "$stage/usr/sbin/blkid" blkid
    copy_binary "$stage/usr/bin/mount" mount 4755
    copy_binary "$stage/usr/bin/umount" umount 4755
    copy_binary "$stage/usr/sbin/cfdisk" cfdisk
    copy_binary "$stage/usr/bin/login" login 4755
    copy_binary "$stage/usr/sbin/nologin" nologin
    # util-linux agetty is also the supported getty implementation; expose the
    # traditional name so an init/supervisor may use either spelling.
    ln -sfn agetty "$resources/bin/getty"

    # shadow tools.
    copy_binary "$stage/usr/bin/passwd" passwd 4755
    copy_binary "$stage/usr/bin/chsh" chsh 4755
    copy_binary "$stage/usr/bin/gpasswd" gpasswd 4755
    copy_binary "$stage/usr/bin/chfn" chfn 4755
    copy_binary "$stage/usr/sbin/chpasswd" chpasswd
    copy_binary "$stage/usr/sbin/useradd" useradd
    copy_binary "$stage/usr/sbin/usermod" usermod
    copy_binary "$stage/usr/sbin/userdel" userdel
    copy_binary "$stage/usr/sbin/groupadd" groupadd
    copy_binary "$stage/usr/sbin/groupmod" groupmod
    copy_binary "$stage/usr/sbin/groupdel" groupdel
    copy_binary "$stage/usr/sbin/unix_chkpwd" unix_chkpwd 4755

    # e2fsprogs and dosfstools.
    for tool in mke2fs e2fsck tune2fs resize2fs dumpe2fs e2image badblocks; do
        copy_binary "$stage/usr/sbin/$tool" "$tool"
    done
    copy_binary "$stage/usr/sbin/mkfs.fat" mkfs.fat
    copy_binary "$stage/usr/sbin/fsck.fat" fsck.fat
    copy_binary "$stage/usr/sbin/fatlabel" fatlabel

    ln -sfn mke2fs "$resources/bin/mkfs.ext4"
    ln -sfn e2fsck "$resources/bin/fsck.ext4"
    ln -sfn mkfs.fat "$resources/bin/mkfs.vfat"
    ln -sfn fsck.fat "$resources/bin/fsck.vfat"

    install_sudo_rs
    install_network_stack "$stage"
    install_ca_certificates "$stage"
    install_firmware "$stage"
    copy_debian_runtime "$stage"

    # PAM helpers and some shadow tools resolve /usr/sbin explicitly. /usr is
    # an alias for /linux/resources, so expose the same binaries under sbin.
    ln -sfn bin "$resources/sbin"

    # Verify that the assembled tree is self-consistent before it is cached.
    local loader="$resources/lib/ld-linux-x86-64.so.2"
    local binary
    for binary in \
        "$resources/bin/coreutils" \
        "$resources/bin/sudo" \
        "$resources/bin/setpriv" \
        "$resources/bin/mount" \
        "$resources/bin/umount" \
        "$resources/bin/cfdisk" \
        "$resources/bin/agetty" \
        "$resources/bin/getty" \
        "$resources/bin/login" \
        "$resources/bin/passwd" \
        "$resources/bin/mke2fs" \
        "$resources/bin/e2fsck" \
        "$resources/bin/mkfs.fat" \
        "$resources/bin/fsck.fat" \
        "$resources/bin/dbus-daemon" \
        "$resources/bin/dbus-send" \
        "$resources/bin/NetworkManager" \
        "$resources/bin/nmcli" \
        "$resources/bin/iwctl" \
        "$resources/libexec/iwd"; do
        [[ -x "$binary" ]] || fail "assembled binary is missing: $binary"
    done
    "$loader" --library-path "$resources/lib" "$resources/bin/coreutils" --version >/dev/null ||
        fail "assembled coreutils cannot run with the collected runtime"
    "$loader" --library-path "$resources/lib" "$resources/bin/mount" --version >/dev/null ||
        fail "assembled mount cannot run with the collected runtime"
    [[ -e "$resources/lib/libfdisk.so.1" ]] \
        || fail "libfdisk.so.1 is missing from the collected cfdisk runtime"
    "$loader" --library-path "$resources/lib" "$resources/bin/cfdisk" --version >/dev/null ||
        fail "assembled cfdisk cannot run with the collected runtime"
    "$loader" --library-path "$resources/lib" "$resources/bin/mke2fs" -V >/dev/null 2>&1 ||
        fail "assembled mke2fs cannot run with the collected runtime"
    "$loader" --library-path "$resources/lib" "$resources/bin/dbus-daemon" --version >/dev/null ||
        fail "assembled dbus-daemon cannot run with the collected runtime"
    "$loader" --library-path "$resources/lib" "$resources/bin/nmcli" --version >/dev/null ||
        fail "assembled nmcli cannot run with the collected runtime"
    "$loader" --library-path "$resources/lib" "$resources/bin/NetworkManager" --version >/dev/null ||
        fail "assembled NetworkManager cannot run with the collected runtime"
    "$loader" --library-path "$resources/lib" "$resources/libexec/iwd" --version >/dev/null ||
        fail "assembled iwd cannot run with the collected runtime"
    "$loader" --library-path "$resources/lib" --list \
        "$resources/lib/dbus-1.0/dbus-daemon-launch-helper" >/dev/null ||
        fail "assembled dbus-daemon-launch-helper cannot resolve its runtime libraries"
    [[ -x "$resources/lib/dbus-1.0/dbus-daemon-launch-helper" ]] \
        || fail "assembled dbus-daemon-launch-helper is missing"
    local dispatcher_service="$resources/share/dbus-1/system-services/org.freedesktop.nm_dispatcher.service"
    [[ -f "$dispatcher_service" ]] \
        || fail "D-Bus activation file for org.freedesktop.nm_dispatcher is missing"
    grep -q '^Exec=/usr/libexec/nm-dispatcher$' "$dispatcher_service" \
        || fail "org.freedesktop.nm_dispatcher does not point at /usr/libexec/nm-dispatcher"
    [[ -x "$resources/libexec/nm-dispatcher" ]] \
        || fail "nm-dispatcher is missing from the assembled libexec tree"
    grep -q '<servicehelper>/usr/lib/dbus-1.0/dbus-daemon-launch-helper</servicehelper>' \
        "$resources/share/dbus-1/system.conf" \
        || fail "dbus system.conf does not use the packaged launch helper"
    [[ -s "$resources/lib/ssl/certs/ca-certificates.crt" ]] \
        || fail "assembled CA bundle is missing"
    [[ -d "$resources/lib/firmware/rtl_nic" ]] \
        || fail "assembled firmware tree is missing"
    # sudo-rs refuses to run unless it is owned by uid 0 and has the setuid
    # bit. The artifact is installed as root during image assembly, so only
    # validate its ELF/runtime dependencies here when the builder is not root.
    if [[ "$(id -u)" -eq 0 ]]; then
        "$loader" --library-path "$resources/lib" "$resources/bin/sudo" --version >/dev/null ||
            fail "assembled sudo-rs cannot run with the collected runtime"
    else
        "$loader" --library-path "$resources/lib" --list "$resources/bin/sudo" >/dev/null ||
            fail "assembled sudo-rs cannot resolve its runtime libraries"
    fi
}

write_manifest() {
    python3 - \
        "$ARTIFACT_DIR" \
        "$MANIFEST" \
        "$BUILD_CONFIG_SHA256" \
        "$UUTILS_VERSION" \
        "$UUTILS_SHA256" \
        "$SUDO_RS_VERSION" \
        "$SUDO_RS_SHA256" \
        "$DEBIAN_SUITE" \
        "$DBUS_VERSION" \
        "$NETWORK_MANAGER_VERSION" \
        "$IWD_VERSION" \
        "$CA_CERTIFICATES_VERSION" \
        "$LINUX_FIRMWARE_VERSION" \
        "$NETWORK_STACK_VERSION" \
        "${DEBIAN_PACKAGES[@]}" <<'PY'
import hashlib
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

(
    artifact_dir,
    manifest_path,
    build_config_sha256,
    uutils_version,
    uutils_sha256,
    sudo_rs_version,
    sudo_rs_sha256,
    debian_suite,
    dbus_version,
    network_manager_version,
    iwd_version,
    ca_certificates_version,
    linux_firmware_version,
    network_stack_version,
    *package_rows,
) = sys.argv[1:]

artifact = Path(artifact_dir)
resources = artifact / "linux" / "resources"


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def relative_files(root):
    if not root.is_dir():
        return []
    return sorted(
        str(path.relative_to(artifact))
        for path in root.rglob("*")
        if path.is_file() and not path.is_symlink()
    )


packages = []
for row in package_rows:
    name, version, pool_path, digest = row.split()
    packages.append(
        {
            "name": name,
            "version": version,
            "source": pool_path,
            "sha256": digest,
        }
    )

binaries = [
    "coreutils",
    "sudo",
    "sudoedit",
    "visudo",
    "findmnt",
    "lsblk",
    "setpriv",
    "su",
    "agetty",
    "getty",
    "blkid",
    "mount",
    "umount",
    "cfdisk",
    "login",
    "nologin",
    "passwd",
    "chsh",
    "gpasswd",
    "chfn",
    "chpasswd",
    "useradd",
    "usermod",
    "userdel",
    "groupadd",
    "groupmod",
    "groupdel",
    "unix_chkpwd",
    "mke2fs",
    "e2fsck",
    "tune2fs",
    "resize2fs",
    "dumpe2fs",
    "e2image",
    "badblocks",
    "mkfs.fat",
    "fsck.fat",
    "fatlabel",
    "dbus-daemon",
    "dbus-send",
    "dbus-monitor",
    "dbus-uuidgen",
    "NetworkManager",
    "nmcli",
    "nm-online",
    "nmtui",
    "iwctl",
]


def count_ca_certificates(bundle):
    marker = b"-----BEGIN CERTIFICATE-----"
    return bundle.read_bytes().count(marker)


firmware_root = resources / "lib" / "firmware"
firmware_file_count = sum(
    1
    for path in firmware_root.rglob("*")
    if path.is_file() or path.is_symlink()
)
ca_bundle = resources / "lib" / "ssl" / "certs" / "ca-certificates.crt"
ca_count = count_ca_certificates(ca_bundle)
network_binaries = {
    name: {
        "path": f"linux/resources/bin/{name}",
        "sha256": sha256(resources / "bin" / name),
    }
    for name in ("dbus-daemon", "dbus-send", "NetworkManager", "nmcli", "iwctl")
    if (resources / "bin" / name).is_file()
}
network_binaries["iwd"] = {
    "path": "linux/resources/libexec/iwd",
    "sha256": sha256(resources / "libexec" / "iwd"),
}
dbus_launch_helper = resources / "lib" / "dbus-1.0" / "dbus-daemon-launch-helper"

manifest = {
    "schema_version": 1,
    "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "build_config_sha256": build_config_sha256,
    "cache_key": "debian-{}-uutils-{}-sudo-rs-{}-net-{}".format(
        debian_suite, uutils_version, sudo_rs_version, network_stack_version
    ),
    "uutils": {
        "version": uutils_version,
        "source_sha256": uutils_sha256,
        "binary": "linux/resources/bin/coreutils",
    },
    "sudo_rs": {
        "version": sudo_rs_version,
        "source_sha256": sudo_rs_sha256,
        "binaries": {
            name: {
                "path": f"linux/resources/bin/{name}",
                "sha256": sha256(resources / "bin" / name),
            }
            for name in ("sudo", "sudoedit", "visudo")
        },
    },
    "debian": {
        "suite": debian_suite,
        "packages": packages,
        "pam_module_dir": "/linux/resources/lib/security",
        "loader": "/linux/resources/lib/ld-linux-x86-64.so.2",
    },
    "binaries": {
        name: {
            "path": f"linux/resources/bin/{name}",
            "sha256": sha256(resources / "bin" / name),
        }
        for name in binaries
        if (resources / "bin" / name).is_file()
    },
    "network": {
        "stack_version": network_stack_version,
        "dbus": {
            "version": dbus_version,
            "system_bus_socket": "/run/dbus/system_bus_socket",
            "config_dir": "/linux/resources/share/dbus-1",
            "launch_helper": "linux/resources/lib/dbus-1.0/dbus-daemon-launch-helper",
            "launch_helper_sha256": sha256(dbus_launch_helper),
        },
        "network_manager": {
            "version": network_manager_version,
            "binary": "linux/resources/bin/NetworkManager",
            "cli": "linux/resources/bin/nmcli",
            "data_dir": "/linux/resources/lib/NetworkManager",
            "plugin_dir": "/linux/resources/lib/x86_64-linux-gnu/NetworkManager",
        },
        "iwd": {
            "version": iwd_version,
            "binary": "linux/resources/libexec/iwd",
            "cli": "linux/resources/bin/iwctl",
            "interface_source": "dbus",
            "ip_configuration": "network-manager",
        },
        "binaries": network_binaries,
        "excluded_daemons": [
            "dhcpcd",
            "dhclient",
            "udhcpc",
            "systemd-networkd",
            "wpa_supplicant",
            "connman",
            "netctl",
        ],
    },
    "ca_certificates": {
        "version": ca_certificates_version,
        "bundle": "linux/resources/lib/ssl/certs/ca-certificates.crt",
        "bundle_sha256": sha256(ca_bundle),
        "certificate_count": ca_count,
        "source_dir": "linux/resources/share/ca-certificates/mozilla",
    },
    "linux_firmware": {
        "version": linux_firmware_version,
        "path": "linux/resources/lib/firmware",
        "file_count": firmware_file_count,
        "essential": [
            "iwlwifi-*.ucode",
            "rtl_nic/rtl8168h-2.fw",
            "brcm/brcmfmac*",
            "ath10k/*",
            "ath11k/*",
        ],
        "kernel_path": "/lib/firmware -> /linux/resources/lib/firmware",
    },
    "runtime_libraries": [
        path
        for path in relative_files(resources / "lib")
        if not path.startswith("linux/resources/lib/firmware/")
        and not path.startswith("linux/resources/lib/ssl/")
    ],
}

Path(manifest_path).write_text(
    json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
)
PY
}

if cache_is_valid; then
    log "reusing cached userland base: $ARTIFACT_DIR"
else
    log "building pinned userland base in $CACHE_DIR"
    assemble_artifacts
    write_manifest
    log "userland base artifacts ready: $ARTIFACT_DIR"
fi

if [[ "$PRINT_ARTIFACTS" -eq 1 ]]; then
    printf '%s\n' "$ARTIFACT_DIR"
else
    echo "[PASS] userland-base uutils=$UUTILS_VERSION sudo-rs=$SUDO_RS_VERSION debian=$DEBIAN_SUITE dbus=$DBUS_VERSION network-manager=$NETWORK_MANAGER_VERSION iwd=$IWD_VERSION ca-certificates=$CA_CERTIFICATES_VERSION firmware=$LINUX_FIRMWARE_VERSION"
    echo "[INFO] artifacts: $ARTIFACT_DIR"
    echo "[INFO] manifest: $MANIFEST"
fi
