#!/usr/bin/env sh
# =============================================================================
# Haati Engine — Native macOS & SteamOS / Linux CLI & Bootstrapper
# =============================================================================
# Usage:
#   ./haati.sh setup              # One-time setup (links, stb/cgltf/box2d, Dear ImGui .a)
#   ./haati.sh bootstrap-odin     # Optional: download portable Odin into tools/odin/ (zero sudo; ideal for SteamOS!)
#   ./haati.sh run                # Build & launch Haati Editor
#   ./haati.sh test               # Run headless test suite
#   ./haati.sh package            # Build shipping game (.app on macOS, .sh + .desktop on SteamOS/Linux)

set -eu

export HAATI_CALLER_CWD="$(pwd)"
REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
cd "$REPO_ROOT"

ODIN_RELEASE_TAG="${HAATI_ODIN_TAG:-dev-2026-04}"

download_portable_odin() {
	OS_NAME="$(uname -s)"
	ARCH_NAME="$(uname -m)"
	case "$OS_NAME" in
		Darwin)
			case "$ARCH_NAME" in
				arm64|aarch64) ASSET="odin-macos-arm64-$ODIN_RELEASE_TAG.tar.gz" ;;
				*)             ASSET="odin-macos-amd64-$ODIN_RELEASE_TAG.tar.gz" ;;
			esac
			;;
		Linux)
			case "$ARCH_NAME" in
				arm64|aarch64) ASSET="odin-linux-arm64-$ODIN_RELEASE_TAG.tar.gz" ;;
				*)             ASSET="odin-linux-amd64-$ODIN_RELEASE_TAG.tar.gz" ;;
			esac
			;;
		*)
			echo "haati.sh: unsupported OS '$OS_NAME' for portable Odin bootstrap" >&2
			exit 1
			;;
	esac

	URL="https://github.com/odin-lang/Odin/releases/download/$ODIN_RELEASE_TAG/$ASSET"
	echo "haati.sh: downloading portable Odin ($ASSET) into tools/odin/..."
	rm -rf "$REPO_ROOT/tools/odin_tmp"
	mkdir -p "$REPO_ROOT/tools/odin_tmp/extract"
	curl -fL "$URL" -o "$REPO_ROOT/tools/odin_tmp/odin.tar.gz"
	tar -xzf "$REPO_ROOT/tools/odin_tmp/odin.tar.gz" -C "$REPO_ROOT/tools/odin_tmp/extract"
	EXTRACTED="$(find "$REPO_ROOT/tools/odin_tmp/extract" -mindepth 1 -maxdepth 2 -name odin -type f | head -n 1)"
	if [ -z "$EXTRACTED" ]; then
		echo "haati.sh: failed to locate extracted odin binary" >&2
		rm -rf "$REPO_ROOT/tools/odin_tmp"
		exit 1
	fi
	STAGE_DIR="$(dirname "$EXTRACTED")"
	chmod +x "$STAGE_DIR/odin"
	rm -rf "$REPO_ROOT/tools/odin.prev"
	if [ -d "$REPO_ROOT/tools/odin" ]; then
		mv "$REPO_ROOT/tools/odin" "$REPO_ROOT/tools/odin.prev"
	fi
	if ! mv "$STAGE_DIR" "$REPO_ROOT/tools/odin"; then
		if [ -d "$REPO_ROOT/tools/odin.prev" ]; then
			mv "$REPO_ROOT/tools/odin.prev" "$REPO_ROOT/tools/odin"
		fi
		rm -rf "$REPO_ROOT/tools/odin_tmp"
		echo "haati.sh: failed to move staged Odin into tools/odin" >&2
		exit 1
	fi
	rm -rf "$REPO_ROOT/tools/odin.prev" "$REPO_ROOT/tools/odin_tmp"
	echo "haati.sh: installed portable Odin at $REPO_ROOT/tools/odin/odin"
}

if [ "${1:-}" = "bootstrap-odin" ]; then
	download_portable_odin
	exit 0
fi

ODIN_BIN=""
if [ -x "$REPO_ROOT/tools/odin/odin" ]; then
	export ODIN_ROOT="$REPO_ROOT/tools/odin"
	ODIN_BIN="$REPO_ROOT/tools/odin/odin"
elif [ -n "${ODIN_ROOT:-}" ] && [ -x "${ODIN_ROOT}/odin" ]; then
	ODIN_BIN="${ODIN_ROOT}/odin"
elif command -v odin >/dev/null 2>&1; then
	ODIN_BIN="$(command -v odin)"
else
	echo "haati.sh: Odin compiler not found in tools/odin/ or PATH." >&2
	echo "  -> On SteamOS / Linux / macOS (zero sudo): ./haati.sh bootstrap-odin" >&2
	echo "  -> Or via Homebrew (macOS):                brew install odin sdl3 sdl3_mixer" >&2
	exit 1
fi

if [ "$#" -eq 0 ]; then
	set -- help
fi

exec "$ODIN_BIN" run tools/haati -- "$@"
