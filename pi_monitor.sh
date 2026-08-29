#!/usr/bin/env bash

#Configuration
INTERVAL=2
LOG_FILE="$(dirname "$(readlink -f "$0")")/monitor.log"

#ANSI Color Codes
CLR_GREEN="\e[32m"
CLR_YELLOW="\e[33m"
CLR_RED="\e[31m"
CLR_RESET="\e[0m"

#Cleanup and restore terminal cursor on exit
cleanup() {
    tput cnorm 2>/dev/null || true
    echo -e "\n\nMonitoring stopped."
    exit 0
}
trap cleanup SIGINT SIGTERM

#Hide cursor
tput civis 2>/dev/null || true
clear

#Initialize CPU tick counters before starting the loop
read -r _ u n s i io irq sirq st _ < /proc/stat
PREV_TOTAL=$((u + n + s + i + io + irq + sirq + st))
PREV_IDLE=$((i + io))

#Running average CPU usage accumulators
CPU_SUM="0"
CPU_SAMPLES=0
CPU_AVG="0.0"

#Tracks whether the previous tick was already in an alert state
ALERT_ACTIVE=0

decode_throttled() {
    local hex="${1:-0x0}"
    local val
    val=$((hex)) 2>/dev/null || val=0

    if [ "$val" -eq 0 ]; then
        echo -e "  ${CLR_GREEN}[OK]${CLR_RESET} System healthy (No throttling or undervoltage detected)"
        return
    fi

    echo "  Current Status (Active Now):"
    local active=0
    if (( val & 0x1 )); then echo -e "    ${CLR_RED}[!] Under-voltage detected${CLR_RESET}"; active=1; fi
    if (( val & 0x2 )); then echo -e "    ${CLR_RED}[!] ARM frequency capped${CLR_RESET}"; active=1; fi
    if (( val & 0x4 )); then echo -e "    ${CLR_RED}[!] Currently throttled (Thermal)${CLR_RESET}"; active=1; fi
    if (( val & 0x8 )); then echo -e "    ${CLR_RED}[!] Soft temperature limit reached${CLR_RESET}"; active=1; fi
    [ "$active" -eq 0 ] && echo "    None"

    echo "  Historical Events (Occurred Since Boot):"
    local history=0
    if (( val & 0x10000 )); then echo -e "    ${CLR_YELLOW}[*] Under-voltage occurred${CLR_RESET}"; history=1; fi
    if (( val & 0x20000 )); then echo -e "    ${CLR_YELLOW}[*] Frequency capping occurred${CLR_RESET}"; history=1; fi
    if (( val & 0x40000 )); then echo -e "    ${CLR_YELLOW}[*] Thermal throttling occurred${CLR_RESET}"; history=1; fi
    if (( val & 0x80000 )); then echo -e "    ${CLR_YELLOW}[*] Soft temperature limit occurred${CLR_RESET}"; history=1; fi
    [ "$history" -eq 0 ] && echo "    None"
}

while true; do
    tput cup 0 0 2>/dev/null || printf "\033[H"
    TIMESTAMP=$(date +"%Y-%m-%d %H:%M:%S")

    #Temperature & Hardware Metrics
    if command -v vcgencmd &>/dev/null; then
        TEMP_RAW=$(vcgencmd measure_temp 2>/dev/null || echo "temp=0'C")
        TEMP_C=$(echo "$TEMP_RAW" | grep -o -E '[0-9.-]+' || echo "0.0")
        
        THROTTLED_RAW=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2)
        THROTTLED_RAW="${THROTTLED_RAW:-0x0}"
        
        CLOCK_HZ=$(vcgencmd measure_clock arm 2>/dev/null | cut -d= -f2)
        CLOCK_MHZ=$(( ${CLOCK_HZ:-0} / 1000000 ))
    else
        MILLI_C=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo 0)
        TEMP_C=$(awk -v m="$MILLI_C" 'BEGIN {printf "%.1f", m / 1000}')
        THROTTLED_RAW="0x0"
        CLOCK_MHZ="N/A"
    fi

    TEMP_F=$(awk -v c="${TEMP_C:-0}" 'BEGIN {printf "%.1f", (c * 9 / 5) + 32}')

    #Color selection based on temperature
    TEMP_INT=${TEMP_C%.*}
    TEMP_INT=${TEMP_INT:-0}
    if (( TEMP_INT >= 80 )); then
        TEMP_COLOR="$CLR_RED"
    elif (( TEMP_INT >= 60 )); then
        TEMP_COLOR="$CLR_YELLOW"
    else
        TEMP_COLOR="$CLR_GREEN"
    fi

    #CPU Usage Calculation
    read -r _ u n s i io irq sirq st _ < /proc/stat
    TOTAL=$((u + n + s + i + io + irq + sirq + st))
    IDLE=$((i + io))

    DIFF_TOTAL=$((TOTAL - PREV_TOTAL))
    DIFF_IDLE=$((IDLE - PREV_IDLE))

    if (( DIFF_TOTAL > 0 )); then
        CPU_USAGE=$(awk -v t="$DIFF_TOTAL" -v id="$DIFF_IDLE" 'BEGIN {
            u = ((t - id) / t) * 100
            if (u < 0) u = 0
            else if (u > 100) u = 100
            printf "%.1f", u
        }')
    else
        CPU_USAGE="0.0"
    fi

    PREV_TOTAL=$TOTAL
    PREV_IDLE=$IDLE

    #Update running average (skip the very first sample, which has no valid delta)
    if (( DIFF_TOTAL > 0 )); then
        CPU_SAMPLES=$((CPU_SAMPLES + 1))
        read -r CPU_SUM CPU_AVG < <(awk -v sum="$CPU_SUM" -v cur="$CPU_USAGE" -v n="$CPU_SAMPLES" 'BEGIN {
            s = sum + cur
            printf "%.4f %.1f", s, s / n
        }')
    fi

    #RAM Metrics
    read -r MEM_USED MEM_FREE MEM_AVAIL < <(free -m | awk '/^Mem:/ {print $3, $4, $7}')

    #Conditional Logging for throttle/voltage events or high temperature
    #Only writes on state transitions (OK->ALERT or ALERT->OK), not on every tick the condition holds
    THROTTLE_VAL=$((THROTTLED_RAW)) 2>/dev/null || THROTTLE_VAL=0
    if (( THROTTLE_VAL != 0 || TEMP_INT >= 80 )); then
        CURRENT_ALERT=1
    else
        CURRENT_ALERT=0
    fi

    if (( CURRENT_ALERT == 1 && ALERT_ACTIVE == 0 )); then
        echo "[$TIMESTAMP] ALERT START: Temp=${TEMP_C}°C, CPU=${CPU_USAGE}%, Throttle=${THROTTLED_RAW}, RAM_Avail=${MEM_AVAIL}MB" >> "$LOG_FILE"
        echo "Alert started at [$TIMESTAMP], logged to [$LOG_FILE]"
    elif (( CURRENT_ALERT == 0 && ALERT_ACTIVE == 1 )); then
        echo "[$TIMESTAMP] ALERT CLEARED: Temp=${TEMP_C}°C, CPU=${CPU_USAGE}%, Throttle=${THROTTLED_RAW}, RAM_Avail=${MEM_AVAIL}MB" >> "$LOG_FILE"
        echo "Alert cleared at [$TIMESTAMP], logged to [$LOG_FILE]"
    fi

    ALERT_ACTIVE=$CURRENT_ALERT

    #Dashboard render
    echo "=============================================="
    echo "  Raspberry Pi Status - $TIMESTAMP"
    echo "=============================================="
    printf "  CPU Temperature : ${TEMP_COLOR}%-6s°C (%s°F)${CLR_RESET}\n" "$TEMP_C" "$TEMP_F"
    printf "  CPU Usage       : %-6s%% (Avg: %s%% over %d samples)\n" "$CPU_USAGE" "$CPU_AVG" "$CPU_SAMPLES"
    printf "  RAM (MB)        : Used: %s | Free: %s | Avail: %s\n" "${MEM_USED:-0}" "${MEM_FREE:-0}" "${MEM_AVAIL:-0}"
    printf "  ARM Clock Speed : %-6s MHz\n" "$CLOCK_MHZ"
    printf "  Raw Throttle Hex: %-10s\n" "$THROTTLED_RAW"
    echo "----------------------------------------------"
    decode_throttled "$THROTTLED_RAW"
    echo "=============================================="
    echo "Press Ctrl+C to exit. Updating every ${INTERVAL}s..."
    
    tput ed 2>/dev/null || true

    sleep "$INTERVAL"
done
