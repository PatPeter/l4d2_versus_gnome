#!/usr/bin/env bash
# Compile l4d2_versus_gnome and push it to the L4D2 server.
#
# Usage: ./build.sh [--no-push] [--no-reload]
#   --no-push       Only compile into addons/sourcemod/plugins/.
#   --no-reload     Push, but don't reload the plugin on the running server.
#
# Override the server location with SERVER_SM=/path/to/addons/sourcemod and the
# server's screen session name with SERVER_SCREEN=name (default: left4dead2).
set -euo pipefail

PLUGIN="l4d2_versus_gnome"
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_SM="$PROJECT_DIR/addons/sourcemod"
SERVER_SM="${SERVER_SM:-$HOME/left4dead2/left4dead2/addons/sourcemod}"
SERVER_ROOT="$(cd "$SERVER_SM/../../.." && pwd)"
SERVER_SCREEN="${SERVER_SCREEN:-left4dead2}"

PUSH=1
RELOAD=1
for arg in "$@"; do
	case "$arg" in
		--no-push) PUSH=0 ;;
		--no-reload) RELOAD=0 ;;
		-h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "Unknown option: $arg" >&2; exit 1 ;;
	esac
done

# Use the server's own compiler (matching its architecture) so the bytecode
# version always matches the installed SourceMod.
if file -L "$SERVER_ROOT/srcds_linux" 2>/dev/null | grep -q "64-bit"; then
	SPCOMP="$SERVER_SM/scripting/spcomp64"
else
	SPCOMP="$SERVER_SM/scripting/spcomp"
fi
[[ -x "$SPCOMP" ]] || { echo "Compiler not found: $SPCOMP" >&2; exit 1; }

# --- Compile ---
mkdir -p "$PROJECT_SM/plugins"
OUT="$PROJECT_SM/plugins/$PLUGIN.smx"
INCLUDES=(-i"$SERVER_SM/scripting/include")
[[ -d "$PROJECT_SM/scripting/include" ]] && INCLUDES=(-i"$PROJECT_SM/scripting/include" "${INCLUDES[@]}")

echo "==> Compiling with $(basename "$SPCOMP")"
LOG="$("$SPCOMP" "$PROJECT_SM/scripting/$PLUGIN.sp" "${INCLUDES[@]}" -o"$OUT" 2>&1)" \
	|| { echo "$LOG" >&2; echo "==> Compile FAILED" >&2; exit 1; }
echo "$LOG" | grep -iE "warning|error" || true
echo "==> Built $OUT"

[[ "$PUSH" -eq 1 ]] || exit 0

# --- Push ---
echo "==> Pushing to $SERVER_SM"
install -m 644 "$OUT" "$SERVER_SM/plugins/$PLUGIN.smx"
echo "    plugins/$PLUGIN.smx"

# --- Reload ---
RELOAD_CMD="sm plugins reload $PLUGIN"
if [[ "$RELOAD" -eq 1 ]] && screen -ls 2>/dev/null | grep -qE "[0-9]+\.$SERVER_SCREEN[[:space:]]"; then
	echo "==> Reloading in screen session '$SERVER_SCREEN'"
	screen -S "$SERVER_SCREEN" -p 0 -X stuff "$RELOAD_CMD"$'\r'
	sleep 2
	SNAP="$(mktemp)"
	screen -S "$SERVER_SCREEN" -p 0 -X hardcopy "$SNAP"
	RESULT="$(grep -F "[SM]" "$SNAP" | tail -n 1 || true)"
	rm -f "$SNAP"
	echo "    ${RESULT:-(no [SM] reply seen -- check the server console)}"
	echo "==> Done."
else
	[[ "$RELOAD" -eq 1 ]] && echo "==> No screen session '$SERVER_SCREEN' found; not reloading."
	echo "==> Done. On the server: $RELOAD_CMD (or change map)."
fi
