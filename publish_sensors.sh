#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        -b|--broker)
            MQTT_BROKER="$2"
            shift 2
            ;;
        -p|--port)
            MQTT_PORT="$2"
            shift 2
            ;;
        -u|--user)
            MQTT_USER="$2"
            shift 2
            ;;
        -P|--password)
            MQTT_PASSWORD="$2"
            shift 2
            ;;
        -t|--topic)
            MQTT_DISCOVERY_BASE_TOPIC="$2"
            shift 2
            ;;
        -c|--cache-dir)
            CACHE_DIR="$2"
            shift 2
            ;;
        -h|--help)
            grep '^# ' "$0" | sed -e 's/^# //' -e 's/^#//'
            exit 0
            ;;
        *)
            echo "Error: Unknown option $1" >&2
            echo "Use -h or --help for usage information" >&2
            exit 1
            ;;
    esac
done

# Readonly configuration (can be overridden by CLI args above)
readonly MQTT_BROKER MQTT_PORT MQTT_USER MQTT_PASSWORD MQTT_DISCOVERY_BASE_TOPIC CACHE_DIR HOSTNAME


# TODO: look for other attributes to process and include them here including proper handling per device, run smartctl once to safe on time!
# TODO: include drive name and slot? if possible. ID is written on drive so would be a good way to order them to location in case
#TODO: if value is missing send retained unavailable to ensure reporting at HA side
# Process each device
for device in $devices; do
    topic_suffix="disk_temp/$device"

    # Get the raw temperature value from attribute 190 or 194
    temp=$(smartctl -A "$device" 2>/dev/null | awk '/^190/ {print $10; exit} /^194/ {print $10}')

    if [[ -n "$temp" ]]; then
        publish_mqtt "$topic_suffix" "$temp"
    else
        publish_mqtt "$topic_suffix" "unavailable" "true"
    fi
done