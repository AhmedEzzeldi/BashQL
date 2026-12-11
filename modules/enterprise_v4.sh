#!/usr/bin/env bash

# ==============================================================================
# 1. TRANSACTIONS ENGINE (BEGIN / COMMIT / ROLLBACK)
# ==============================================================================
_txn_dir() {
    echo "$CURRENT_DB_PATH/.txn_tmp"
}

_txn_begin() {
    local tdir
    tdir="$(_txn_dir)"
    if [[ -d "$tdir" ]]; then
        print_warning "A transaction is already active. Use COMMIT; or ROLLBACK; first."
        return 1
    fi
    mkdir -p "$tdir"
    cp -f "$CURRENT_DB_PATH"/*.meta "$tdir"/ 2>/dev/null || true
    cp -f "$CURRENT_DB_PATH"/*.data "$tdir"/ 2>/dev/null || true
    cp -f "$CURRENT_DB_PATH"/*.idx "$tdir"/ 2>/dev/null || true
    log_wal "TXN" "BEGIN" "Started transaction snapshot"
    print_success "Transaction started (BEGIN). Changes can now be COMMITted or ROLLBACKed."
    return 0
}

_txn_commit() {
    local tdir
    tdir="$(_txn_dir)"
    if [[ ! -d "$tdir" ]]; then
        print_error "No active transaction to COMMIT."
        return 1
    fi
    rm -rf "$tdir"
    log_wal "TXN" "COMMIT" "Committed transaction changes"
    print_success "Transaction committed (COMMIT)."
    return 0
}

_txn_rollback() {
    local tdir
    tdir="$(_txn_dir)"
    if [[ ! -d "$tdir" ]]; then
        print_error "No active transaction to ROLLBACK."
        return 1
    fi
    rm -f "$CURRENT_DB_PATH"/*.meta "$CURRENT_DB_PATH"/*.data "$CURRENT_DB_PATH"/*.idx
    cp -f "$tdir"/*.meta "$CURRENT_DB_PATH"/ 2>/dev/null || true
    cp -f "$tdir"/*.data "$CURRENT_DB_PATH"/ 2>/dev/null || true
    cp -f "$tdir"/*.idx "$CURRENT_DB_PATH"/ 2>/dev/null || true
    rm -rf "$tdir"
    log_wal "TXN" "ROLLBACK" "Rolled back database to pre-transaction snapshot"
    print_success "Transaction rolled back (ROLLBACK). All changes reverted."
    return 0
}

# ==============================================================================
# 2. B-TREE STYLE FLAT INDEXING & EXPLAIN QUERY PLANNER
# ==============================================================================
_rebuild_table_indexes() {
    local tname="$1"
    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"
    [[ ! -f "$mfile" ]] && return 0

    for idx_file in "$CURRENT_DB_PATH/${tname}_"*.idx; do
        [[ -f "$idx_file" ]] || continue
        local base col_name col_pos=0 i=0
        base="$(basename "$idx_file" .idx)"
        col_name="${base#${tname}_}"

        while IFS='|' read -r cn ct cpk cfk; do
            ((i++))
            [[ "$cn" == "$col_name" ]] && col_pos=$i && break
        done < "$mfile"

        if [[ $col_pos -eq 0 ]]; then
            rm -f "$idx_file"
            continue
        fi

        : > "$idx_file"
        if [[ -s "$dfile" ]]; then
            awk -F'|' -v c="$col_pos" '{print $c "|" NR}' "$dfile" | sort -t'|' -k1,1 > "$idx_file"
        fi
    done
}

_sql_create_index() {
    local tname="$1" cname="$2"
    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    if [[ ! -f "$mfile" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi

    local found=0
    while IFS='|' read -r cn ct cpk cfk; do
        [[ "$cn" == "$cname" ]] && found=1 && break
    done < "$mfile"

    if [[ $found -eq 0 ]]; then
        print_error "Column '$cname' does not exist in '$tname'."
        return 1
    fi

    local idx_file="$CURRENT_DB_PATH/${tname}_${cname}.idx"
    : > "$idx_file"
    _rebuild_table_indexes "$tname"
    log_wal "DDL" "CREATE_INDEX" "Created index on ${tname}(${cname})"
    print_success "Index created on '${tname}(${cname})'."
    return 0
}

_sql_drop_index() {
    local tname="$1" cname="$2"
    local idx_file="$CURRENT_DB_PATH/${tname}_${cname}.idx"
    if [[ ! -f "$idx_file" ]]; then
        print_error "Index on '${tname}(${cname})' does not exist."
        return 1
    fi
    rm -f "$idx_file"
    log_wal "DDL" "DROP_INDEX" "Dropped index on ${tname}(${cname})"
    print_success "Index dropped on '${tname}(${cname})'."
    return 0
}

_sql_explain() {
    local sub_q="$1"
    local tname where_part="" wcol="" wop=""
    tname=$(sed -E 's/.*FROM[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$sub_q")

    if [[ ! -f "$CURRENT_DB_PATH/${tname}.meta" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi

    local total_rows
    total_rows=$(wc -l < "$CURRENT_DB_PATH/${tname}.data" 2>/dev/null || echo 0)
    local plan="FULL TABLE SCAN"
    local idx_used="NONE"

    if [[ "${sub_q^^}" =~ [[:space:]]WHERE[[:space:]] ]]; then
        where_part=$(sed -E 's/.*WHERE[[:space:]]+(.+)$/\1/I' <<< "$sub_q")
        if [[ "$where_part" =~ ^([a-zA-Z0-9_]+)[[:space:]]*(=|!=|>=|<=|>|<)[[:space:]]*(.+)$ ]]; then
            wcol="${BASH_REMATCH[1]}"
            wop="${BASH_REMATCH[2]}"
            if [[ "$wop" == "=" && -f "$CURRENT_DB_PATH/${tname}_${wcol}.idx" ]]; then
                plan="INDEX SCAN (O(log N) lookup)"
                idx_used="${tname}_${wcol}.idx"
            fi
        fi
    fi

    echo -e "${CYAN}"
    _render_table "Target_Table|Access_Method|Index_Used|Estimated_Rows" "${tname}|${plan}|${idx_used}|${total_rows}"
    echo -e "${NC}"
    return 0
}

# ==============================================================================
# 3. CSV EXPORT & IMPORT ENGINE
# ==============================================================================
_sql_export_csv() {
    local tname="$1" out_path="$2"
    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"
    if [[ ! -f "$mfile" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi

    local -a headers=()
    while IFS='|' read -r cn ct cpk cfk; do
        headers+=("$cn")
    done < "$mfile"

    local IFS=','
    echo "${headers[*]}" > "$out_path"
    if [[ -s "$dfile" ]]; then
        tr '|' ',' < "$dfile" >> "$out_path"
    fi

    local count
    count=$(wc -l < "$dfile" 2>/dev/null || echo 0)
    log_wal "IO" "EXPORT_CSV" "Exported $count rows from '$tname' to '$out_path'"
    print_success "Exported $count row(s) from '$tname' to '$out_path'."
    return 0
}

_sql_import_csv() {
    local tname="$1" in_path="$2"
    if [[ ! -f "$in_path" ]]; then
        print_error "CSV file '$in_path' not found."
        return 1
    fi
    if [[ ! -f "$CURRENT_DB_PATH/${tname}.meta" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi

    local imported=0 line_no=0
    while IFS= read -r line; do
        ((line_no++))
        line="$(echo "$line" | sed -E 's/\r$//; s/^[[:space:]]+|[[:space:]]+$//g')"
        [[ $line_no -eq 1 || -z "$line" ]] && continue
        if _sql_insert "INSERT INTO $tname VALUES ($line)" >/dev/null 2>&1; then
            ((imported++))
        else
            print_warning "Skipped invalid CSV row #$line_no: $line"
        fi
    done < "$in_path"

    log_wal "IO" "IMPORT_CSV" "Imported $imported rows into '$tname' from '$in_path'"
    print_success "Imported $imported valid row(s) into '$tname'."
    return 0
}

# ==============================================================================
# 4. SAVED VIEWS ENGINE (CREATE VIEW / DROP VIEW / SHOW VIEWS)
# ==============================================================================
_sql_create_view() {
    local vname="$1" select_sql="$2"
    local vfile="$CURRENT_DB_PATH/.views"
    is_valid_name "$vname" || return 1

    if [[ -f "$CURRENT_DB_PATH/${vname}.meta" ]]; then
        print_error "A table named '$vname' already exists."
        return 1
    fi

    touch "$vfile"
    grep -v "^${vname}|" "$vfile" > "${vfile}.tmp" 2>/dev/null || true
    echo "${vname}|${select_sql}" >> "${vfile}.tmp"
    mv "${vfile}.tmp" "$vfile"

    log_wal "DDL" "CREATE_VIEW" "Created view '$vname'"
    print_success "View '$vname' created."
    return 0
}

_sql_drop_view() {
    local vname="$1"
    local vfile="$CURRENT_DB_PATH/.views"
    if [[ ! -f "$vfile" ]] || ! grep -q "^${vname}|" "$vfile"; then
        print_error "View '$vname' does not exist."
        return 1
    fi
    grep -v "^${vname}|" "$vfile" > "${vfile}.tmp" 2>/dev/null || true
    mv "${vfile}.tmp" "$vfile"
    log_wal "DDL" "DROP_VIEW" "Dropped view '$vname'"
    print_success "View '$vname' dropped."
    return 0
}

_sql_show_views() {
    local vfile="$CURRENT_DB_PATH/.views"
    if [[ ! -s "$vfile" ]]; then
        print_warning "No views defined in '$CURRENT_DB'."
        return 0
    fi
    local -a vrows=()
    while IFS='|' read -r vn vq; do
        [[ -n "$vn" ]] && vrows+=("${vn}|${vq}")
    done < "$vfile"
    echo -e "${CYAN}"
    _render_table "View_Name|Definition" "${vrows[@]}"
    echo -e "${NC}"
    return 0
}

# ==============================================================================
# 5. HEADLESS CLI ENTRYPOINT WITH FLOCK CONCURRENCY LOCKING
# ==============================================================================
_cli_entrypoint() {
    local target_db="" exec_sql="" cli_user="Ahmed"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d|--db)
                target_db="$2"
                shift 2
                ;;
            -e|--execute)
                exec_sql="$2"
                shift 2
                ;;
            -u|--user)
                cli_user="$2"
                shift 2
                ;;
            -h|--help)
                echo "Usage: ./dbms.sh [-d <database>] [-u <user>] [-e \"<SQL_STATEMENT;>\"]"
                return 0
                ;;
            *)
                print_error "Unknown CLI flag: $1"
                return 1
                ;;
        esac
    done

    if [[ -z "$target_db" || -z "$exec_sql" ]]; then
        print_error "Headless mode requires both -d <database> and -e \"<SQL_STATEMENT;>\"."
        return 1
    fi

    if [[ ! -d "$DB_ROOT/$target_db" ]]; then
        print_error "Database '$target_db' does not exist in '$DB_ROOT'."
        return 1
    fi

    export CURRENT_DB="$target_db"
    export CURRENT_DB_PATH="$DB_ROOT/$target_db"
    export ACTIVE_USER="$cli_user"
    export ACTIVE_ROLE="ADMIN"
    export ACTIVE_PERMS="ALL"

    if [[ -f "$AUTH_FILE" ]]; then
        local auth_line
        auth_line=$(grep -E "^${cli_user}\|" "$AUTH_FILE" | head -n 1)
        if [[ -n "$auth_line" ]]; then
            IFS='|' read -r _ _ ACTIVE_ROLE ACTIVE_PERMS <<< "$auth_line"
            export ACTIVE_ROLE ACTIVE_PERMS
        fi
    fi

    local clean_sql="${exec_sql%;}"
    clean_sql="$(echo "$clean_sql" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
    local lock_file="/tmp/bash_dbms_${target_db}.lock"

    (
        flock -x -w 10 200 || { print_error "Database lock timeout on '$target_db'."; exit 1; }
        _execute_sql_statement "$clean_sql"
    ) 200>"$lock_file"
}
