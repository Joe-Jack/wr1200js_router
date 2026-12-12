#!/usr/bin/env bash
# Standalone, credential-free build on an ephemeral x86_64 Linux runner.
set -euo pipefail
umask 077
export LC_ALL=C
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
: "${RUNNER_TEMP:?requires a disposable Linux build directory}"
: "${GITHUB_WORKSPACE:?requires the checked out recipe}"
work=$(mktemp -d "$RUNNER_TEMP/wr1200js-anytls.XXXXXXXX")
bundle="$work/bundle"
mkdir "$bundle" "$work/sdk" "$work/staging" "$work/unwind" "$work/unwind-obj"
out="$GITHUB_WORKSPACE/stage1-out"
[[ ! -e "$out" ]] || { echo 'Refusing to overwrite an earlier result' >&2; exit 1; }
crate_sha=76b9817bd9d86ec695ac462bc0d454ec5014cc2ad130f1ee73fcf68267cbe6e8
sdk_sha=bb08478a46869009a2a8b85f88e266cc6b6d3ccefc34de61907ead2a986e08c9
sdk_file=openwrt-toolchain-23.05.5-ramips-mt7621_gcc-12.3.0_musl.Linux-x86_64.tar.xz
release_path=releases/23.05.5/targets/ramips/mt7621
nightly=nightly-2026-11-15
target=mipsel-unknown-linux-musl
fetch() { curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 --connect-timeout 12 --max-time 240 -o "$2" "$1"; }
check_sha() { printf '%s  %s\n' "$1" "$2" | sha256sum --check --status; }
fetch https://static.crates.io/crates/anytls/anytls-0.5.4.crate "$work/source.crate"
check_sha "$crate_sha" "$work/source.crate"
fetch "https://downloads.openwrt.org/$release_path/$sdk_file" "$work/toolchain.tar.xz" || \
    fetch "https://mirror-03.infra.openwrt.org/$release_path/$sdk_file" "$work/toolchain.tar.xz"
check_sha "$sdk_sha" "$work/toolchain.tar.xz"
tar -xzf "$work/source.crate" --no-same-owner -C "$work"
tar -xJf "$work/toolchain.tar.xz" --no-same-owner -C "$work/sdk"
src="$work/anytls-0.5.4"
cp "$src/Cargo.lock" "$work/published.lock"
python3 "$here/guard.py" prepare "$src"

shopt -s globstar nullglob
gccs=("$work/sdk"/**/bin/mipsel-openwrt-linux-musl-gcc)
if (( ${#gccs[@]} == 0 )); then gccs=("$work/sdk"/**/bin/mipsel-openwrt-linux-gcc); fi
(( ${#gccs[@]} == 1 )) || { echo 'Expected one MT7621 cross compiler' >&2; exit 1; }
gcc=${gccs[0]}; prefix=${gcc%-gcc}
export STAGING_DIR="$work/staging"
export PATH="${gcc%/*}:$PATH"
[[ $("$gcc" -dumpmachine) == mipsel-*-linux-musl* && -x "$prefix-ar" ]]
export CC_mipsel_unknown_linux_musl="$gcc" AR_mipsel_unknown_linux_musl="$prefix-ar"
export CFLAGS_mipsel_unknown_linux_musl='-march=mips32r2 -mabi=32 -msoft-float -mno-mips16'
export CARGO_TARGET_MIPSEL_UNKNOWN_LINUX_MUSL_LINKER="$gcc"
# No Rust-distributed musl CRT exists for this Tier 3 target; the SDK owns crt/libc.
export CARGO_TARGET_MIPSEL_UNKNOWN_LINUX_MUSL_RUSTFLAGS='-C target-feature=+crt-static -C link-self-contained=no -C relocation-model=static -C link-arg=-static -C link-arg=-no-pie'
export CARGO_TARGET_DIR="$work/target" CARGO_PROFILE_RELEASE_PANIC=abort
export CARGO_PROFILE_RELEASE_OPT_LEVEL=s CARGO_PROFILE_RELEASE_LTO=thin CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1
export CARGO_PROFILE_RELEASE_STRIP=symbols CARGO_INCREMENTAL=0
rustup toolchain install "$nightly" --profile minimal --component rust-src
sysroot=$(rustup run "$nightly" rustc --print sysroot)
libunwind=$("$gcc" -print-file-name=libunwind.a)
if [[ $libunwind != libunwind.a && $libunwind == "$work/sdk"/* && -f $libunwind ]]; then
    python3 "$here/guard.py" elf "$libunwind" > /dev/null
    unwind_dir=${libunwind%/*}; unwind_kind=sdk
elif [[ -f "$sysroot/lib/rustlib/src/rust/src/llvm-project/libunwind/src/UnwindLevel1.c" ]]; then
    # The pinned rust-src ships LLVM libunwind; no host libunwind.
    unwind_src="$sysroot/lib/rustlib/src/rust/src/llvm-project/libunwind"
    unwind_dir="$work/unwind"; unwind_obj="$work/unwind-obj"
    # libunwind.cpp is C++; the SDK ships cc1plus and the C++ headers. Every
    # translation unit gets its own language and standard.
    unwind_cc=$prefix-g++
    [[ -x $unwind_cc ]] || { echo 'The MT7621 SDK has no C++ compiler for libunwind.cpp' >&2; exit 1; }
    unwind_cflags=(-O3 -DNDEBUG -funwind-tables -fstrict-aliasing
        -fvisibility=hidden -fno-exceptions -fno-rtti -D_LIBUNWIND_DISABLE_VISIBILITY_ANNOTATIONS
        -D_LIBUNWIND_IS_NATIVE_ONLY=1 -I "$unwind_src/include" -march=mips32r2 -mabi=32
        -msoft-float -mno-mips16)
    for src in Unwind-sjlj.c UnwindLevel1-gcc-ext.c UnwindLevel1.c UnwindRegistersRestore.S UnwindRegistersSave.S Unwind-EHABI.cpp Unwind-seh.cpp libunwind.cpp; do
        case $src in
            *.S) objflags=(-x assembler-with-cpp) ;;
            *.c) objflags=(-x c -std=c99) ;;
            *) objflags=(-x c++ -std=c++17) ;;
        esac
        "$unwind_cc" "${unwind_cflags[@]}" "${objflags[@]}" -c "$unwind_src/src/$src" -o "$unwind_obj/${src%.*}.o"
    done
    "$prefix-ar" rcs "$unwind_dir/libunwind.a" "$unwind_obj"/*.o
    "$prefix-ar" t "$unwind_dir/libunwind.a" > "$bundle/unwind-members.txt"
    (( $(wc -l < "$bundle/unwind-members.txt") == 8 ))
    unwind_kind=rust-src
else
    echo 'No MIPS libunwind.a in the SDK or the pinned rust-src' >&2; exit 1
fi
export CARGO_TARGET_MIPSEL_UNKNOWN_LINUX_MUSL_RUSTFLAGS+=" -L native=$unwind_dir"
printf '%s\n' 'int main(void) { return 0; }' | "$gcc" -march=mips32r2 -mabi=32 -msoft-float -static -no-pie -x c - -o "$work/reference"
python3 "$here/guard.py" elf "$work/reference"
timeout 15s qemu-mipsel -cpu 24Kc "$work/reference"
# Prove the exact library resolves backtrace before the full client build.
cat > "$work/unwind-probe.c" <<'EOF'
#include <unwind.h>
static _Unwind_Reason_Code step(struct _Unwind_Context *context, void *arg) {
    (void)context;
    if (arg) (*(unsigned *)arg)++;
    return _URC_NO_REASON;
}
int main(void) {
    unsigned frames = 0;
    return _Unwind_Backtrace(step, &frames) || frames == 0;
}
EOF
"$gcc" -march=mips32r2 -mabi=32 -msoft-float -mno-mips16 -static -no-pie -o "$work/unwind-probe" \
    "$work/unwind-probe.c" -Wl,--trace-symbol=_Unwind_Backtrace -Wl,-Map="$work/unwind-probe.map" -L "$unwind_dir" -lunwind
python3 "$here/guard.py" elf "$work/unwind-probe"
grep -q "$unwind_dir/libunwind.a" "$work/unwind-probe.map"
timeout 15s qemu-mipsel -cpu 24Kc "$work/unwind-probe"
printf 'unwind_kind=%s\nunwind_sha256=%s\nunwind_source=%s\n' "$unwind_kind" \
    "$(sha256sum "$unwind_dir/libunwind.a" | cut -d' ' -f1)" \
    "$( [[ $unwind_kind == sdk ]] && printf 'SDK' || printf '%s' "$unwind_src" )" > "$bundle/unwind-info.txt"
opts=(--manifest-path "$src/Cargo.toml" --target "$target" --no-default-features --features client,relay,ctrlc2)
# Cargo may prune entries after the provider change. Never accept a new package identity/checksum.
cargo "+$nightly" tree "${opts[@]}" --edges normal,build --prefix none --format '{p}' --color never > "$bundle/dependencies.txt"
python3 "$here/guard.py" deps "$work/published.lock" "$src/Cargo.lock" "$bundle/dependencies.txt"
cargo "+$nightly" build "${opts[@]}" -Z build-std=std,panic_abort --locked --release --bin anytls-client
install -m 755 "$CARGO_TARGET_DIR/$target/release/anytls-client" "$bundle/anytls-client"
python3 "$here/guard.py" elf "$bundle/anytls-client" > "$bundle/abi.json"
probe() { timeout 15s qemu-mipsel -cpu 24Kc "$bundle/anytls-client" "$@"; }
version=$(probe --version); [[ "$version" == 'anytls-client 0.5.4 (wr1200js-stage1)' ]]
valid=$(printf '%s\n' 'anytls://fixture@unit.invalid:443/?sni=unit.invalid' | probe --check)
[[ "$valid" == config-ok ]]
# A crash, timeout, or unrelated runtime failure is not a valid negative result.
rc=0
printf '%s\n' 'anytls://fixture@unit.invalid/?insecure=1' | probe --check > "$work/reject.log" 2>&1 || rc=$?
[[ "$rc" == 1 && $(<"$work/reject.log") == *'TLS certificate verification is mandatory'* ]]
[[ $(<"$work/reject.log") != *'fixture'* ]]
cp "$src/Cargo.lock" "$bundle/Cargo.lock"
{
    printf 'recipe_commit=%s\n' "$(git -C "$GITHUB_WORKSPACE" rev-parse HEAD)"
    printf 'source=anytls 0.5.4\nsource_crate_sha256=%s\nopenwrt_toolchain_sha256=%s\n' "$crate_sha" "$sdk_sha"
    rustc "+$nightly" -vV; cargo "+$nightly" -V; "$gcc" --version; qemu-mipsel --version
    printf '%s\n' 'checks: ELF ABI, QEMU 24Kc version, libunwind backtrace, offline config accept/reject' 'NOT tested: Padavan Linux 3.4, real TLS handshake, router memory, flash or forwarding.'
} > "$bundle/build-info.txt"
(cd "$bundle" && sha256sum anytls-client abi.json Cargo.lock dependencies.txt build-info.txt unwind-info.txt unwind-members.txt > SHA256SUMS)
mkdir "$out"
tar -czf "$out/anytls-client-mipsel.tar.gz" -C "$bundle" anytls-client abi.json Cargo.lock dependencies.txt build-info.txt unwind-info.txt unwind-members.txt SHA256SUMS
(cd "$out" && sha256sum anytls-client-mipsel.tar.gz > anytls-client-mipsel.tar.gz.sha256)
