#!/usr/bin/env bash

# ==============================================================================
# 1. GROUP BY AGGREGATION ENGINE
# ==============================================================================
_sql_group_by() {
    local q="$1"
    local select_part tname where_part="" group_col
    select_part=$(sed -E 's/^SELECT[[:space:]]+(.+)[[:space:]]+FROM[[:space:]]+.*/\1/I' <<< "$q" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')
    tname=$(sed -E 's/.*FROM[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$q")
    group_col=$(sed -E 's/.*GROUP[[:space:]]+BY[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$q")

    if [[ "${q^^}" =~ [[:space:]]WHERE[[:space:]] ]]; then
        where_part=$(sed -E 's/.*WHERE[[:space:]]+(.+)[[:space:]]+GROUP[[:space:]]+BY.*/\1/I' <<< "$q")
    fi

    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"
    if [[ ! -f "$mfile" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi

    local -a col_names=() col_types=()
    while IFS='|' read -r cn ct cpk cfk cextra; do
        col_names+=("$cn")
        col_types+=("$ct")
    done < "$mfile"

    local g_idx=-1
    for (( i=0; i<${#col_names[@]}; i++ )); do
        [[ "${col_names[$i]}" == "$group_col" ]] && g_idx=$i && break
    done
    if [[ $g_idx -eq -1 ]]; then
        print_error "GROUP BY column '$group_col' does not exist in '$tname'."
        return 1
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
        fi
    fi

    IFS=',' read -ra items <<< "$select_part"
    local -a hdrs=() fn_list=() col_idx_list=()
    for item in "${items[@]}"; do
        item="$(echo "$item" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
        if [[ "$item" == "$group_col" ]]; then
            hdrs+=("$group_col")
            fn_list+=("GROUP")
            col_idx_list+=("$((g_idx + 1))")
        elif [[ "${item^^}" =~ ^(COUNT|SUM|AVG|MIN|MAX)\(([A-Z0-9_*]+)\)$ ]]; then
            local fn="${BASH_REMATCH[1]}"
            local target_c
            target_c=$(sed -E 's/^[a-zA-Z]+\(([a-zA-Z0-9_*]+)\)$/\1/' <<< "$item")
            hdrs+=("${fn}(${target_c})")
            fn_list+=("$fn")
            if [[ "$target_c" == "*" ]]; then
                col_idx_list+=("0")
            else
                local tidx=-1
                for (( i=0; i<${#col_names[@]}; i++ )); do
                    [[ "${col_names[$i]}" == "$target_c" ]] && tidx=$((i + 1)) && break
                done
                if [[ $tidx -eq -1 ]]; then
                    print_error "Column '$target_c' not found."
                    return 1
                fi
                col_idx_list+=("$tidx")
            fi
        else
            print_error "Invalid SELECT item '$item' in GROUP BY query."
            return 1
        fi
    done

    local filtered_tmp
    filtered_tmp="$(mktemp)"
    if [[ -s "$dfile" ]]; then
        while IFS='|' read -ra fields; do
            if [[ $w_idx -ne -1 ]]; then
                _eval_condition "${fields[$w_idx]}" "$w_op" "$w_val" "$w_type" || continue
            fi
            (IFS='|'; echo "${fields[*]}") >> "$filtered_tmp"
        done < "$dfile"
    fi

    if [[ ! -s "$filtered_tmp" ]]; then
        rm -f "$filtered_tmp"
        print_warning "0 rows returned."
        return 0
    fi

    local fn_spec="${fn_list[*]}"
    local idx_spec="${col_idx_list[*]}"
    mapfile -t out_rows < <(awk -F'|' -v g="$((g_idx + 1))" -v fns="$fn_spec" -v idxs="$idx_spec" '
        BEGIN {
            nf = split(fns, fn_arr, " ");
            split(idxs, idx_arr, " ");
        }
        {
            k = $g;
            if (!(k in seen)) { seen[k] = 1; order[++n_keys] = k; }
            cnt[k]++;
            for (i = 1; i <= nf; i++) {
                if (fn_arr[i] == "GROUP" || fn_arr[i] == "COUNT") continue;
                c = idx_arr[i];
                val = $c + 0;
                key = k SUBSEP i;
                sum[key] += val;
                if (!(key in has_mm)) { minv[key] = val; maxv[key] = val; has_mm[key] = 1; }
                else {
                    if (val < minv[key]) minv[key] = val;
                    if (val > maxv[key]) maxv[key] = val;
                }
            }
        }
        END {
            for (r = 1; r <= n_keys; r++) {
                k = order[r];
                line = "";
                for (i = 1; i <= nf; i++) {
                    if (i > 1) line = line "|";
                    key = k SUBSEP i;
                    if (fn_arr[i] == "GROUP") line = line k;
                    else if (fn_arr[i] == "COUNT") line = line cnt[k];
                    else if (fn_arr[i] == "SUM") line = line sprintf("%.2f", sum[key]);
                    else if (fn_arr[i] == "AVG") line = line sprintf("%.2f", sum[key] / cnt[k]);
                    else if (fn_arr[i] == "MIN") line = line minv[key];
                    else if (fn_arr[i] == "MAX") line = line maxv[key];
                }
                print line;
            }
        }
    ' "$filtered_tmp")
    rm -f "$filtered_tmp"

    local hdr_str
    hdr_str=$(IFS='|'; echo "${hdrs[*]}")
    echo -e "${CYAN}"
    _render_table "$hdr_str" "${out_rows[@]}"
    echo -e "${NC}"
    return 0
}

# ==============================================================================
# 2. SELECT ENHANCEMENTS: DISTINCT / ORDER BY / LIMIT
# ==============================================================================
_sql_select_extended() {
    local q="$1"
    local is_distinct=0 order_col="" order_dir="ASC" limit_num=""
    local base_q="$q"

    if [[ "${base_q^^}" =~ [[:space:]]LIMIT[[:space:]]+([0-9]+)$ ]]; then
        limit_num="${BASH_REMATCH[1]}"
        base_q=$(sed -E 's/[[:space:]]+LIMIT[[:space:]]+[0-9]+$//I' <<< "$base_q")
    fi

    if [[ "${base_q^^}" =~ [[:space:]]ORDER[[:space:]]+BY[[:space:]]+([A-Z0-9_]+)([[:space:]]+(ASC|DESC))?$ ]]; then
        order_col=$(sed -E 's/.*ORDER[[:space:]]+BY[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$base_q")
        [[ "${base_q^^}" =~ [[:space:]]DESC$ ]] && order_dir="DESC"
        base_q=$(sed -E 's/[[:space:]]+ORDER[[:space:]]+BY[[:space:]]+[a-zA-Z0-9_]+([[:space:]]+(ASC|DESC))?$//I' <<< "$base_q")
    fi

    if [[ "${base_q^^}" =~ ^SELECT[[:space:]]+DISTINCT[[:space:]]+ ]]; then
        is_distinct=1
        base_q=$(sed -E 's/^SELECT[[:space:]]+DISTINCT[[:space:]]+/SELECT /I' <<< "$base_q")
    fi

    local cols_part tname where_part=""
    cols_part=$(sed -E 's/^SELECT[[:space:]]+(.+)[[:space:]]+FROM[[:space:]]+.*/\1/I' <<< "$base_q" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')
    tname=$(sed -E 's/.*FROM[[:space:]]+([a-zA-Z0-9_]+).*/\1/I' <<< "$base_q")

    if [[ "${base_q^^}" =~ [[:space:]]WHERE[[:space:]] ]]; then
        where_part=$(sed -E 's/.*WHERE[[:space:]]+(.+)$/\1/I' <<< "$base_q")
    fi

    local mfile="$CURRENT_DB_PATH/${tname}.meta"
    local dfile="$CURRENT_DB_PATH/${tname}.data"
    if [[ ! -f "$mfile" ]]; then
        print_error "Table '$tname' does not exist."
        return 1
    fi
    if [[ ! -s "$dfile" ]]; then
        print_warning "Table '$tname' is empty (0 rows)."
        return 0
    fi

    local -a col_names=() col_types=()
    while IFS='|' read -r cn ct cpk cfk cextra; do
        col_names+=("$cn")
        col_types+=("$ct")
    done < "$mfile"

    local -a sel_indices=() sel_headers=() sel_types=()
    if [[ "$cols_part" == "*" ]]; then
        for (( i=0; i<${#col_names[@]}; i++ )); do
            sel_indices+=("$i")
            sel_headers+=("${col_names[$i]}")
            sel_types+=("${col_types[$i]}")
        done
    else
        IFS=',' read -ra req_cols <<< "$cols_part"
        for rc in "${req_cols[@]}"; do
            rc="$(echo "$rc" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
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
            sel_types+=("${col_types[$found]}")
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
        return 0
    fi

    local pipe_tmp
    pipe_tmp="$(mktemp)"
    printf "%s\n" "${matched[@]}" > "$pipe_tmp"

    if [[ $is_distinct -eq 1 ]]; then
        awk '!seen[$0]++' "$pipe_tmp" > "${pipe_tmp}.d" && mv "${pipe_tmp}.d" "$pipe_tmp"
    fi

    if [[ -n "$order_col" ]]; then
        local ord_pos=0 ord_type="str"
        for (( i=0; i<${#sel_headers[@]}; i++ )); do
            if [[ "${sel_headers[$i]}" == "$order_col" ]]; then
                ord_pos=$((i + 1))
                ord_type="${sel_types[$i]}"
                break
            fi
        done
        if [[ $ord_pos -eq 0 ]]; then
            rm -f "$pipe_tmp"
            print_error "ORDER BY column '$order_col' must be in the selected columns."
            return 1
        fi
        local sort_flags="-t| -k${ord_pos},${ord_pos}"
        [[ "$ord_type" == "int" || "$ord_type" == "float" ]] && sort_flags+=" -n"
        [[ "$order_dir" == "DESC" ]] && sort_flags+=" -r"
        # shellcheck disable=SC2086
        sort $sort_flags "$pipe_tmp" > "${pipe_tmp}.s" && mv "${pipe_tmp}.s" "$pipe_tmp"
    fi

    if [[ -n "$limit_num" ]]; then
        head -n "$limit_num" "$pipe_tmp" > "${pipe_tmp}.l" && mv "${pipe_tmp}.l" "$pipe_tmp"
    fi

    mapfile -t final_rows < "$pipe_tmp"
    rm -f "$pipe_tmp"

    local hdr_str
    hdr_str=$(IFS='|'; echo "${sel_headers[*]}")
    echo -e "${CYAN}"
    _render_table "$hdr_str" "${final_rows[@]}"
    echo -e "${NC}"
    print_info "${#final_rows[@]} row(s) returned."
    return 0
}

# ==============================================================================
# 3. DATABASE SQL DUMP & SOURCE (mysqldump / pg_dump style)
# ==============================================================================
_sql_dump_database() {
    local out_path="$1"
    mapfile -t mfiles < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)
    if [[ ${#mfiles[@]} -eq 0 ]]; then
        print_warning "Database '$CURRENT_DB' has no tables to dump."
        return 1
    fi

    {
        echo "-- Bash-Shell-Script-DBMS SQL Dump"
        echo "-- Database: $CURRENT_DB | Date: $(date '+%Y-%m-%d %H:%M:%S')"
        echo ""
        for mf in "${mfiles[@]}"; do
            local tn
            tn="$(basename "$mf" .meta)"
            local -a col_defs=() col_types=()
            while IFS='|' read -r cn ct cpk cfk cextra; do
                local def="$cn $ct"
                [[ "$cpk" == "pk" ]] && def+=" PK"
                [[ "$cextra" == *"AUTO_INCREMENT"* ]] && def+=" AUTO_INCREMENT"
                [[ "$cextra" == *"UNIQUE"* ]] && def+=" UNIQUE"
                [[ -n "$cfk" ]] && def+=" FK $cfk"
                col_defs+=("$def")
                col_types+=("$ct")
            done < "$mf"

            local joined=""
            for (( i=0; i<${#col_defs[@]}; i++ )); do
                [[ $i -gt 0 ]] && joined+=", "
                joined+="${col_defs[$i]}"
            done
            echo "CREATE TABLE $tn ($joined);"

            local df="$CURRENT_DB_PATH/${tn}.data"
            if [[ -s "$df" ]]; then
                while IFS='|' read -ra vals; do
                    local vstr=""
                    for (( i=0; i<${#vals[@]}; i++ )); do
                        [[ $i -gt 0 ]] && vstr+=", "
                        if [[ "${col_types[$i]}" == "int" || "${col_types[$i]}" == "float" || "${col_types[$i]}" == "bool" ]]; then
                            vstr+="${vals[$i]}"
                        else
                            vstr+="'${vals[$i]}'"
                        fi
                    done
                    echo "INSERT INTO $tn VALUES ($vstr);"
                done < "$df"
            fi
            echo ""
        done
    } > "$out_path"

    log_wal "IO" "DUMP_DB" "Dumped database '$CURRENT_DB' to '$out_path'"
    print_success "Database '$CURRENT_DB' dumped to '$out_path'."
    return 0
}

_sql_source_file() {
    local in_path="$1"
    if [[ ! -f "$in_path" ]]; then
        print_error "SQL script '$in_path' not found."
        return 1
    fi
    local executed=0
    while IFS= read -r line; do
        line="$(echo "$line" | sed -E 's/\r$//; s/^[[:space:]]+|[[:space:]]+$//g')"
        [[ -z "$line" || "$line" == --* ]] && continue
        line="${line%;}"
        _execute_sql_statement "$line" >/dev/null || return 1
        ((executed++))
    done < "$in_path"

    log_wal "IO" "SOURCE_SQL" "Executed $executed statements from '$in_path'"
    print_success "Executed $executed SQL statement(s) from '$in_path'."
    return 0
}

# ==============================================================================
# 4. TRIGGERS ENGINE (CREATE TRIGGER / DROP TRIGGER / SHOW TRIGGERS)
# ==============================================================================
_sql_create_trigger() {
    local trg_name="$1" event="$2" tname="$3" action_sql="$4"
    local trg_file="$CURRENT_DB_PATH/.triggers"
    is_valid_name "$trg_name" || return 1
    if [[ ! -f "$CURRENT_DB_PATH/${tname}.meta" ]]; then
        print_error "Target table '$tname' does not exist."
        return 1
    fi
    touch "$trg_file"
    grep -v "^${trg_name}|" "$trg_file" > "${trg_file}.tmp" 2>/dev/null || true
    echo "${trg_name}|${event^^}|${tname}|${action_sql}" >> "${trg_file}.tmp"
    mv "${trg_file}.tmp" "$trg_file"
    log_wal "DDL" "CREATE_TRIGGER" "Created trigger '$trg_name' AFTER ${event^^} ON $tname"
    print_success "Trigger '$trg_name' created."
    return 0
}

_sql_drop_trigger() {
    local trg_name="$1"
    local trg_file="$CURRENT_DB_PATH/.triggers"
    if [[ ! -f "$trg_file" ]] || ! grep -q "^${trg_name}|" "$trg_file"; then
        print_error "Trigger '$trg_name' does not exist."
        return 1
    fi
    grep -v "^${trg_name}|" "$trg_file" > "${trg_file}.tmp" 2>/dev/null || true
    mv "${trg_file}.tmp" "$trg_file"
    log_wal "DDL" "DROP_TRIGGER" "Dropped trigger '$trg_name'"
    print_success "Trigger '$trg_name' dropped."
    return 0
}

_sql_show_triggers() {
    local trg_file="$CURRENT_DB_PATH/.triggers"
    if [[ ! -s "$trg_file" ]]; then
        print_warning "No triggers defined in '$CURRENT_DB'."
        return 0
    fi
    local -a trows=()
    while IFS='|' read -r tn ev tbl act; do
        [[ -n "$tn" ]] && trows+=("${tn}|AFTER ${ev}|${tbl}|${act}")
    done < "$trg_file"
    echo -e "${CYAN}"
    _render_table "Trigger|Event|Table|Action" "${trows[@]}"
    echo -e "${NC}"
    return 0
}

_fire_triggers() {
    local event="$1" tname="$2"
    local trg_file="$CURRENT_DB_PATH/.triggers"
    [[ ! -s "$trg_file" ]] && return 0
    while IFS='|' read -r tn ev tbl act; do
        if [[ "$ev" == "${event^^}" && "$tbl" == "$tname" && -n "$act" ]]; then
            _execute_sql_statement "$act" >/dev/null 2>&1 || true
        fi
    done < "$trg_file"
}
