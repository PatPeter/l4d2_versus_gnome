#!/usr/bin/env bash
# Compile l4d2_versus_gnome and push it to the L4D2 server.
# The steps are the standard ones in ~/Projects/README.md ("build.sh steps").
#
# Usage: ./build.sh [--no-push] [--no-reload]
#   --no-push       Only compile into addons/sourcemod/plugins/.
#   --no-reload     Push, but don't reload on the running server.
#
# After pushing, `sm plugins reload <plugin>` is sent to the server's screen
# session. Reload only works on a plugin the server has already loaded: a new
# one needs `sm plugins load <plugin>` or a map change first. This script never
# sends the load command; it tells you when it's needed.
#
# Override the server location with SERVER_SM=/path/to/addons/sourcemod and the
# screen session with SERVER_SCREEN=name (default: left4dead2).
set -euo pipefail

# --- 1. Settings ---
PLUGINS=("l4d2_versus_gnome")
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_SM="$PROJECT_DIR/addons/sourcemod"
SERVER_SM="${SERVER_SM:-$HOME/left4dead2/left4dead2/addons/sourcemod}"
SERVER_ROOT="$(cd "$SERVER_SM/../../.." && pwd)"
SERVER_SCREEN="${SERVER_SCREEN:-left4dead2}"

# --- 2. Options ---
PUSH=1
RELOAD=1
for arg in "$@"; do
	case "$arg" in
		--no-push) PUSH=0 ;;
		--no-reload) RELOAD=0 ;;
		-h|--help) sed -n '2,/^set /p' "$0" | sed -n 's/^# \{0,1\}//p'; exit 0 ;;
		*) echo "Unknown option: $arg" >&2; exit 1 ;;
	esac
done

# --- 3. Compiler ---
# Use the server's own compiler (matching its architecture) so the bytecode
# version always matches the installed SourceMod.
if file -L "$SERVER_ROOT/srcds_linux" 2>/dev/null | grep -q "64-bit"; then
	SPCOMP="$SERVER_SM/scripting/spcomp64"
else
	SPCOMP="$SERVER_SM/scripting/spcomp"
fi
[[ -x "$SPCOMP" ]] || { echo "Compiler not found: $SPCOMP" >&2; exit 1; }

# --- 4. Compile ---
mkdir -p "$PROJECT_SM/plugins"
INCLUDES=(-i"$SERVER_SM/scripting/include")
[[ -d "$PROJECT_SM/scripting/include" ]] && INCLUDES=(-i"$PROJECT_SM/scripting/include" "${INCLUDES[@]}")

echo "==> Compiling with $(basename "$SPCOMP")"
for P in "${PLUGINS[@]}"; do
	OUT="$PROJECT_SM/plugins/$P.smx"
	LOG="$("$SPCOMP" "$PROJECT_SM/scripting/$P.sp" "${INCLUDES[@]}" -o"$OUT" 2>&1)" \
		|| { echo "$LOG" >&2; echo "==> Compile of $P FAILED" >&2; exit 1; }
	echo "$LOG" | grep -iE "warning|error" || true
	echo "==> Built $OUT"
done

[[ "$PUSH" -eq 1 ]] || exit 0

# --- 5. Push ---
echo "==> Pushing to $SERVER_SM"
NEW=" "   # plugins the server didn't have before this push
for P in "${PLUGINS[@]}"; do
	[[ -e "$SERVER_SM/plugins/$P.smx" ]] || NEW+="$P "
	install -m 644 "$PROJECT_SM/plugins/$P.smx" "$SERVER_SM/plugins/$P.smx"
	echo "    plugins/$P.smx"
done

# --- 6. Reload ---
if [[ "$RELOAD" -eq 0 ]]; then
	echo "==> Done. Not reloaded (--no-reload)."
	exit 0
fi
if ! screen -ls 2>/dev/null | grep -qE "[0-9]+\.$SERVER_SCREEN[[:space:]]"; then
	echo "==> Pushed, but screen session '$SERVER_SCREEN' not found: reload the plugin(s) or change map yourself." >&2
	exit 1
fi

# `sm plugins reload` is the only command this script ever sends to the server.
echo "==> Reloading in screen session '$SERVER_SCREEN'"
for P in "${PLUGINS[@]}"; do
	if [[ "$NEW" == *" $P "* ]]; then
		echo "    $P is new on this server, so it can't be reloaded yet."
		echo "    Load it first: sm plugins load $P (or change map)."
		continue
	fi
	CMD="sm plugins reload $P"
	echo "    $CMD"
	screen -S "$SERVER_SCREEN" -p 0 -X stuff "$CMD"$'\r'
	sleep 2
	# Show the server's reply: the last [SM] line on screen after the command.
	SNAP="$(mktemp)"
	screen -S "$SERVER_SCREEN" -p 0 -X hardcopy "$SNAP" || true
	REPLY_LINE="$(awk -v cmd="$CMD" 'index($0, cmd) { r = "" } index($0, "[SM]") { r = $0 } END { print r }' "$SNAP")"
	rm -f "$SNAP"
	echo "    ${REPLY_LINE:-(no [SM] reply seen: check the server console)}"
	if [[ -z "$REPLY_LINE" || "$REPLY_LINE" == *"not loaded"* ]]; then
		echo "    If $P isn't loaded yet, reload can't work: run sm plugins load $P (or change map)."
	fi
done
echo "==> Done."
