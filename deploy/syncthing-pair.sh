#!/bin/sh
# Pair the emacs-mcp user's Syncthing with one other Syncthing device, once.
#
#   sudo sh deploy/syncthing-pair.sh DEVICE_ID [NAME] [ADDRESS]
#
# DEVICE_ID is the device that shares your Org and Roam folders. The simplest
# is your own Syncthing on this machine (Actions > Show ID in its GUI, or
# `syncthing device-id` as swilley); then ADDRESS defaults to its local port,
# so nothing has to go through the network. For another machine, pass its
# address (tcp://HOST:22000) or "dynamic".
#
# The script:
#   - sets a random password on this instance's GUI (127.0.0.1:8385) and prints it
#   - keeps the GUI address in its config at 127.0.0.1:8385, where emcp looks
#   - adds the device, auto-accepting the folders it shares
#   - files those folders under ~/Documents (so a folder labelled "Org" lands
#     in /var/lib/emacs-mcp/Documents/Org, where Momomacs expects it)
# Then, in the other device's Syncthing, add this device (the ID printed at
# the end) and share the Org and Roam folders with it.
set -eu

DEVICE_ID=${1:?usage: syncthing-pair.sh DEVICE_ID [NAME] [ADDRESS]}
NAME=${2:-swilley}
ADDRESS=${3:-tcp://127.0.0.1:22000}
HOME_DIR=/var/lib/emacs-mcp
GUI=127.0.0.1:8385

PID=$(pgrep -u emacs-mcp -x syncthing | head -n1 || true)
[ -n "$PID" ] || { echo "syncthing-emacs-mcp isn't running (sudo herd start syncthing-emacs-mcp)" >&2; exit 1; }
BIN=$(readlink -f "/proc/$PID/exe")

CONFIG=""
for c in "$HOME_DIR/.local/state/syncthing/config.xml" "$HOME_DIR/.config/syncthing/config.xml"; do
  [ -f "$c" ] && CONFIG=$c && break
done
[ -n "$CONFIG" ] || { echo "no Syncthing config under $HOME_DIR" >&2; exit 1; }
KEY=$(sed -n 's#.*<apikey>\([^<]*\)</apikey>.*#\1#p' "$CONFIG" | head -n1)

st() { sudo -u emacs-mcp env HOME="$HOME_DIR" "$BIN" cli --gui-address="$GUI" --gui-apikey="$KEY" "$@"; }

PASSWORD=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
st config gui raw-address set "$GUI"
st config gui user set emacs-mcp
st config gui password set "$PASSWORD"
st config defaults folder path set "~/Documents"
st config devices add --device-id "$DEVICE_ID" --name "$NAME" --addresses "$ADDRESS" --auto-accept-folders

MY_ID=$(st show system | sed -n 's/.*"myID": *"\([^"]*\)".*/\1/p')
cat <<EOF

Paired with $NAME ($DEVICE_ID).

This device:   $MY_ID
GUI:           http://$GUI  (user emacs-mcp, password $PASSWORD)
               from your laptop: ssh -L 8385:$GUI willey-server

Next, in $NAME's Syncthing: Add Remote Device -> $MY_ID, then share the
Org and Roam folders with it. They appear here under $HOME_DIR/Documents.
EOF
