#!/usr/bin/env bash

BACKUP_DIR="${BACKUP_DIR:-./backups}"

backup_database() {
    check_permission "BACKUP" 2>/dev/null || check_permission "CREATE_TABLE" || return 1
    mkdir -p "$BACKUP_DIR"

    if [[ -z "$CURRENT_DB" || ! -d "$CURRENT_DB_PATH" ]]; then
        print_error "No active database selected."
        return 1
    fi

    local ts archive_name archive_path hash_val size_hr
    ts="$(date +%Y%m%d_%H%M%S)"
    archive_name="${CURRENT_DB}_${ts}.tar.gz"
    archive_path="${BACKUP_DIR}/${archive_name}"

    if tar -czf "$archive_path" -C "$(dirname "$CURRENT_DB_PATH")" "$(basename "$CURRENT_DB_PATH")" 2>/dev/null; then
        sha256sum "$archive_path" > "${archive_path}.sha256"
        hash_val=$(awk '{print $1}' "${archive_path}.sha256")
        size_hr=$(du -h "$archive_path" | awk '{print $1}')
        log_wal "ADMIN" "BACKUP_DB" "Created verified backup '$archive_name'"
        echo -e "${CYAN}------------------------------------------------------------${NC}"
        print_success "Backup Archive Created Successfully!"
        echo -e "  ${BOLD}Database :${NC} $CURRENT_DB"
        echo -e "  ${BOLD}Archive  :${NC} $archive_path ($size_hr)"
        echo -e "  ${BOLD}SHA-256  :${NC} $hash_val"
        echo -e "${CYAN}------------------------------------------------------------${NC}"
        return 0
    else
        print_error "Failed to create backup archive for '$CURRENT_DB'."
        return 1
    fi
}

list_backups() {
    mkdir -p "$BACKUP_DIR"
    mapfile -t archives < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name "${CURRENT_DB}_*.tar.gz" | sort)
    if [[ ${#archives[@]} -eq 0 ]]; then
        print_warning "No backups found for database '$CURRENT_DB' in '$BACKUP_DIR'."
        return 1
    fi

    echo -e "${BOLD}Available Backups for [$CURRENT_DB]:${NC}"
    local idx=1
    for arc in "${archives[@]}"; do
        local bn sz status="NO CHECKSUM"
        bn="$(basename "$arc")"
        sz=$(du -h "$arc" | awk '{print $1}')
        if [[ -f "${arc}.sha256" ]]; then
            if sha256sum -c "${arc}.sha256" >/dev/null 2>&1; then
                status="${GREEN}VERIFIED (SHA-256 OK)${NC}"
            else
                status="${RED}CORRUPTED (HASH MISMATCH)${NC}"
            fi
        fi
        echo -e "  ${CYAN}${idx}.${NC} $bn ($sz) - $status"
        ((idx++))
    done
    return 0
}

restore_database() {
    check_permission "RESTORE" 2>/dev/null || check_permission "DROP_TABLE" || return 1
    mkdir -p "$BACKUP_DIR"

    mapfile -t archives < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name "${CURRENT_DB}_*.tar.gz" | sort)
    if [[ ${#archives[@]} -eq 0 ]]; then
        print_warning "No backup archives available for '$CURRENT_DB'."
        return 1
    fi

    list_backups
    echo ""
    read -rp "Enter backup number to restore (or 'exit' to cancel): " sel
    sel="$(echo "$sel" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
    [[ "${sel,,}" == "exit" || -z "$sel" ]] && return 0

    if [[ ! "$sel" =~ ^[0-9]+$ ]] || (( sel < 1 || sel > ${#archives[@]} )); then
        print_error "Invalid selection."
        return 1
    fi

    local chosen="${archives[$((sel-1))]}"
    if [[ -f "${chosen}.sha256" ]]; then
        if ! sha256sum -c "${chosen}.sha256" >/dev/null 2>&1; then
            print_error "Integrity Check Failed! Backup archive is corrupted. Restore aborted."
            return 1
        fi
        print_info "SHA-256 Checksum verified intact."
    fi

    local parent_dir
    parent_dir="$(dirname "$CURRENT_DB_PATH")"
    mkdir -p "$parent_dir"
    rm -rf "$CURRENT_DB_PATH"

    if tar -xzf "$chosen" -C "$parent_dir" 2>/dev/null; then
        local tbl_count
        tbl_count=$(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | wc -l)
        log_wal "ADMIN" "RESTORE_DB" "Restored '$CURRENT_DB' from '$(basename "$chosen")'"
        echo -e "${CYAN}------------------------------------------------------------${NC}"
        print_success "Database '$CURRENT_DB' Restored Successfully!"
        echo -e "  ${BOLD}Source Archive :${NC} $(basename "$chosen")"
        echo -e "  ${BOLD}Tables Restored:${NC} $tbl_count table(s)"
        echo -e "${CYAN}------------------------------------------------------------${NC}"
        return 0
    else
        print_error "Extraction failed for '$(basename "$chosen")'."
        return 1
    fi
}

backup_menu() {
    while true; do
        print_header "DB: [$CURRENT_DB] > Backup & Recovery Center"
        echo -e "  ${CYAN}1.${NC} Create Full Backup (.tar.gz + SHA-256)"
        echo -e "  ${CYAN}2.${NC} List & Verify Existing Backups"
        echo -e "  ${CYAN}3.${NC} Restore Database from Backup"
        echo -e "  ${RED}4.${NC} Back to Database Menu"
        echo -e "${CYAN}----------------------------------------------------${NC}"
        read -rp "Choose an option [1-4]: " bchoice

        case "$bchoice" in
            1)
                backup_database
                pause_screen
                ;;
            2)
                list_backups
                pause_screen
                ;;
            3)
                restore_database
                pause_screen
                ;;
            4)
                return 0
                ;;
            *)
                print_error "Invalid option. Enter 1 to 4."
                pause_screen
                ;;
        esac
    done
}
