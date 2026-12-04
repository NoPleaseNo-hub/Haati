#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Haati Engine — SteamOS / Arch Linux (Steam Deck Desktop Mode) Setup & Build
# ==============================================================================
# Runs strictly in user space (no immutable SteamOS `/usr` edits required if
# toolchain packages or Distrobox/Homebrew tools are on PATH).
#
# Usage (from inside Haati_Engine/):
#   bash tools/steamos_setup.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENG_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ENG_ROOT"

echo "=== Haati Engine SteamOS / Linux Setup ($ENG_ROOT) ==="

# 1. Verify C/C++ build toolchain & Odin compiler
for tool in bash make cmake; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		echo "ERROR: '$tool' not found on PATH. Install build tools in Distrobox or nix/brew user-space."
		exit 1
	fi
done

CXX_BIN=""
for cand in clang++ g++; do
	if command -v "$cand" >/dev/null 2>&1; then
		CXX_BIN="$cand"
		break
	fi
done
if [ -z "$CXX_BIN" ]; then
	echo "ERROR: Neither clang++ nor g++ found on PATH."
	exit 1
fi

ODIN_BIN="${ODIN_BIN:-}"
if [ -z "$ODIN_BIN" ]; then
	if [ -x "$ENG_ROOT/tools/odin/odin" ]; then
		ODIN_BIN="$ENG_ROOT/tools/odin/odin"
	elif command -v odin >/dev/null 2>&1; then
		ODIN_BIN="$(command -v odin)"
	else
		echo "ERROR: Linux 'odin' binary not found in tools/odin/odin or PATH."
		exit 1
	fi
fi
export ODIN_ROOT="${ODIN_ROOT:-$ENG_ROOT/tools/odin}"
echo "Using Odin: $ODIN_BIN (ODIN_ROOT=$ODIN_ROOT)"
echo "Using C++ : $CXX_BIN"

# 2. Build odin-imgui static library (`imgui_linux_x64.a`) if missing
IMGUI_DIR="$ENG_ROOT/haati/packages/odin-imgui"
IMGUI_LIB="$IMGUI_DIR/imgui_linux_x64.a"
if [ -d "$IMGUI_DIR" ] && [ ! -f "$IMGUI_LIB" ]; then
	echo "=== Building Dear ImGui static library ($IMGUI_LIB) ==="
	if [ -f "$IMGUI_DIR/Makefile" ]; then
		make -C "$IMGUI_DIR" -j"$(nproc)"
	elif [ -f "$IMGUI_DIR/build.sh" ]; then
		(cd "$IMGUI_DIR" && bash build.sh)
	else
		echo "WARNING: No Makefile/build.sh found in $IMGUI_DIR; ensure imgui_linux_x64.a is built."
	fi
fi

# 3. Repair package links & build Odin vendor libs (stb, cgltf, box2d)
echo "=== Running mh setup (plugin links + vendor libs) ==="
"$ODIN_BIN" run tools/haati -- setup

# 4. Stage SDL3 / SDL3_mixer shared libraries next to `builds/` for $ORIGIN RPATH
mkdir -p "$ENG_ROOT/builds"
stage_so_from_dir() {
	local dir="$1"
	[ -d "$dir" ] || return 0
	for pat in "libSDL3.so*" "libSDL3_mixer.so*" "libgme.so*" "libogg.so*" "libopus*.so*" "libwavpack.so*" "libxmp.so*"; do
		for f in "$dir"/$pat; do
			[ -e "$f" ] || continue
			cp -a "$f" "$ENG_ROOT/builds/" 2>/dev/null || true
		done
	done
}
stage_so_from_dir "$ENG_ROOT/haati/lib/linux"
stage_so_from_dir "$ENG_ROOT/haati"
stage_so_from_dir "/usr/lib"
stage_so_from_dir "/usr/lib/x86_64-linux-gnu"
stage_so_from_dir "/usr/local/lib"

# 5. Build Overwatch + Haati Editor with -Wl,-rpath,$ORIGIN
echo "=== Building Haati_Overwatch & Haati Editor ==="
"$ODIN_BIN" run tools/haati -- build

echo ""
echo "=== SteamOS / Linux Build Complete ==="
echo "Launch Editor : ./builds/Haati"
echo "Multi-viewport: automatically disabled under Wayland/Gamescope for safe docking;"
echo "                export HAATI_FORCE_VIEWPORTS=1 under X11 Desktop Mode to opt in."
