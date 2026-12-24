#!/usr/bin/env bash
# Compile l4d2_versus_gnome and push it to the L4D2 server.
# The steps are the standard ones in ~/Projects/README.md ("build.sh steps").
#
# Usage: ./build.sh [--no-push] [--no-reload]
#   --no-push       Only compile into addons/sourcemod/plugins/.
#   --no-reload     Push, but don't reload on the running server.
#
# After pushing, `sm plugins reload <plugin>` is sent to each server's screen
# session. Reload only works on a plugin the server has already loaded: a new
# one needs `sm plugins load <plugin>` or a map change first. This script never
# sends the load command; it tells you when it's needed.
#
# Only ever pushed to the left4dead2 server, because of the l4d2_ prefix.
#
# Override the servers with SERVER_SM=/path/to/addons/sourcemod (push to that one
# server only) and SERVER_SCREEN=name (its screen session, with SERVER_SM).
set -euo pipefail

# --- 1. Settings ---
PLUGINS=("l4d2_versus_gnome")
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_SM="$PROJECT_DIR/addons/sourcemod"
L4D2_SM="$HOME/left4dead2/left4dead2/addons/sourcemod"
L4D_SM="$HOME/left4dead/left4dead/addons/sourcemod"
if [[ -n "${SERVER_SCREEN:-}" && -z "${SERVER_SM:-}" ]]; then
	echo "SERVER_SCREEN only works together with SERVER_SM." >&2
	exit 1
fi

# --- 2. Target servers ---
# l4d2_ prefix: L4D2 server only, ever. l4d_ or no game prefix: L4D2 and L4D.
# The rule looks at the project folder and at every plugin in it.
L4D2_ONLY=0
for N in "$(basename "$PROJECT_DIR")" "${PLUGINS[@]}"; do
	if [[ "$N" == l4d2_* ]]; then L4D2_ONLY=1; fi
done

if [[ -n "${SERVER_SM:-}" ]]; then
	TARGETS=("$SERVER_SM")
elif [[ "$L4D2_ONLY" -eq 1 ]]; then
	TARGETS=("$L4D2_SM")
else
	TARGETS=("$L4D2_SM" "$L4D_SM")
fi

# A server's game folder (left4dead2 or left4dead). Its screen session has the same name.
game_of() { basename "$(realpath -m "$1/../..")"; }

if [[ "$L4D2_ONLY" -eq 1 ]]; then
	for SM in "${TARGETS[@]}"; do
		if [[ "$(game_of "$SM")" != "left4dead2" ]]; then
			echo "Refusing: l4d2_ plugins only go to the left4dead2 server, not $SM" >&2
			exit 1
		fi
	done
fi

# --- 3. Options ---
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

# --- 4. Compiler ---
# Always use the L4D2 server's compiler and includes: both servers run the same
# SourceMod version, and only L4D2 has every include (e.g. left4dhooks). Without
# an L4D2 server on this machine, use the one in SERVER_SM.
COMPILER_SM="$L4D2_SM"
if [[ ! -d "$COMPILER_SM" ]]; then COMPILER_SM="${SERVER_SM:-$L4D2_SM}"; fi
if file -L "$COMPILER_SM/../../../srcds_linux" 2>/dev/null | grep -q "64-bit"; then
	SPCOMP="$COMPILER_SM/scripting/spcomp64"
else
	SPCOMP="$COMPILER_SM/scripting/spcomp"
fi
[[ -x "$SPCOMP" ]] || { echo "Compiler not found: $SPCOMP" >&2; exit 1; }

# --- 5. Compile ---
mkdir -p "$PROJECT_SM/plugins"
INCLUDES=(-i"$COMPILER_SM/scripting/include")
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

# --- 6. Push ---
for SM in "${TARGETS[@]}"; do
	[[ -d "$SM/plugins" ]] || { echo "Server not found, nothing pushed: $SM" >&2; exit 1; }
done
NEW=" "   # server:plugin pairs that weren't on the server before this push
for SM in "${TARGETS[@]}"; do
	echo "==> Pushing to $SM"
	for P in "${PLUGINS[@]}"; do
		[[ -e "$SM/plugins/$P.smx" ]] || NEW+="$SM:$P "
		install -m 644 "$PROJECT_SM/plugins/$P.smx" "$SM/plugins/$P.smx"
		echo "    plugins/$P.smx"
	done
done

# --- 7. Reload ---
if [[ "$RELOAD" -eq 0 ]]; then
	echo "==> Done. Not reloaded (--no-reload)."
	exit 0
fi

# `sm plugins reload` is the only command this script ever sends to a server.
FAILED=0
for SM in "${TARGETS[@]}"; do
	SCREEN_NAME="$(game_of "$SM")"
	if [[ -n "${SERVER_SM:-}" ]]; then SCREEN_NAME="${SERVER_SCREEN:-$SCREEN_NAME}"; fi
	if ! screen -ls 2>/dev/null | grep -qE "[0-9]+\.$SCREEN_NAME[[:space:]]"; then
		echo "==> Pushed, but screen session '$SCREEN_NAME' not found: reload the plugin(s) or change map yourself." >&2
		FAILED=1
		continue
	fi
	echo "==> Reloading in screen session '$SCREEN_NAME'"
	for P in "${PLUGINS[@]}"; do
		if [[ "$NEW" == *" $SM:$P "* ]]; then
			echo "    $P is new on this server, so it can't be reloaded yet."
			echo "    Load it first: sm plugins load $P (or change map)."
			continue
		fi
		CMD="sm plugins reload $P"
		echo "    $CMD"
		screen -S "$SCREEN_NAME" -p 0 -X stuff "$CMD"$'\r'
		sleep 2
		# Show the server's reply: the last matching line on screen after the command.
		SNAP="$(mktemp)"
		screen -S "$SCREEN_NAME" -p 0 -X hardcopy "$SNAP" || true
		REPLY_LINE="$(awk -v cmd="$CMD" 'index($0, cmd) { r = "" } index($0, "[SM]") || index($0, "Unknown command \"sm\"") { r = $0 } END { print r }' "$SNAP")"
		rm -f "$SNAP"
		echo "    ${REPLY_LINE:-(no [SM] reply seen: check the server console)}"
		if [[ "$REPLY_LINE" == *"Unknown command"* ]]; then
			echo "    SourceMod isn't running on this server, so no plugin can load." >&2
			FAILED=1
		elif [[ -z "$REPLY_LINE" || "$REPLY_LINE" == *"not loaded"* ]]; then
			echo "    If $P isn't loaded yet, reload can't work: run sm plugins load $P (or change map)."
		fi
	done
done
if [[ "$FAILED" -ne 0 ]]; then
	echo "==> Pushed, but not every server could reload (see above)." >&2
	exit 1
fi
echo "==> Done."
