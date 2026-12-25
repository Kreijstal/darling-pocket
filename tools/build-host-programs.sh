#!/usr/bin/env bash
# Builds Darling's host programs for Android arm64 with the NDK, and copies
# them into out/lib/arm64-v8a as the APK ships them: an app may execute only
# its native libraries, so each program is named lib<name>.so.
#
#   libdarling.so        the launcher (src/startup/darling.c)
#   libmldr.so           the Mach-O loader every guest process runs in
#   libdarlingserver.so  the kernel server
#
# The Mach-O side is not built here: it is the same for Linux and Android
# (see make-runtime.sh). The Darling tree is $DARLING (../vibedarling-darling),
# its Android build directory build-android.
set -euo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
DARLING=${DARLING:-$HERE/../vibedarling-darling}
NDK=${NDK:-$HOME/.local/share/android-neutral-test/sdk/ndk/android-ndk-r27c}
CACHE=${DARLING_ANDROID_CACHE:-$HOME/.cache/darling-android}
LLVM=$NDK/toolchains/llvm/prebuilt/linux-x86_64
OUT=$HERE/out/lib/arm64-v8a
PACKAGE=dev.kreijstal.darlingpocket
mkdir -p "$CACHE" "$OUT"

# darlingserver switches contexts with getcontext/swapcontext, which Bionic
# lacks; libucontext has them.
UCONTEXT_COMMIT=49e671dd52ff6791295d8161ad3b6da7dc5f6f9d
if [ ! -f "$CACHE/libucontext/libucontext.a" ]; then
	[ -d "$CACHE/libucontext" ] || git clone -q https://github.com/kaniini/libucontext.git "$CACHE/libucontext"
	git -C "$CACHE/libucontext" checkout -q "$UCONTEXT_COMMIT"
	make -s -C "$CACHE/libucontext" ARCH=aarch64 CC="$LLVM/bin/aarch64-linux-android28-clang" \
		AR="$LLVM/bin/llvm-ar" libucontext.a
fi

# darlingserver checks code signatures with OpenSSL and reads entitlements with
# libxml2. Android offers neither to applications: both are linked in.
fetch() { # url sha256 directory
	local file=$CACHE/src/dl/${1##*/}
	[ -d "$3" ] && return
	mkdir -p "$CACHE/src/dl"
	[ -f "$file" ] || curl -fsSL -o "$file" "$1"
	echo "$2  $file" | sha256sum -c --quiet
	tar xf "$file" -C "$CACHE/src"
}
DEPS=$CACHE/server-deps
if [ ! -f "$DEPS/lib/libcrypto.a" ]; then
	fetch https://github.com/openssl/openssl/releases/download/openssl-3.5.4/openssl-3.5.4.tar.gz \
		967311f84955316969bdb1d8d4b983718ef42338639c621ec4c34fddef355e99 "$CACHE/src/openssl-3.5.4"
	(cd "$CACHE/src/openssl-3.5.4" && export ANDROID_NDK_ROOT=$NDK PATH=$LLVM/bin:$PATH &&
		./Configure android-arm64 -D__ANDROID_API__=28 no-shared no-tests no-apps no-docs no-engine no-dso \
			--prefix="$DEPS" --libdir=lib && make -j"$(nproc)" build_libs && make install_dev) > "$CACHE/openssl.log" 2>&1
fi
if [ ! -f "$DEPS/lib/libxml2.a" ]; then
	fetch https://download.gnome.org/sources/libxml2/2.14/libxml2-2.14.6.tar.xz \
		7ce458a0affeb83f0b55f1f4f9e0e55735dbfc1a9de124ee86fb4a66b597203a "$CACHE/src/libxml2-2.14.6"
	cmake -G Ninja -S "$CACHE/src/libxml2-2.14.6" -B "$CACHE/build/libxml2" -DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=28 \
		-DBUILD_SHARED_LIBS=OFF -DLIBXML2_WITH_ICONV=OFF -DLIBXML2_WITH_ZLIB=OFF -DLIBXML2_WITH_PYTHON=OFF \
		-DLIBXML2_WITH_TESTS=OFF -DLIBXML2_WITH_PROGRAMS=OFF -DCMAKE_INSTALL_PREFIX="$DEPS"
	ninja -C "$CACHE/build/libxml2" install
fi
# darlingserver's build asks for Termux's semaphore library, and uses none of it.
[ -f "$DEPS/lib/libempty.a" ] || "$LLVM/bin/llvm-ar" rcs "$DEPS/lib/libempty.a"

cat > "$CACHE/toolchain.cmake" <<TOOLCHAIN
set(ANDROID TRUE)
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_SYSROOT $LLVM/sysroot)
set(CMAKE_FIND_ROOT_PATH $DEPS)
set(CMAKE_C_COMPILER $LLVM/bin/clang)
set(CMAKE_CXX_COMPILER $LLVM/bin/clang++)
set(CMAKE_ASM_COMPILER $LLVM/bin/clang)
set(CMAKE_C_COMPILER_TARGET aarch64-linux-android28)
set(CMAKE_CXX_COMPILER_TARGET aarch64-linux-android28)
set(CMAKE_ASM_COMPILER_TARGET aarch64-linux-android28)
set(CMAKE_EXE_LINKER_FLAGS_INIT "-fuse-ld=lld -static-libstdc++ -Wl,-z,max-page-size=16384")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "-fuse-ld=lld -static-libstdc++ -Wl,-z,max-page-size=16384")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
TOOLCHAIN

# The install prefix is where the app unpacks the runtime; the launcher also
# takes it from DARLING_INSTALL_PREFIX. COMPONENTS=core: only the host
# programs are built from this tree, and the GUI parts want X11 to configure.
# DARLING_EMU_GUESTS: iOS applications need no x86 or PowerPC emulation.
BUILD=$DARLING/build-android
if [ ! -f "$BUILD/build.ninja" ]; then
	cmake -S "$DARLING" -B "$BUILD" -G Ninja -DCMAKE_TOOLCHAIN_FILE="$CACHE/toolchain.cmake" \
		-DTARGET_ARM64=ON -DTARGET_x86_64=OFF -DTARGET_i386=OFF -DCOMPONENTS=core \
		-DHOST_CXX=/usr/bin/clang++ -DCMAKE_INSTALL_PREFIX=/data/data/$PACKAGE/files/darling \
		-DHOST_C_COMPILER="$LLVM/bin/clang" \
		-DLIBUCONTEXT="$CACHE/libucontext/libucontext.a" -DLIBSEMAPHORE="$DEPS/lib/libempty.a" \
		-DOPENSSL_ROOT_DIR="$DEPS" -DOPENSSL_USE_STATIC_LIBS=ON -DDARLING_EMU_GUESTS= -DDARLING_SKIP_UNITS=openjdk
fi
ninja -C "$BUILD" darling mldr darlingserver

for program in src/startup/darling:libdarling.so src/startup/mldr/mldr:libmldr.so \
		src/external/darlingserver/darlingserver:libdarlingserver.so; do
	"$LLVM/bin/llvm-strip" -o "$OUT/${program#*:}" "$BUILD/${program%%:*}"
done
ls -l "$OUT"/libdarling.so "$OUT"/libmldr.so "$OUT"/libdarlingserver.so
