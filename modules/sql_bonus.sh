#!/usr/bin/env bash

# Fallback helpers if not already loaded from other modules
declare -F _render_table >/dev/null || _render_table() {
    local header="$1"; shift
    { echo "$header"; printf "%s\n" "$@"; } | column -t -s '|'
}

declare -F log_wal >/dev/null || log_wal() {
    local cat="$1" op="$2" msg="$3"
    [[ -n "$CURRENT_DB_PATH" && -d "$CURRENT_DB_PATH" ]] || return 0
    echo "$(date '+%Y-%m-%d %H:%M:%S')|${ACTIVE_USER:-SYSTEM}|${cat}|${op}|${msg}" >> "$CURRENT_DB_PATH/audit.wal"
}

declare -F _eval_condition >/dev/null || _eval_condition() {
    local lhs="$1" op="$2" rhs="$3" dtype="$4"
    if [[ "$dtype" == "int" || "$dtype" == "float" ]]; then
        awk -v a="$lhs" -v b="$rhs" -v op="$op" 'BEGIN {
            if (op=="=") exit !(a == b);
            if (op=="!=") exit !(a != b);
            if (op==">") exit !(a > b);
            if (op=="<") exit !(a < b);
            if (op==">=") exit !(a >= b);
            if (op=="<=") exit !(a <= b);
            exit 1;
        }'
        return $?
    else
        case "$op" in
            "=")  [[ "$lhs" == "$rhs" ]] ;;
            "!=") [[ "$lhs" != "$rhs" ]] ;;
            ">")  [[ "$lhs" > "$rhs" ]] ;;
            "<")  [[ "$lhs" < "$rhs" ]] ;;
            ">=") [[ ! "$lhs" < "$rhs" ]] ;;
            "<=") [[ ! "$lhs" > "$rhs" ]] ;;
            *)    return 1 ;;
        esac
    fi
}

declare -F _check_foreign_key >/dev/null || _check_foreign_key() {
    local val="$1" fk_spec="$2"
    [[ -z "$fk_spec" ]] && return 0
    local ref_tbl="${fk_spec%%.*}"
    local ref_col="${fk_spec##*.}"
    local ref_meta="$CURRENT_DB_PATH/${ref_tbl}.meta"
    local ref_data="$CURRENT_DB_PATH/${ref_tbl}.data"
    if [[ ! -f "$ref_meta" ]]; then
        print_error "Foreign Key Error: Referenced table '$ref_tbl' does not exist."
        return 1
    fi
    local col_pos=0 idx=0
    while IFS='|' read -r cn ct cpk cfk; do
        ((idx++))
        [[ "$cn" == "$ref_col" ]] && col_pos=$idx && break
    done < "$ref_meta"
    if [[ $col_pos -eq 0 || ! -s "$ref_data" ]]; then
        print_error "Foreign Key Violation: Value '$val' not found in '${fk_spec}'."
        return 1
    fi
    local found
    found=$(awk -F'|' -v p="$col_pos" -v v="$val" '$p == v {print "1"; exit}' "$ref_data")
    if [[ "$found" != "1" ]]; then
        print_error "Foreign Key Violation: Value '$val' not found in '${fk_spec}'."
        return 1
    fi
    return 0
}

declare -F _is_pk_referenced >/dev/null || _is_pk_referenced() {
    local tbl="$1" col="$2" val="$3"
    for om in "$CURRENT_DB_PATH"/*.meta; do
        [[ -f "$om" ]] || continue
        local child_tbl
        child_tbl="$(basename "$om" .meta)"
        [[ "$child_tbl" == "$tbl" ]] && continue
        local c_idx=0
        while IFS='|' read -r cn ct cpk cfk; do
            ((c_idx++))
            if [[ "$cfk" == "${tbl}.${col}" && -s "$CURRENT_DB_PATH/${child_tbl}.data" ]]; then
                local hit
                hit=$(awk -F'|' -v p="$c_idx" -v v="$val" '$p == v {print "1"; exit}' "$CURRENT_DB_PATH/${child_tbl}.data")
                if [[ "$hit" == "1" ]]; then
                    print_error "Referential Integrity Violation: '$tbl.$col=$val' is referenced by '$child_tbl'."
                    return 0
                fi
            fi
        done < "$om"
    done
    return 1
}

sql_query_mode() {
    print_header "DB: [$CURRENT_DB] > Strict SQL Query Console (v3.0)"
    echo -e "${YELLOW}Supported SQL Syntax (Every statement MUST end with ';'):${NC}"
    echo -e "  ${CYAN}●${NC} SELECT * FROM tbl [WHERE col op val];"
    echo -e "  ${CYAN}●${NC} SELECT c1, c2 FROM tbl [WHERE col op val];"
    echo -e "  ${CYAN}●${NC} SELECT COUNT(*)|SUM(c)|AVG(c)|MIN(c)|MAX(c) FROM tbl [WHERE col op val];"
    echo -e "  ${CYAN}●${NC} SELECT * FROM t1 [INNER|LEFT|RIGHT] JOIN t2 ON t1.c1 = t2.c2;"
    echo -e "  ${CYAN}●${NC} INSERT INTO tbl VALUES (v1, v2, ...);"
    echo -e "  ${CYAN}●${NC} UPDATE tbl SET col = val WHERE pk_col = pk_val;"
    echo -e "  ${CYAN}●${NC} DELETE FROM tbl WHERE col op val;"
    echo -e "  ${CYAN}●${NC} ALTER TABLE tbl RENAME COLUMN old TO new;"
    echo -e "  ${CYAN}●${NC} ALTER TABLE tbl MODIFY COLUMN col new_type;"
    echo -e "  ${CYAN}●${NC} ALTER TABLE tbl ADD COLUMN col type [DEFAULT val];"
    echo -e "  ${CYAN}●${NC} CREATE TABLE tbl (c1 type PK, c2 type [FK ref_tbl.ref_col]);"
    echo -e "  ${CYAN}●${NC} DROP TABLE tbl;  |  SHOW TABLES;  |  DESCRIBE tbl;  |  SHOW AUDIT LOG;"
    echo -e "  ${RED}●${NC} Type ${BOLD}exit${NC} to return to Database Menu."
    echo -e "${CYAN}------------------------------------------------------------------------${NC}"

    while true; do
        echo ""
        read -rp "SQL [$CURRENT_DB]> " raw_query
        raw_query="$(echo "$raw_query" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g")"

        [[ -z "$raw_query" ]] && continue
        if [[ "${raw_query,,}" == "exit" || "${raw_query,,}" == "exit;" || "${raw_query,,}" == "quit" ]]; then
            break
        fi

        if [[ "$raw_query" != *";" ]]; then
            print_error "SQL Syntax Error: Missing semicolon ';' at end of statement."
            continue
        fi

        local query="${raw_query%;}"
        query="$(echo "$query" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g")"
        _execute_sql_statement "$query"
    done
}

_execute_sql_statement() {
    local q="$1"
    local upper_q="${q^^}"

    # 0. SHOW ERD / SHOW SCHEMA
    if [[ "$upper_q" == "SHOW ERD" || "$upper_q" == "SHOW SCHEMA" ]]; then
        check_permission "SELECT" || return 1
        render_relational_schema
        render_ascii_erd
        return 0
    fi

    # 0.1 TRANSACTIONS (BEGIN / COMMIT / ROLLBACK)
    if [[ "$upper_q" == "BEGIN" || "$upper_q" == "BEGIN TRANSACTION" ]]; then
        check_permission "INSERT" || return 1
        _txn_begin
        return $?
    fi
    if [[ "$upper_q" == "COMMIT" ]]; then
        check_permission "INSERT" || return 1
        _txn_commit
        return $?
    fi
    if [[ "$upper_q" == "ROLLBACK" ]]; then
        check_permission "INSERT" || return 1
        _txn_rollback
        return $?
    fi

    # 0.2 INDEXING & EXPLAIN
    if [[ "$upper_q" =~ ^CREATE[[:space:]]+INDEX[[:space:]]+([A-Z0-9_]+)\(([A-Z0-9_]+)\)$ ]]; then
        check_permission "CREATE_TABLE" || return 1
        local itbl icol
        itbl=$(sed -E "s/^CREATE[[:space:]]+INDEX[[:space:]]+([a-zA-Z0-9_]+).*/\1/I" <<< "$q")
        icol=$(sed -E "s/.*\(([a-zA-Z0-9_]+)\)$/\1/" <<< "$q")
        _sql_create_index "$itbl" "$icol"
        return $?
    fi
    if [[ "$upper_q" =~ ^DROP[[:space:]]+INDEX[[:space:]]+([A-Z0-9_]+)\(([A-Z0-9_]+)\)$ ]]; then
        check_permission "DROP_TABLE" || return 1
        local itbl icol
        itbl=$(sed -E "s/^DROP[[:space:]]+INDEX[[:space:]]+([a-zA-Z0-9_]+).*/\1/I" <<< "$q")
        icol=$(sed -E "s/.*\(([a-zA-Z0-9_]+)\)$/\1/" <<< "$q")
        _sql_drop_index "$itbl" "$icol"
        return $?
    fi
    if [[ "$upper_q" =~ ^EXPLAIN[[:space:]]+(SELECT[[:space:]]+.+)$ ]]; then
        check_permission "SELECT" || return 1
        local sub_sel
        sub_sel=$(sed -E "s/^EXPLAIN[[:space:]]+//I" <<< "$q")
        _sql_explain "$sub_sel"
        return $?
    fi

    # 0.3 CSV EXPORT & IMPORT
    if [[ "$upper_q" =~ ^EXPORT[[:space:]]+([A-Z0-9_]+)[[:space:]]+TO[[:space:]]+(.+)$ ]]; then
        check_permission "SELECT" || return 1
        local etbl epath
        etbl=$(awk "{print \$2}" <<< "$q")
        epath=$(sed -E "s/^EXPORT[[:space:]]+[a-zA-Z0-9_]+[[:space:]]+TO[[:space:]]+(.+)$/\1/I" <<< "$q" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")
        _sql_export_csv "$etbl" "$epath"
        return $?
    fi
    if [[ "$upper_q" =~ ^IMPORT[[:space:]]+([A-Z0-9_]+)[[:space:]]+FROM[[:space:]]+(.+)$ ]]; then
        check_permission "INSERT" || return 1
        local itbl ipath
        itbl=$(awk "{print \$2}" <<< "$q")
        ipath=$(sed -E "s/^IMPORT[[:space:]]+[a-zA-Z0-9_]+[[:space:]]+FROM[[:space:]]+(.+)$/\1/I" <<< "$q" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")
        _sql_import_csv "$itbl" "$ipath"
        return $?
    fi

    # 0.4 SAVED VIEWS
    if [[ "$upper_q" == "SHOW VIEWS" ]]; then
        check_permission "SELECT" || return 1
        _sql_show_views
        return $?
    fi
    if [[ "$upper_q" == CREATE\ VIEW\ * ]]; then
        check_permission "CREATE_TABLE" || return 1
        local vname vsql
        vname=$(awk "{print \$3}" <<< "$q")
        vsql=$(sed -E "s/^CREATE[[:space:]]+VIEW[[:space:]]+[a-zA-Z0-9_]+[[:space:]]+AS[[:space:]]+//I" <<< "$q")
        if [[ -z "$vname" || "${vsql^^}" == "${q^^}" ]]; then
            print_error "Syntax Error: Expected CREATE VIEW <name> AS SELECT ...;"
            return 1
        fi
        _sql_create_view "$vname" "$vsql"
        return $?
    fi
    if [[ "$upper_q" == DROP\ VIEW\ * ]]; then
        check_permission "DROP_TABLE" || return 1
        local vname
        vname=$(awk "{print \$3}" <<< "$q")
        _sql_drop_view "$vname"
        return $?
    fi

    # 0.5 DUMP & SOURCE (.sql)
    if [[ "$upper_q" =~ ^DUMP[[:space:]]+DATABASE[[:space:]]+TO[[:space:]]+(.+)$ ]]; then
        check_permission "SELECT" || return 1
        local dpath
        dpath=$(sed -E "s/^DUMP[[:space:]]+DATABASE[[:space:]]+TO[[:space:]]+(.+)$/\1/I" <<< "$q" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")
        _sql_dump_database "$dpath"
        return $?
    fi
    if [[ "$upper_q" =~ ^SOURCE[[:space:]]+(.+)$ ]]; then
        check_permission "CREATE_TABLE" || return 1
        local spath
        spath=$(sed -E "s/^SOURCE[[:space:]]+(.+)$/\1/I" <<< "$q" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")
        _sql_source_file "$spath"
        return $?
    fi

    # 0.6 TRIGGERS
    if [[ "$upper_q" == "SHOW TRIGGERS" ]]; then
        check_permission "SELECT" || return 1
        _sql_show_triggers
        return $?
    fi
    if [[ "$upper_q" =~ ^CREATE[[:space:]]+TRIGGER[[:space:]]+([A-Z0-9_]+)[[:space:]]+AFTER[[:space:]]+(INSERT|DELETE)[[:space:]]+ON[[:space:]]+([A-Z0-9_]+)[[:space:]]+DO[[:space:]]+(.+)$ ]]; then
        check_permission "CREATE_TABLE" || return 1
        local tr_n tr_e tr_t tr_a
        tr_n=$(awk "{print \$3}" <<< "$q")
        tr_e=$(awk "{print \$5}" <<< "$q")
        tr_t=$(awk "{print \$7}" <<< "$q")
        tr_a=$(sed -E "s/^CREATE[[:space:]]+TRIGGER[[:space:]]+[a-zA-Z0-9_]+[[:space:]]+AFTER[[:space:]]+(INSERT|DELETE)[[:space:]]+ON[[:space:]]+[a-zA-Z0-9_]+[[:space:]]+DO[[:space:]]+//I" <<< "$q")
        _sql_create_trigger "$tr_n" "$tr_e" "$tr_t" "$tr_a"
        return $?
    fi
    if [[ "$upper_q" =~ ^DROP[[:space:]]+TRIGGER[[:space:]]+([A-Z0-9_]+)$ ]]; then
        check_permission "DROP_TABLE" || return 1
        local tr_n
        tr_n=$(awk "{print \$3}" <<< "$q")
        _sql_drop_trigger "$tr_n"
        return $?
    fi

    # 0.7 USER AUTHENTICATION MANAGEMENT (SHA-256)
    if [[ "$upper_q" == "SHOW USERS" ]]; then
        check_permission "SELECT" || return 1
        _sql_show_users
        return $?
    fi
    if [[ "$upper_q" =~ ^CREATE[[:space:]]+USER[[:space:]]+([A-Z0-9_]+)[[:space:]]+IDENTIFIED[[:space:]]+BY[[:space:]]+(.+)[[:space:]]+ROLE[[:space:]]+([A-Z]+)$ ]]; then
        check_permission "DROP_TABLE" || return 1
        local un pw rl
        un=$(awk '{print $3}' <<< "$q")
        rl=$(awk '{print $NF}' <<< "$q")
        pw=$(sed -E "s/^CREATE[[:space:]]+USER[[:space:]]+[a-zA-Z0-9_]+[[:space:]]+IDENTIFIED[[:space:]]+BY[[:space:]]+(.+)[[:space:]]+ROLE[[:space:]]+[a-zA-Z]+$/\1/I" <<< "$q" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")
        _sql_create_user "$un" "$pw" "$rl"
        return $?
    fi

    # 1. SHOW TABLES
    if [[ "$upper_q" == "SHOW TABLES" ]]; then
        check_permission "SELECT" || return 1
        mapfile -t mfiles < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)
        if [[ ${#mfiles[@]} -eq 0 ]]; then
            print_warning "No tables in '$CURRENT_DB'."
            return 0
        fi
        local -a rows=()
        for mf in "${mfiles[@]}"; do
            local tn rc
            tn="$(basename "$mf" .meta)"
            rc=$(wc -l < "$CURRENT_DB_PATH/${tn}.data" 2>/dev/null || echo 0)
            rows+=("${tn}|${rc}")
        done
        echo -e "${CYAN}"
        _render_table "Table_Name|Rows" "${rows[@]}"
        echo -e "${NC}"
        return 0
    fi

    # 2. SHOW AUDIT LOG
    if [[ "$upper_q" == "SHOW AUDIT LOG" ]]; then
        local wal_file="$CURRENT_DB_PATH/audit.wal"
        if [[ ! -s "$wal_file" ]]; then
            print_warning "Audit log is empty."
            return 0
        fi
        local -a wrows=()
        while IFS= read -r line; do
            [[ -n "$line" ]] && wrows+=("$line")
        done < <(tail -n 15 "$wal_file")
        echo -e "${CYAN}"
        _render_table "Timestamp|Actor|Category|Operation|Details" "${wrows[@]}"
        echo -e "${NC}"
        return 0
    fi

    # 3. DESCRIBE <table>
    if [[ "$upper_q" =~ ^DESCRIBE[[:space:]]+([A-Z0-9_]+)$ ]]; then
        check_permission "SELECT" || return 1
        local tname
        tname=$(awk '{print $2}' <<< "$q")
        local mfile="$CURRENT_DB_PATH/${tname}.meta"
        if [[ ! -f "$mfile" ]]; then
            print_error "Table '$tname' does not exist."
            return 1
        fi
        local -a drows=()
        while IFS='|' read -r cn ct cpk cfk; do
            drows+=("${cn}|${ct}|${cpk:-NO}|${cfk:--}")
        done < "$mfile"
        echo -e "${CYAN}"
        _render_table "Column|Type|Primary_Key|Foreign_Key" "${drows[@]}"
        echo -e "${NC}"
        return 0
    fi

    # 4. SELECT ... JOIN ... ON ...
    if [[ "$upper_q" =~ ^SELECT[[:space:]]+\*[[:space:]]+FROM[[:space:]]+([A-Z0-9_]+)[[:space:]]+((INNER|LEFT|RIGHT)[[:space:]]+)?JOIN[[:space:]]+([A-Z0-9_]+)[[:space:]]+ON[[:space:]]+([A-Z0-9_.]+)[[:space:]]*=[[:space:]]*([A-Z0-9_.]+)$ ]]; then
        check_permission "SELECT" || return 1
        _sql_join "$q"
        return $?
    fi

    # 4.5 SELECT ... GROUP BY ...
    if [[ "$upper_q" =~ ^SELECT[[:space:]]+(.+)[[:space:]]+FROM[[:space:]]+([A-Z0-9_]+).*GROUP[[:space:]]+BY[[:space:]]+([A-Z0-9_]+)$ ]]; then
        check_permission "SELECT" || return 1
        _sql_group_by "$q"
        return $?
    fi

    # 4.6 SELECT STANDARD / DISTINCT / WHERE / ORDER BY / LIMIT
    if [[ "$upper_q" =~ ^SELECT[[:space:]]+(.+)[[:space:]]+FROM[[:space:]]+([A-Z0-9_]+)[[:space:]]+(WHERE|ORDER|LIMIT)[[:space:]]+.+$ || "$upper_q" =~ ^SELECT[[:space:]]+DISTINCT[[:space:]]+(.+)[[:space:]]+FROM[[:space:]]+([A-Z0-9_]+).*$ ]]; then
        check_permission "SELECT" || return 1
        _sql_select "$q"
        return $?
    fi

    # 5. SELECT AGGREGATE (COUNT/SUM/AVG/MIN/MAX)
    if [[ "$upper_q" =~ ^SELECT[[:space:]]+(COUNT|SUM|AVG|MIN|MAX)\(([A-Z0-9_*]+)\)[[:space:]]+FROM[[:space:]]+([A-Z0-9_]+)([[:space:]]+WHERE[[:space:]]+(.+))?$ ]]; then
        check_permission "SELECT" || return 1
        _sql_aggregate "$q"
        return $?
    fi

    # 6. SELECT ... FROM ...
    if [[ "$upper_q" =~ ^SELECT[[:space:]]+(.+)[[:space:]]+FROM[[:space:]]+([A-Z0-9_]+)([[:space:]]+WHERE[[:space:]]+(.+))?$ ]]; then
        check_permission "SELECT" || return 1
        _sql_select "$q"
        return $?
    fi

    # 7. INSERT INTO ... VALUES (...)
    if [[ "$upper_q" =~ ^INSERT[[:space:]]+INTO[[:space:]]+([A-Z0-9_]+)[[:space:]]+VALUES[[:space:]]*\((.+)\)$ ]]; then
        check_permission "INSERT" || return 1
        _sql_insert "$q"
        return $?
    fi

    # 8. UPDATE ... SET ... WHERE ...
    if [[ "$upper_q" =~ ^UPDATE[[:space:]]+([A-Z0-9_]+)[[:space:]]+SET[[:space:]]+(.+)[[:space:]]+WHERE[[:space:]]+(.+)$ ]]; then
        check_permission "UPDATE" || return 1
        _sql_update "$q"
        return $?
    fi

    # 9. DELETE FROM ... WHERE ...
    if [[ "$upper_q" =~ ^DELETE[[:space:]]+FROM[[:space:]]+([A-Z0-9_]+)[[:space:]]+WHERE[[:space:]]+(.+)$ ]]; then
        check_permission "DELETE" || return 1
        _sql_delete "$q"
        return $?
    fi

    # 10. ALTER TABLE ...
    if [[ "$upper_q" =~ ^ALTER[[:space:]]+TABLE[[:space:]]+([A-Z0-9_]+)[[:space:]]+(.+)$ ]]; then
        check_permission "ALTER_TABLE" || return 1
        _sql_alter "$q"
        return $?
    fi

    # 11. CREATE TABLE ... (...)
    if [[ "$upper_q" =~ ^CREATE[[:space:]]+TABLE[[:space:]]+([A-Z0-9_]+)[[:space:]]*\((.+)\)$ ]]; then
        check_permission "CREATE_TABLE" || return 1
        _sql_create "$q"
        return $?
    fi

    # 12. DROP TABLE ...
    if [[ "$upper_q" =~ ^DROP[[:space:]]+TABLE[[:space:]]+([A-Z0-9_]+)$ ]]; then
        check_permission "DROP_TABLE" || return 1
        local tname
        tname=$(awk '{print $3}' <<< "$q")
        local mfile="$CURRENT_DB_PATH/${tname}.meta"
        local dfile="$CURRENT_DB_PATH/${tname}.data"
        if [[ ! -f "$mfile" ]]; then
            print_error "Table '$tname' does not exist."
            return 1
        fi
        for other_meta in "$CURRENT_DB_PATH"/*.meta; do
            [[ "$other_meta" == "$mfile" || ! -f "$other_meta" ]] && continue
            if grep -q "|${tname}\." "$other_meta"; then
                print_error "Referential Integrity Violation: Cannot drop '$tname' while referenced by '$(basename "$other_meta" .meta)'."
                return 1
            fi
        done
        rm -f "$mfile" "$dfile"
        log_wal "DDL" "SQL_DROP" "Dropped table '$tname' via SQL"
        print_success "Table '$tname' dropped."
        return 0
    fi

    print_error "Syntax Error: Unrecognized or unsupported SQL statement."
    return 1
}

_sql_join() {
    local q="$1"
    local jmode="INNER"
    [[ "${q^^}" =~ [[:space:]]LEFT[[:space:]]+JOIN[[:space:]] ]] && jmode="LEFT"
    [[ "${q^^}" =~ [[:space:]]RIGHT[[:space:]]+JOIN[[:space:]] ]] && jmode="RIGHT"

    local t1 t2 lhs rhs
    t1=$(sed -E 's/^SELECT[[:space:]]+\*[[:space:]]+FROM[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$q")
    t2=$(sed -E 's/.*JOIN[[:space:]]+([a-zA-Z0-9_]+)[[:space:]]+ON.*/\1/I' <<< "$q")
    lhs=$(sed -E 's/.*ON[[:space:]]+([a-zA-Z0-9_.]+)[[:space:]]*=.*/\1/I' <<< "$q")
    rhs=$(sed -E 's/.*=[[:space:]]*([a-zA-Z0-9_.]+)$/\1/' <<< "$q")

    local m1="$CURRENT_DB_PATH/${t1}.meta" d1="$CURRENT_DB_PATH/${t1}.data"
    local m2="$CURRENT_DB_PATH/${t2}.meta" d2="$CURRENT_DB_PATH/${t2}.data"

    if [[ ! -f "$m1" || ! -f "$m2" ]]; then
        print_error "One or both tables ('$t1', '$t2') do not exist."
        return 1
    fi

    local c1="${lhs##*.}" c2="${rhs##*.}"
    [[ "${lhs%%.*}" == "$t2" ]] && c1="${rhs##*.}" && c2="${lhs##*.}"

    local -a cols1=() cols2=()
    while IFS='|' read -r cn ct cpk cfk; do cols1+=("$cn"); done < "$m1"
    while IFS='|' read -r cn ct cpk cfk; do cols2+=("$cn"); done < "$m2"

    local idx1=-1 idx2=-1
    for (( i=0; i<${#cols1[@]}; i++ )); do [[ "${cols1[$i]}" == "$c1" ]] && idx1=$i && break; done
    for (( i=0; i<${#cols2[@]}; i++ )); do [[ "${cols2[$i]}" == "$c2" ]] && idx2=$i && break; done

    if [[ $idx1 -eq -1 || $idx2 -eq -1 ]]; then
        print_error "Join columns '$c1' or '$c2' not found."
        return 1
    fi

    local -a headers=() null1=() null2=() joined=()
    for col in "${cols1[@]}"; do headers+=("${t1}.${col}"); null1+=("NULL"); done
    for col in "${cols2[@]}"; do headers+=("${t2}.${col}"); null2+=("NULL"); done

    if [[ "$jmode" == "INNER" || "$jmode" == "LEFT" ]]; then
        if [[ -s "$d1" ]]; then
            while IFS='|' read -ra r1; do
                local matched=0
                if [[ -s "$d2" ]]; then
                    while IFS='|' read -ra r2; do
                        if [[ "${r1[$idx1]}" == "${r2[$idx2]}" ]]; then
                            local IFS='|'
                            joined+=("${r1[*]}|${r2[*]}")
                            matched=1
                        fi
                    done < "$d2"
                fi
                if [[ "$jmode" == "LEFT" && $matched -eq 0 ]]; then
                    local IFS='|'
                    joined+=("${r1[*]}|${null2[*]}")
                fi
            done < "$d1"
        fi
    else
        if [[ -s "$d2" ]]; then
            while IFS='|' read -ra r2; do
                local matched=0
                if [[ -s "$d1" ]]; then
                    while IFS='|' read -ra r1; do
                        if [[ "${r1[$idx1]}" == "${r2[$idx2]}" ]]; then
                            local IFS='|'
                            joined+=("${r1[*]}|${r2[*]}")
                            matched=1
                        fi
                    done < "$d1"
                fi
                if [[ $matched -eq 0 ]]; then
                    local IFS='|'
                    joined+=("${null1[*]}|${r2[*]}")
                fi
            done < "$d2"
        fi
    fi

    if [[ ${#joined[@]} -eq 0 ]]; then
        print_warning "0 rows returned."
    else
        local IFS='|'
        echo -e "${CYAN}"
        _render_table "${headers[*]}" "${joined[@]}"
        echo -e "${NC}"
        print_info "${#joined[@]} row(s) returned ($jmode JOIN)."
    fi
    return 0
}

_sql_aggregate() {
    local q="$1"
    local fn col tname where_part=""
    fn=$(sed -E 's/^SELECT[[:space:]]+([a-zA-Z]+)\(.*/\1/I' <<< "$q")
    fn="${fn^^}"
    col=$(sed -E 's/^SELECT[[:space:]]+[a-zA-Z]+\(([a-zA-Z0-9_*]+)\).*/\1/I' <<< "$q")
    tname=$(sed -E 's/.*FROM[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$q")

    if [[ "${q^^}" =~ [[:space:]]WHERE[[:space:]] ]]; then
        where_part=$(sed -E 's/.*WHERE[[:space:]]+(.+)$/\1/I' <<< "$q")
    fi

    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"
    if [[ ! -f "$mfile" ]]; then
        local vfile="$CURRENT_DB_PATH/.views"
        if [[ -f "$vfile" ]] && grep -q "^${tname}|" "$vfile"; then
            local view_sql
            view_sql=$(grep "^${tname}|" "$vfile" | head -n 1 | cut -d"|" -f2-)
            _execute_sql_statement "$view_sql"
            return $?
        fi
        print_error "Table '$tname' does not exist."
        return 1
    fi

    local -a col_names=() col_types=()
    while IFS='|' read -r cn ct cpk cfk; do
        col_names+=("$cn")
        col_types+=("$ct")
    done < "$mfile"

    local w_idx=-1 w_op="" w_val="" w_type=""
    if [[ -n "$where_part" ]]; then
        local parsed_w
        if parsed_w=$(_parse_where_clause "$where_part"); then
            local wcol
            IFS='|' read -r wcol w_op w_val <<< "$parsed_w"
            for (( i=0; i<${#col_names[@]}; i++ )); do
                [[ "${col_names[$i]}" == "$wcol" ]] && w_idx=$i && w_type="${col_types[$i]}" && break
            done
            if [[ $w_idx -eq -1 ]]; then
                print_error "WHERE column '$wcol' does not exist."
                return 1
            fi
        else
            print_error "Invalid WHERE clause."
            return 1
        fi
    fi

    local c_idx=-1 c_type=""
    if [[ "$col" != "*" ]]; then
        for (( i=0; i<${#col_names[@]}; i++ )); do
            [[ "${col_names[$i]}" == "$col" ]] && c_idx=$i && c_type="${col_types[$i]}" && break
        done
        if [[ $c_idx -eq -1 ]]; then
            print_error "Column '$col' does not exist."
            return 1
        fi
        if [[ ("$fn" == "SUM" || "$fn" == "AVG") && "$c_type" != "int" && "$c_type" != "float" ]]; then
            print_error "$fn requires numeric column ('int' or 'float')."
            return 1
        fi
    fi

    local -a vals=()
    if [[ -s "$dfile" ]]; then
        while IFS='|' read -ra fields; do
            if [[ $w_idx -ne -1 ]]; then
                _eval_condition "${fields[$w_idx]}" "$w_op" "$w_val" "$w_type" || continue
            fi
            if [[ "$col" == "*" ]]; then
                vals+=("1")
            else
                vals+=("${fields[$c_idx]}")
            fi
        done < "$dfile"
    fi

    local res="0"
    if [[ "$fn" == "COUNT" ]]; then
        res="${#vals[@]}"
    elif [[ ${#vals[@]} -eq 0 ]]; then
        res="NULL"
    else
        case "$fn" in
            SUM) res=$(printf "%s\n" "${vals[@]}" | awk '{s+=$1} END {printf "%.2f", s}') ;;
            AVG) res=$(printf "%s\n" "${vals[@]}" | awk '{s+=$1; n++} END {printf "%.2f", s/n}') ;;
            MIN) res=$(printf "%s\n" "${vals[@]}" | awk 'NR==1 || $1<m {m=$1} END {print m}') ;;
            MAX) res=$(printf "%s\n" "${vals[@]}" | awk 'NR==1 || $1>m {m=$1} END {print m}') ;;
        esac
    fi

    echo -e "${CYAN}"
    _render_table "${fn}(${col})" "$res"
    echo -e "${NC}"
    return 0
}

_sql_select() {
    local q="$1"
    if [[ "${q^^}" =~ (^SELECT[[:space:]]+DISTINCT[[:space:]]+|[[:space:]]ORDER[[:space:]]+BY[[:space:]]+|[[:space:]]LIMIT[[:space:]]+[0-9]+$) ]]; then
        _sql_select_extended "$q"
        return $?
    fi
    local cols_part tname where_part=""
    cols_part=$(sed -E 's/^SELECT[[:space:]]+(.+)[[:space:]]+FROM[[:space:]]+.*/\1/I' <<< "$q" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g")
    tname=$(sed -E 's/.*FROM[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$q")

    if [[ "${q^^}" =~ [[:space:]]WHERE[[:space:]] ]]; then
        where_part=$(sed -E 's/.*WHERE[[:space:]]+(.+)$/\1/I' <<< "$q")
    fi

    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"

    if [[ ! -f "$mfile" ]]; then
        local vfile="$CURRENT_DB_PATH/.views"
        if [[ -f "$vfile" ]] && grep -q "^${tname}|" "$vfile"; then
            local view_sql
            view_sql=$(grep "^${tname}|" "$vfile" | head -n 1 | cut -d"|" -f2-)
            _execute_sql_statement "$view_sql"
            return $?
        fi
        print_error "Table '$tname' does not exist."
        return 1
    fi

    if [[ ! -s "$dfile" ]]; then
        print_warning "Table '$tname' is empty (0 rows)."
        return 0
    fi

    local -a col_names=() col_types=()
    while IFS='|' read -r cn ct cpk cfk; do
        col_names+=("$cn")
        col_types+=("$ct")
    done < "$mfile"

    local -a sel_indices=() sel_headers=()
    if [[ "$cols_part" == "*" ]]; then
        for (( i=0; i<${#col_names[@]}; i++ )); do
            sel_indices+=("$i")
            sel_headers+=("${col_names[$i]}")
        done
    else
        IFS=',' read -ra req_cols <<< "$cols_part"
        for rc in "${req_cols[@]}"; do
            rc="$(echo "$rc" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g")"
            local found=-1
            for (( i=0; i<${#col_names[@]}; i++ )); do
                [[ "${col_names[$i]}" == "$rc" ]] && found=$i && break
            done
            if [[ $found -eq -1 ]]; then
                print_error "Column '$rc' does not exist in '$tname'."
                return 1
            fi
            sel_indices+=("$found")
            sel_headers+=("${col_names[$found]}")
        done
    fi

    local w_idx=-1 w_op="" w_val="" w_type=""
    if [[ -n "$where_part" ]]; then
        local parsed_w
        if parsed_w=$(_parse_where_clause "$where_part"); then
            local wcol
            IFS='|' read -r wcol w_op w_val <<< "$parsed_w"
            for (( i=0; i<${#col_names[@]}; i++ )); do
                [[ "${col_names[$i]}" == "$wcol" ]] && w_idx=$i && w_type="${col_types[$i]}" && break
            done
            if [[ $w_idx -eq -1 ]]; then
                print_error "WHERE column '$wcol' does not exist."
                return 1
            fi
            [[ "$w_type" == "bool" ]] && w_val="${w_val,,}"
        else
            print_error "Invalid WHERE clause syntax."
            return 1
        fi
    fi

    local -a matched=()
    while IFS='|' read -ra fields; do
        if [[ $w_idx -ne -1 ]]; then
            _eval_condition "${fields[$w_idx]}" "$w_op" "$w_val" "$w_type" || continue
        fi
        local -a proj=()
        for idx in "${sel_indices[@]}"; do
            proj+=("${fields[$idx]}")
        done
        local IFS='|'
        matched+=("${proj[*]}")
    done < "$dfile"

    if [[ ${#matched[@]} -eq 0 ]]; then
        print_warning "0 rows returned."
    else
        local IFS='|'
        echo -e "${CYAN}"
        _render_table "${sel_headers[*]}" "${matched[@]}"
        echo -e "${NC}"
        print_info "${#matched[@]} row(s) returned."
    fi
    return 0
}

_sql_insert() {
    local q="$1"
    local tname vals_raw
    tname=$(sed -E 's/^INSERT[[:space:]]+INTO[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$q")
    vals_raw=$(sed -E 's/^INSERT[[:space:]]+INTO[[:space:]]+[a-zA-Z0-9_]+[[:space:]]+VALUES[[:space:]]*\((.+)\)$/\1/I' <<< "$q")

    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"
    if [[ ! -f "$mfile" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi

    local -a col_names=() col_types=() col_pks=() col_fks=() col_extras=()
    while IFS='|' read -r cn ct cpk cfk cextra; do
        col_names+=("$cn")
        col_types+=("$ct")
        col_pks+=("$cpk")
        col_fks+=("$cfk")
        col_extras+=("$cextra")
    done < "$mfile"

    IFS=',' read -ra raw_vals <<< "$vals_raw"
    if [[ ${#raw_vals[@]} -ne ${#col_names[@]} ]]; then
        print_error "Column count mismatch: '$tname' expects ${#col_names[@]} values, got ${#raw_vals[@]}."
        return 1
    fi

    local -a clean_vals=()
    for (( i=0; i<${#raw_vals[@]}; i++ )); do
        local v
        v="$(echo "${raw_vals[$i]}" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")"
        if [[ "${col_extras[$i]}" == *"AUTO_INCREMENT"* && ( "${v^^}" == "AUTO" || "${v^^}" == "NULL" || -z "$v" ) ]]; then
            local max_id=0
            if [[ -s "$dfile" ]]; then
                max_id=$(awk -F'|' -v idx="$((i+1))" '$idx+0 > m {m=$idx+0} END {print m+0}' "$dfile")
            fi
            v=$((max_id + 1))
        fi
        validate_value_by_type "$v" "${col_types[$i]}" || return 1
        if [[ "${col_extras[$i]}" == *"UNIQUE"* && -s "$dfile" ]]; then
            local u_exists
            u_exists=$(awk -F'|' -v idx="$((i+1))" -v val="$v" '$idx == val {print "1"; exit}' "$dfile")
            if [[ "$u_exists" == "1" ]]; then
                print_error "UNIQUE constraint violation: '$v' already exists in '${col_names[$i]}'."
                return 1
            fi
        fi
        [[ "${col_types[$i]}" == "bool" ]] && v="${v,,}"

        if [[ "${col_pks[$i]}" == "pk" && -s "$dfile" ]]; then
            local col_pos=$((i + 1))
            local exists
            exists=$(awk -F'|' -v idx="$col_pos" -v val="$v" '$idx == val {print "1"; exit}' "$dfile")
            if [[ "$exists" == "1" ]]; then
                print_error "Primary Key violation: '$v' already exists in '${col_names[$i]}'."
                return 1
            fi
        fi

        _check_foreign_key "$v" "${col_fks[$i]}" || return 1
        clean_vals+=("$v")
    done

    local IFS='|'
    echo "${clean_vals[*]}" >> "$dfile"
    _rebuild_table_indexes "$tname"
    _fire_triggers "INSERT" "$tname"
    log_wal "DML" "SQL_INSERT" "Inserted 1 row into '$tname' via SQL"
    print_success "1 row inserted into '$tname'."
    return 0
}

_sql_update() {
    local q="$1"
    local tname set_part where_part
    tname=$(sed -E 's/^UPDATE[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$q")
    set_part=$(sed -E 's/^UPDATE[[:space:]]+[a-zA-Z0-9_]+[[:space:]]+SET[[:space:]]+(.+)[[:space:]]+WHERE[[:space:]]+.*/\1/I' <<< "$q")
    where_part=$(sed -E 's/.*WHERE[[:space:]]+(.+)$/\1/I' <<< "$q")

    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"
    if [[ ! -f "$mfile" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi

    if [[ ! "$set_part" =~ ^([a-zA-Z0-9_]+)[[:space:]]*=[[:space:]]*(.+)$ ]]; then
        print_error "Invalid SET syntax."
        return 1
    fi
    local scol="${BASH_REMATCH[1]}"
    local sval
    sval="$(echo "${BASH_REMATCH[2]}" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")"

    if [[ ! "$where_part" =~ ^([a-zA-Z0-9_]+)[[:space:]]*=[[:space:]]*(.+)$ ]]; then
        print_error "SQL UPDATE requires 'WHERE col = val'."
        return 1
    fi
    local wcol="${BASH_REMATCH[1]}"
    local wval
    wval="$(echo "${BASH_REMATCH[2]}" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")"

    local -a col_names=() col_types=() col_pks=() col_fks=()
    while IFS='|' read -r cn ct cpk cfk; do
        col_names+=("$cn")
        col_types+=("$ct")
        col_pks+=("$cpk")
        col_fks+=("$cfk")
    done < "$mfile"

    local s_idx=-1 w_idx=-1
    for (( i=0; i<${#col_names[@]}; i++ )); do
        [[ "${col_names[$i]}" == "$scol" ]] && s_idx=$i
        [[ "${col_names[$i]}" == "$wcol" ]] && w_idx=$i
    done

    if [[ $s_idx -eq -1 || $w_idx -eq -1 ]]; then
        print_error "Column '$scol' or '$wcol' not found."
        return 1
    fi

    validate_value_by_type "$sval" "${col_types[$s_idx]}" || return 1
    [[ "${col_types[$s_idx]}" == "bool" ]] && sval="${sval,,}"
    _check_foreign_key "$sval" "${col_fks[$s_idx]}" || return 1

    local updated=0
    local tmp="${dfile}.tmp"
    : > "$tmp"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        IFS='|' read -ra fields <<< "$line"
        if [[ "${fields[$w_idx]}" == "$wval" ]]; then
            if [[ "${col_pks[$s_idx]}" == "pk" && "$sval" != "${fields[$s_idx]}" ]]; then
                if _is_pk_referenced "$tname" "$scol" "${fields[$s_idx]}"; then
                    rm -f "$tmp"
                    return 1
                fi
                local exists
                exists=$(awk -F'|' -v idx="$((s_idx+1))" -v v="$sval" '$idx == v {print "1"; exit}' "$dfile")
                if [[ "$exists" == "1" ]]; then
                    print_error "Primary Key violation: '$sval' already exists."
                    rm -f "$tmp"
                    return 1
                fi
            fi
            fields[$s_idx]="$sval"
            ((updated++))
        fi
        local IFS='|'
        echo "${fields[*]}" >> "$tmp"
    done < "$dfile"

    mv "$tmp" "$dfile"
    _rebuild_table_indexes "$tname"
    log_wal "DML" "SQL_UPDATE" "Updated $updated row(s) in '$tname' via SQL"
    print_success "$updated row(s) updated in '$tname'."
    return 0
}

_sql_delete() {
    local q="$1"
    local tname where_part
    tname=$(sed -E 's/^DELETE[[:space:]]+FROM[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$q")
    where_part=$(sed -E 's/.*WHERE[[:space:]]+(.+)$/\1/I' <<< "$q")

    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"
    if [[ ! -f "$mfile" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi

    if [[ ! "$where_part" =~ ^([a-zA-Z0-9_]+)[[:space:]]*(=|!=|>=|<=|>|<)[[:space:]]*(.+)$ ]]; then
        print_error "Invalid WHERE clause."
        return 1
    fi
    local wcol="${BASH_REMATCH[1]}"
    local wop="${BASH_REMATCH[2]}"
    local wval
    wval="$(echo "${BASH_REMATCH[3]}" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")"

    local -a col_names=() col_types=()
    local w_idx=-1 w_type="" pk_idx=-1 pk_name="" idx=0
    while IFS='|' read -r cn ct cpk cfk; do
        col_names+=("$cn")
        col_types+=("$ct")
        [[ "$cn" == "$wcol" ]] && w_idx=$idx && w_type="$ct"
        [[ "$cpk" == "pk" ]] && pk_idx=$idx && pk_name="$cn"
        ((idx++))
    done < "$mfile"

    if [[ $w_idx -eq -1 ]]; then
        print_error "Column '$wcol' does not exist."
        return 1
    fi

    local deleted=0
    local tmp="${dfile}.tmp"
    : > "$tmp"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        IFS='|' read -ra fields <<< "$line"
        if _eval_condition "${fields[$w_idx]}" "$wop" "$wval" "$w_type"; then
            if [[ $pk_idx -ne -1 ]] && _is_pk_referenced "$tname" "$pk_name" "${fields[$pk_idx]}"; then
                rm -f "$tmp"
                return 1
            fi
            ((deleted++))
        else
            echo "$line" >> "$tmp"
        fi
    done < "$dfile"

    mv "$tmp" "$dfile"
    _rebuild_table_indexes "$tname"
    _fire_triggers "DELETE" "$tname"
    log_wal "DML" "SQL_DELETE" "Deleted $deleted row(s) from '$tname' via SQL"
    print_success "$deleted row(s) deleted from '$tname'."
    return 0
}

_sql_alter() {
    local q="$1"
    local tname
    tname=$(awk '{print $3}' <<< "$q")
    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"

    if [[ ! -f "$mfile" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi

    local -a col_names=() col_types=() col_pks=() col_fks=()
    while IFS='|' read -r cn ct cpk cfk; do
        col_names+=("$cn")
        col_types+=("$ct")
        col_pks+=("$cpk")
        col_fks+=("$cfk")
    done < "$mfile"

    # RENAME COLUMN old TO new
    if [[ "${q^^}" =~ RENAME[[:space:]]+COLUMN[[:space:]]+([A-Z0-9_]+)[[:space:]]+TO[[:space:]]+([A-Z0-9_]+)$ ]]; then
        local old_c new_c
        old_c=$(awk '{print $6}' <<< "$q")
        new_c=$(awk '{print $8}' <<< "$q")
        is_valid_name "$new_c" || return 1

        local idx=-1
        for (( i=0; i<${#col_names[@]}; i++ )); do
            [[ "${col_names[$i]}" == "$old_c" ]] && idx=$i
            if [[ "${col_names[$i],,}" == "${new_c,,}" ]]; then
                print_error "Column '$new_c' already exists."
                return 1
            fi
        done
        [[ $idx -eq -1 ]] && print_error "Column '$old_c' not found." && return 1

        col_names[$idx]="$new_c"
        : > "$mfile"
        for (( i=0; i<${#col_names[@]}; i++ )); do
            echo "${col_names[$i]}|${col_types[$i]}|${col_pks[$i]}|${col_fks[$i]}" >> "$mfile"
        done
        for om in "$CURRENT_DB_PATH"/*.meta; do
            [[ "$om" == "$mfile" || ! -f "$om" ]] && continue
            sed -i "s/|${tname}\.${old_c}$/|${tname}.${new_c}/g" "$om"
        done
        log_wal "DDL" "SQL_ALTER_RENAME" "$tname: '$old_c' -> '$new_c'"
        print_success "Renamed column '$old_c' to '$new_c'."
        return 0
    fi

    # MODIFY COLUMN col new_type
    if [[ "${q^^}" =~ MODIFY[[:space:]]+COLUMN[[:space:]]+([A-Z0-9_]+)[[:space:]]+(INT|STR|FLOAT|BOOL|DATE|EMAIL)$ ]]; then
        local target_c new_t
        target_c=$(awk '{print $6}' <<< "$q")
        new_t=$(awk '{print tolower($7)}' <<< "$q")

        local idx=-1
        for (( i=0; i<${#col_names[@]}; i++ )); do
            [[ "${col_names[$i]}" == "$target_c" ]] && idx=$i && break
        done
        [[ $idx -eq -1 ]] && print_error "Column '$target_c' not found." && return 1

        if [[ -s "$dfile" ]]; then
            local rn=0
            while IFS= read -r line; do
                ((rn++))
                [[ -z "$line" ]] && continue
                IFS='|' read -ra fields <<< "$line"
                if ! validate_value_by_type "${fields[$idx]}" "$new_t" >/dev/null 2>&1; then
                    print_error "Type Conversion Rejected at Row #$rn: '${fields[$idx]}' is incompatible with '$new_t'."
                    return 1
                fi
            done < "$dfile"
        fi

        col_types[$idx]="$new_t"
        : > "$mfile"
        for (( i=0; i<${#col_names[@]}; i++ )); do
            echo "${col_names[$i]}|${col_types[$i]}|${col_pks[$i]}|${col_fks[$i]}" >> "$mfile"
        done
        log_wal "DDL" "SQL_ALTER_MODIFY" "$tname.$target_c -> $new_t"
        print_success "Modified '$target_c' data type to '$new_t'."
        return 0
    fi

    # ADD COLUMN col type [DEFAULT val]
    if [[ "${q^^}" =~ ADD[[:space:]]+COLUMN[[:space:]]+([A-Z0-9_]+)[[:space:]]+(INT|STR|FLOAT|BOOL|DATE|EMAIL)([[:space:]]+DEFAULT[[:space:]]+(.+))?$ ]]; then
        local new_c new_t def_v=""
        new_c=$(awk '{print $6}' <<< "$q")
        new_t=$(awk '{print tolower($7)}' <<< "$q")
        is_valid_name "$new_c" || return 1

        for cn in "${col_names[@]}"; do
            [[ "${cn,,}" == "${new_c,,}" ]] && print_error "Column '$new_c' already exists." && return 1
        done

        if [[ "${q^^}" =~ DEFAULT[[:space:]]+ ]]; then
            def_v=$(sed -E "s/.*DEFAULT[[:space:]]+(.+)$/\1/I" <<< "$q" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g; s/^['\"]|['\"]$//g")
        fi

        if [[ -s "$dfile" ]]; then
            if [[ -z "$def_v" ]]; then
                print_error "Table '$tname' has existing rows. Specify 'DEFAULT <value>'."
                return 1
            fi
            validate_value_by_type "$def_v" "$new_t" || return 1
            [[ "$new_t" == "bool" ]] && def_v="${def_v,,}"
            local tmp="${dfile}.tmp"
            : > "$tmp"
            while IFS= read -r line; do
                [[ -z "$line" ]] && continue
                echo "${line}|${def_v}" >> "$tmp"
            done < "$dfile"
            mv "$tmp" "$dfile"
        fi

        echo "${new_c}|${new_t}||" >> "$mfile"
        log_wal "DDL" "SQL_ALTER_ADD" "$tname: added '$new_c' ($new_t)"
        print_success "Added column '$new_c' ($new_t) to '$tname'."
        return 0
    fi

    print_error "Unsupported ALTER TABLE syntax."
    return 1
}

_sql_create() {
    local q="$1"
    local tname defs
    tname=$(sed -E 's/^CREATE[[:space:]]+TABLE[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$q")
    defs=$(sed -E 's/^CREATE[[:space:]]+TABLE[[:space:]]+[a-zA-Z0-9_]+[[:space:]]*\((.+)\)$/\1/I' <<< "$q")

    is_valid_name "$tname" || return 1
    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"
    if [[ -f "$mfile" ]]; then
        print_error "Table '$tname' already exists."
        return 1
    fi

    IFS=',' read -ra col_defs <<< "$defs"
    local -a lines=()
    local pk_count=0

    for cd in "${col_defs[@]}"; do
        cd="$(echo "$cd" | sed -E "s/^[[:space:]]+|[[:space:]]+$//g")"
        read -ra tokens <<< "$cd"
        local cname="${tokens[0]}"
        local ctype="${tokens[1],,}"
        local is_pk="" fk_ref=""

        is_valid_name "$cname" || return 1
        if [[ ! "$ctype" =~ ^(int|str|float|bool|date|email)$ ]]; then
            print_error "Invalid type '$ctype' for column '$cname'."
            return 1
        fi

        local extra_flags=""
        for (( k=2; k<${#tokens[@]}; k++ )); do
            local tok="${tokens[$k]^^}"
            if [[ "$tok" == "PK" || "$tok" == "PRIMARY" ]]; then
                is_pk="pk"
                ((pk_count++))
            elif [[ "$tok" == "FK" || "$tok" == "REFERENCES" ]]; then
                fk_ref="${tokens[$((k+1))]}"
            elif [[ "$tok" == "AUTO_INCREMENT" ]]; then
                extra_flags="${extra_flags:+$extra_flags,}AUTO_INCREMENT"
            elif [[ "$tok" == "UNIQUE" ]]; then
                extra_flags="${extra_flags:+$extra_flags,}UNIQUE"
            fi
        done

        lines+=("${cname}|${ctype}|${is_pk}|${fk_ref}|${extra_flags}")
    done

    if [[ $pk_count -ne 1 ]]; then
        print_error "CREATE TABLE requires exactly 1 Primary Key (PK)."
        return 1
    fi

    : > "$mfile"
    for l in "${lines[@]}"; do
        echo "$l" >> "$mfile"
    done
    : > "$dfile"
    log_wal "DDL" "SQL_CREATE" "Created table '$tname' via SQL"
    print_success "Table '$tname' created via SQL."
    return 0
}
