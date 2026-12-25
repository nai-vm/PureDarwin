#!/usr/bin/env bash
# Incremental ARM64 VIRT DEBUG builds against a matching Nix KC baseline.
set -eo pipefail
unset CDPATH
die() { echo "build-kc: $*" >&2; exit 1; }
[[ $# == 3 ]] || die "usage: $0 PUREDARWIN KC_RESULT BUILD_DIR"
checkout=$(cd "$1" && pwd -P)
baseline=$(cd "$2" && pwd -P)
xnu=src/Kernel/xnu
[[ -f $checkout/$xnu/Makefile && -f $baseline/kernel ]] || die "expected PureDarwin and its kc.arm64.virt.debug result"
mkdir -p "$3"
cd "$3"
work=$(pwd -P)
[[ $work != *[[:space:]]* && $work/ != "$checkout/"* ]] || die "use a separate build path without spaces"
mkdir .building || die "build already running in $work"
trap 'rmdir .building' EXIT

# Cache the same two environments as nix develop, including their GC roots.
# Avoid re-evaluating the flake (and hashing the checkout) on every edit.
if [[ ! -f inputs ]]; then
    [[ -z $(find . -mindepth 1 -maxdepth 1 ! -name .building -print -quit) ]] ||
        die "use an empty build directory"
    kc_drv=$(nix-store -q --deriver "$baseline")
    kernel_drv=$(nix-store -q --references "$kc_drv" | grep -- '-puredarwin-kernel-arm64-virt-debug-.*\.drv$') ||
        die "expected locally built kc.arm64.virt.debug"
    nix print-dev-env --profile kernel-env "$kernel_drv" >kernel.sh
    nix print-dev-env --profile kc-env "$kc_drv" >kc.sh
    nix-store -q --binding builder "$kernel_drv" >builder
    nix-store -q --outputs "$kernel_drv" >kernel-out
    printf '%s\n' "$checkout" "$baseline" >inputs
fi
printf '%s\n' "$checkout" "$baseline" | cmp -s - inputs || die "inputs changed, use a new build directory"

# macOS ships Bash 3. Nix stdenv needs the derivation's own Bash.
"$(cat builder)" -e -o pipefail -s -- "$checkout" "$xnu" <<'BUILD'
checkout=$1
xnu=$2
work=$PWD
(
    source kernel.sh
    scratch=$NIX_BUILD_TOP
    trap 'rm -rf "$scratch"' EXIT
    export NIX_BUILD_TOP=$work/source
    if [[ ! -d source ]]; then
        /bin/cp -Rc "$src" source.tmp
        chmod -R u+w source.tmp
        mv source.tmp source
    fi
    cd source
    # Keep Nix's patched build tools and Makefiles private to this tree.
    /usr/bin/rsync -rlt --delete --include='*/' --include='*.[ch]' --include='*.cpp' \
        --include='*.hpp' --include='*.s' --include='*.S' --exclude='*' \
        "$checkout/$xnu/" "$xnu/"
    if [[ ! -f ../configured ]]; then
        eval "$configurePhase"
        eval "$buildPhase"
        touch ../configured
    else
        # Replay only the SDK and compiler exports before the source edits.
        setup=${configurePhase%%'if [ -e src/Kernel/xnu/Makefile ]'*}
        [[ $setup != "$configurePhase" ]] || { echo "unexpected PureDarwin configurePhase" >&2; exit 1; }
        eval "$setup"
        # Ninja's ExternalProject stamp hides source edits. Replaying its entire
        # recipe also rewrites xnuVersion. Run just its Make command instead.
        inner=$(ninja -C build-nix -t commands xnu | awk -F ' && ' '
            /PUREDARWIN_XNU_TAG/ && $3 ~ / make .* install ARCH_CONFIGS=ARM64 / {
                sub(/ install ARCH_CONFIGS=/, " install_kernels ARCH_CONFIGS=", $3)
                print $1 " && " $3
            }')
        [[ -n $inner ]] || { echo "missing ARM64 XNU Make command" >&2; exit 1; }
        eval "${buildPhase%%ninja *}"
        eval "$inner"
    fi
)
(
    source kc.sh
    scratch=$NIX_BUILD_TOP
    trap 'rm -rf "$scratch"' EXIT
    original=$(cat kernel-out)
    local_kernel="$work/source/build-nix/$xnu/xnu"
    [[ -d $local_kernel/System/Library/Kernels && $buildPhase == *"$original"* ]] ||
        { echo "unexpected PureDarwin KC inputs" >&2; exit 1; }
    cd "$scratch"
    # Keep upstream's kext order, KC base, codeless bundles and kc-check.py.
    eval "${buildPhase//"$original"/"$local_kernel"}"
    cp kernel "$work/kernel.new"
    mv "$work/kernel.new" "$work/kernel"
)
BUILD
echo "$work/kernel"
