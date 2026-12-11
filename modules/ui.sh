#!/usr/bin/env bash

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
BOLD='\033[1m'
NC='\033[0m'

CURRENT_SUBTITLE=""

print_header() {
    local subtitle="${1:-$CURRENT_SUBTITLE}"
    CURRENT_SUBTITLE="$subtitle"
    clear
    echo -e "${CYAN}${BOLD}====================================================${NC}"
    echo -e "${CYAN}${BOLD}       BASH SHELL SCRIPT RDBMS ENGINE (v3.0)        ${NC}"
    echo -e "${CYAN}${BOLD}====================================================${NC}"
    if [[ -n "$subtitle" ]]; then
        local identity_badge=""
        if [[ -n "$ACTIVE_USER" ]]; then
            if [[ "$ACTIVE_ROLE" == "ADMIN" ]]; then
                identity_badge="${YELLOW}${BOLD}[${ACTIVE_USER} | ADMIN]${NC}"
            else
                identity_badge="${BLUE}${BOLD}[${ACTIVE_USER} | USER]${NC}"
            fi
        else
            identity_badge="${RED}[LOCKED]${NC}"
        fi
        echo -e "${YELLOW} >> ${subtitle}${NC}  ${identity_badge}"
        echo -e "${CYAN}----------------------------------------------------${NC}"
    fi
}

print_success() { echo -e "${GREEN}[✔] $1${NC}"; }
print_error()   { echo -e "${RED}[✘] $1${NC}" >&2; }
print_warning() { echo -e "${YELLOW}[!] $1${NC}"; }
print_info()    { echo -e "${BLUE}[i] $1${NC}"; }

pause_screen() {
    echo ""
    read -rp "Press [Enter] to continue..."
}

log_wal() {
    local category="$1"
    local operation="$2"
    local details="$3"
    [[ -z "$CURRENT_DB_PATH" || ! -d "$CURRENT_DB_PATH" ]] && return 0
    local wal_file="$CURRENT_DB_PATH/audit.wal"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    local actor="${ACTIVE_USER:-system}(${ACTIVE_ROLE:-SYS})"
    echo "${ts}|${actor}|${category}|${operation}|${details}" >> "$wal_file"
}

require_sudo() {
    local target_name="$1"
    local clean_target
    clean_target="$(echo "$target_name" | grep -oE "'[^']+'" | tr -d "'")"
    [[ -z "$clean_target" ]] && return 0

    echo -e "\n${YELLOW}${BOLD}[SAFETY GUARD] Destructive Action: ${target_name}${NC}"
    read -rp "Type '${clean_target}' to confirm (or press Enter to cancel): " typed_confirm
    if [[ "$typed_confirm" == "$clean_target" ]]; then
        return 0
    else
        print_info "Confirmation did not match. Action aborted safely."
        return 1
    fi
}
