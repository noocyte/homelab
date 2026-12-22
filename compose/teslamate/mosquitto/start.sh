#!/bin/sh
# Builds the Mosquitto password file from the MQTT_PASS_* environment
# variables, then starts the broker. /run/mosquitto is a tmpfs, so neither
# passwords nor hashes are written to disk.
set -eu
umask 077
f=/run/mosquitto/passwd

cat > "$f" <<EOF
teslamate:${MQTT_PASS_TESLAMATE:?}
abrp:${MQTT_PASS_ABRP:?}
saic2pg:${MQTT_PASS_SAIC2PG:?}
saic-gateway:${MQTT_PASS_SAIC_GATEWAY:?}
homeassistant:${MQTT_PASS_HOMEASSISTANT:?}
EOF
mosquitto_passwd -U "$f"
chown -R mosquitto:mosquitto /run/mosquitto

unset MQTT_PASS_TESLAMATE MQTT_PASS_ABRP MQTT_PASS_SAIC2PG MQTT_PASS_SAIC_GATEWAY MQTT_PASS_HOMEASSISTANT
exec mosquitto -c /mosquitto/config/mosquitto.conf
