#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Drive the running VM through its QMP socket (QEMU Machine Protocol, docs/interop/qmp-spec.rst in QEMU).
#
# Usage:
#   qmp.sh shot <file.png>            screenshot of the VM display
#   qmp.sh key <qcode>...             press keys together, e.g. `key meta_l q` (QEMU qcodes, qapi/ui.json QKeyCode)
#   qmp.sh type <text>                type ASCII text (US layout)
#   qmp.sh click <x> <y> [right]      click at display pixel x,y (display size from $SCREEN, default 1920x1080)
#   qmp.sh raw <json>                 send one QMP command, print the reply
#
# Needs socat. Socket: $VM_DIR/qmp.sock (default ~/vms/rootstock).

set -euo pipefail

VM_DIR=${VM_DIR:-$HOME/vms/rootstock}
SOCK=$VM_DIR/qmp.sock
SCREEN=${SCREEN:-1920x1080}

[[ -S $SOCK ]] || { echo "qmp.sh: no QMP socket at $SOCK (is the VM running?)" >&2; exit 1; }

# Sends one command after the capabilities handshake; prints the command's reply, fails on an "error" reply.
qmp() {
	local reply
	reply=$(printf '{"execute":"qmp_capabilities"}\n%s\n' "$1" | socat -t 5 - UNIX-CONNECT:"$SOCK" | grep -v '"QMP"' | sed -n 2p)
	if [[ $reply == *'"error"'* || -z $reply ]]; then
		echo "qmp.sh: command failed: $1 -> ${reply:-no reply}" >&2
		return 1
	fi
	printf '%s\n' "$reply"
}

# Maps one ASCII character to "qcode" or "shift qcode".
char_keys() {
	local c=$1
	case "$c" in
	[a-z0-9]) echo "$c" ;;
	[A-Z]) echo "shift ${c,,}" ;;
	' ') echo spc ;;
	'-') echo minus ;; '_') echo "shift minus" ;;
	'=') echo equal ;; '+') echo "shift equal" ;;
	'.') echo dot ;; '>') echo "shift dot" ;;
	',') echo comma ;; '<') echo "shift comma" ;;
	'/') echo slash ;; '?') echo "shift slash" ;;
	';') echo semicolon ;; ':') echo "shift semicolon" ;;
	"'") echo apostrophe ;; '"') echo "shift apostrophe" ;;
	'[') echo bracket_left ;; '{') echo "shift bracket_left" ;;
	']') echo bracket_right ;; '}') echo "shift bracket_right" ;;
	'\') echo backslash ;; '|') echo "shift backslash" ;;
	'`') echo grave_accent ;; '~') echo "shift grave_accent" ;;
	'!') echo "shift 1" ;; '@') echo "shift 2" ;; '#') echo "shift 3" ;; '$') echo "shift 4" ;;
	'%') echo "shift 5" ;; '^') echo "shift 6" ;; '&') echo "shift 7" ;; '*') echo "shift 8" ;;
	'(') echo "shift 9" ;; ')') echo "shift 0" ;;
	*) echo "qmp.sh: cannot type character '$c'" >&2; return 1 ;;
	esac
}

# Presses the keys in order, then releases them in reverse. Uses input-send-event, not send-key: send-key returns at
# once and replays the keys later with a hold time, so a following click (also input-send-event) overtook typed text.
send_keys() {
	# Press and release go in separate commands with a short hold in between: when both arrive between two polls of
	# the emulated USB keyboard, the guest can miss the key entirely (seen as dropped letters). send-key holds 100 ms.
	local down="" up="" k i
	for k in "$@"; do
		down+="${down:+,}{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"$k\"}}}"
	done
	for ((i = $#; i >= 1; i--)); do
		up+="${up:+,}{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"${!i}\"}}}"
	done
	qmp "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[$down]}}" >/dev/null
	sleep 0.03
	qmp "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[$up]}}" >/dev/null
	sleep 0.03
}

case "${1:-}" in
shot)
	[[ -n ${2:-} ]] || { echo "usage: qmp.sh shot <file.png>" >&2; exit 2; }
	out=$(realpath -m "$2")
	qmp "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$out\",\"format\":\"png\"}}" >/dev/null
	echo "$out"
	;;
key)
	shift
	(($#)) || { echo "usage: qmp.sh key <qcode>..." >&2; exit 2; }
	send_keys "$@"
	;;
type)
	text=${2:-}
	for ((i = 0; i < ${#text}; i++)); do
		# shellcheck disable=SC2046 # word splitting intended: "shift x" → two keys
		send_keys $(char_keys "${text:i:1}")
	done
	;;
click)
	[[ -n ${3:-} ]] || { echo "usage: qmp.sh click <x> <y> [right]" >&2; exit 2; }
	w=${SCREEN%x*} h=${SCREEN#*x}
	# usb-tablet absolute axes span 0..32767 (QEMU INPUT_EVENT_ABS_MAX).
	ax=$(($2 * 32767 / (w - 1))) ay=$(($3 * 32767 / (h - 1)))
	btn=${4:-left}
	qmp "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"abs\",\"data\":{\"axis\":\"x\",\"value\":$ax}},{\"type\":\"abs\",\"data\":{\"axis\":\"y\",\"value\":$ay}}]}}" >/dev/null
	qmp "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"down\":true,\"button\":\"$btn\"}}]}}" >/dev/null
	qmp "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"down\":false,\"button\":\"$btn\"}}]}}" >/dev/null
	;;
raw)
	qmp "${2:?usage: qmp.sh raw <json>}"
	;;
*)
	sed -n '4,13p' "$0" >&2
	exit 2
	;;
esac
