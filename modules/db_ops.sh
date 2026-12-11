#!/usr/bin/env bash

_find_case_hint() {
    local target="$1"
    local search_dir="$2"
    local mode="$3"

    if [[ "$mode" == "dir" ]]; then
        for d in "$search_dir"/*; do
            [[ -d "$d" ]] || continue
            local bn
            bn="$(basename "$d")"
            if [[ "${bn,,}" == "${target,,}" && "$bn" != "$target" ]]; then
                echo "$bn"
                return
            fi
        done
    else
        for f in "$search_dir"/*.meta; do
            [[ -f "$f" ]] || continue
            local bn
            bn="$(basename "$f" .meta)"
            if [[ "${bn,,}" == "${target,,}" && "$bn" != "$target" ]]; then
                echo "$bn"
                return
            fi
        done
    fi
}

create_database() {
    print_header "Create Database"
    while true; do
        read -rp "Enter new database name (or 'exit' to cancel): " db_name
        db_name="$(echo "$db_name" | xargs)"
        [[ "${db_name,,}" == "exit" ]] && return

        if ! is_valid_name "$db_name"; then
            continue
        fi

        local target_path="$DB_ROOT/$db_name"
        if [[ -d "$target_path" ]]; then
            print_error "Database '$db_name' already exists!"
            continue
        fi

        local hint
        hint="$(_find_case_hint "$db_name" "$DB_ROOT" "dir")"
        if [[ -n "$hint" ]]; then
            print_warning "A database named '$hint' already exists (case-conflict). Choose a distinct name."
            continue
        fi

        mkdir -p "$target_path"
        print_success "Database '$db_name' created successfully."
        pause_screen
        return
    done
}

list_databases() {
    print_header "List Databases"

    mapfile -t dbs < <(find "$DB_ROOT" -mindepth 1 -maxdepth 1 -type d -printf "%f\n" | sort)

    if [[ ${#dbs[@]} -eq 0 ]]; then
        print_warning "No databases found."
    else
        echo -e "${BOLD}Available Databases (${#dbs[@]}):${NC}"
        echo "----------------------------------------------------"
        local i=1
        for db in "${dbs[@]}"; do
            local tbl_count
            tbl_count=$(find "$DB_ROOT/$db" -maxdepth 1 -type f -name "*.meta" | wc -l)
            printf "  ${CYAN}%2d.${NC} %-25s ${BLUE}(%d table(s))${NC}\n" "$i" "$db" "$tbl_count"
            ((i++))
        done
        echo "----------------------------------------------------"
    fi
    pause_screen
}

connect_to_database() {
    print_header "Connect To Database"

    mapfile -t dbs < <(find "$DB_ROOT" -mindepth 1 -maxdepth 1 -type d -printf "%f\n" | sort)
    if [[ ${#dbs[@]} -eq 0 ]]; then
        print_warning "No databases available to connect. Create one first."
        pause_screen
        return
    fi

    echo -e "${BOLD}Available Databases:${NC}"
    for db in "${dbs[@]}"; do
        echo -e "  - ${CYAN}$db${NC}"
    done
    echo ""

    while true; do
        read -rp "Enter database name to connect (or 'exit' to cancel): " db_name
        db_name="$(echo "$db_name" | xargs)"
        [[ "${db_name,,}" == "exit" ]] && return

        if [[ -z "$db_name" ]]; then
            print_error "Database name cannot be empty."
            continue
        fi

        local exact_match=0
        for db in "${dbs[@]}"; do
            if [[ "$db" == "$db_name" ]]; then
                exact_match=1
                break
            fi
        done

        if [[ $exact_match -eq 0 ]]; then
            local hint
            hint="$(_find_case_hint "$db_name" "$DB_ROOT" "dir")"
            if [[ -n "$hint" ]]; then
                print_error "Database '$db_name' does not exist (Case-Sensitive)! Did you mean '$hint'?"
            else
                print_error "Database '$db_name' does not exist!"
            fi
            continue
        fi

        CURRENT_DB="$db_name"
        CURRENT_DB_PATH="$DB_ROOT/$db_name"
        log_wal "SECURITY" "CONNECT_DB" "Connected to database '$CURRENT_DB'"
        print_success "Connected to database '$CURRENT_DB'."
        sleep 0.7
        database_menu
        return
    done
}

drop_database() {
    print_header "Drop Database"

    mapfile -t dbs < <(find "$DB_ROOT" -mindepth 1 -maxdepth 1 -type d -printf "%f\n" | sort)
    if [[ ${#dbs[@]} -eq 0 ]]; then
        print_warning "No databases available to drop."
        pause_screen
        return
    fi

    echo -e "${BOLD}Available Databases:${NC}"
    for db in "${dbs[@]}"; do
        echo -e "  - ${CYAN}$db${NC}"
    done
    echo ""

    while true; do
        read -rp "Enter database name to drop (or 'exit' to cancel): " db_name
        db_name="$(echo "$db_name" | xargs)"
        [[ "${db_name,,}" == "exit" ]] && return

        local exact_match=0
        for db in "${dbs[@]}"; do
            [[ "$db" == "$db_name" ]] && exact_match=1 && break
        done

        if [[ $exact_match -eq 0 ]]; then
            local hint
            hint="$(_find_case_hint "$db_name" "$DB_ROOT" "dir")"
            if [[ -n "$hint" ]]; then
                print_error "Database '$db_name' does not exist (Case-Sensitive)! Did you mean '$hint'?"
            else
                print_error "Database '$db_name' does not exist!"
            fi
            continue
        fi

        if ! require_sudo "DROP DATABASE '$db_name'"; then
            pause_screen
            return
        fi

        read -rp "Are you sure you want to permanently delete '$db_name' and ALL its tables? (y/n): " confirm
        if [[ "${confirm,,}" == "y" || "${confirm,,}" == "yes" ]]; then
            rm -rf "${DB_ROOT:?}/$db_name"
            print_success "Database '$db_name' deleted permanently."
        else
            print_info "Drop operation cancelled."
        fi
        pause_screen
        return
    done
}