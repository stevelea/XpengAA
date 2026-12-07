#!/bin/bash -eu
#
# xpeng-wifi-home.sh - switch back to the home Wi-Fi as soon as it is visible.
#
# NetworkManager's autoconnect-priority only chooses between profiles when the
# device is (re)connecting. It does NOT preempt an active connection, so a board
# that drove home on the phone's hotspot stays there even when the home AP is
# sitting at -40 dBm. The archiver then sees network=wifi instead of home and the
# normal lane skips its NAS sync, so something has to nudge it. This is the
# nudge; a 2-minute systemd timer runs it.
#
# It reads NetworkManager's scan cache instead of forcing a scan: the radio is
# shared with the BLE OBD link, and NM refreshes the list on its own.
#
# The home network comes from XPENG_HOME_SSID in the same root-only config the
# other XPENG scripts read. Comma-separated list allowed. There is no built-in
# SSID on purpose - this repository does not carry the operator's network names.
#
# Environment: XPENG_CONF (config file), XPENG_HOME_SSID (required),
#              XPENG_HOME_PROFILE (defaults to the SSID),
#              XPENG_HOME_MIN_SIGNAL (40) - below that the AP is in range but not
#              worth a switch back (edge of the driveway).

CONF_FILE="${XPENG_CONF:-/root/teslausb_setup_variables.conf}"
# shellcheck disable=SC1090  # the config location is a runtime choice
if [ -r "$CONF_FILE" ]; then . "$CONF_FILE"; fi

HOME_SSIDS="${XPENG_HOME_SSID:-}"
MIN_SIGNAL="${XPENG_HOME_MIN_SIGNAL:-40}"

function log () {
  echo "xpeng-wifi-home: $*" >&2
}

if [ -z "$HOME_SSIDS" ]; then
  log "XPENG_HOME_SSID is not set in $CONF_FILE - nothing to switch to"
  exit 1
fi

current=$(nmcli -t -f ACTIVE,SSID device wifi 2>/dev/null | awk -F: '$1=="yes" { print $2; exit }' || true)

for ssid in ${HOME_SSIDS//,/ }; do
  if [ "$current" = "$ssid" ]; then
    exit 0
  fi
done

for ssid in ${HOME_SSIDS//,/ }; do
  signal=$(nmcli -t -f SSID,SIGNAL device wifi list 2>/dev/null \
             | awk -F: -v ssid="$ssid" '$1==ssid { print $2; exit }' || true)
  [ -n "$signal" ] || continue
  if [ "$signal" -lt "$MIN_SIGNAL" ]; then
    # Visible but not worth it (edge of the driveway). One line, not every tick.
    log "on '${current:-nothing}', $ssid only ${signal}% (< ${MIN_SIGNAL}%) - staying"
    exit 0
  fi
  profile="${XPENG_HOME_PROFILE:-$ssid}"
  log "on '${current:-nothing}', $ssid visible at ${signal}% - switching to $profile"
  if ! nmcli connection up "$profile" > /dev/null 2>&1; then
    log "switch to $profile failed; leaving the current link alone"
    exit 1
  fi
  log "switched to $profile"
  exit 0
done

# Away from home: this runs every two minutes, so stay silent.
exit 0
