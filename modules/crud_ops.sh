#!/usr/bin/env bash

_choose_table() {
    local prompt_title="$1"
    print_header "DB: [$CURRENT_DB] > $prompt_title"

    mapfile -t meta_files < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)
    if [[ ${#meta_files[@]} -eq 0 ]]; then
        print_warning "No tables available in '$CURRENT_DB'. Create a table first."
        pause_screen
        return 1
    fi

    echo -e "${BOLD}Available Tables:${NC}"
    for mf in "${meta_files[@]}"; do
        echo -e "  - ${CYAN}$(basename "$mf" .meta)${NC}"
    done
    echo ""

    while true; do
        read -rp "Enter table name (or 'exit' to cancel): " SELECTED_TABLE
        SELECTED_TABLE="$(echo "$SELECTED_TABLE" | xargs)"
        [[ "${SELECTED_TABLE,,}" == "exit" ]] && return 1

        META_FILE="$CURRENT_DB_PATH/${SELECTED_TABLE}.meta"
        DATA_FILE="$CURRENT_DB_PATH/${SELECTED_TABLE}.data"

        if [[ -z "$SELECTED_TABLE" || ! -f "$META_FILE" ]]; then
            local hint
            hint="$(_find_case_hint "$SELECTED_TABLE" "$CURRENT_DB_PATH" "meta")"
            if [[ -n "$hint" ]]; then
                print_error "Table '$SELECTED_TABLE' does not exist (Case-Sensitive)! Did you mean '$hint'?"
            else
                print_error "Table '$SELECTED_TABLE' does not exist! Try again."
            fi
            continue
        fi
        return 0
    done
}

_render_table() {
    local header_line="$1"
    shift
    local -a rows=("$@")

    {
        echo "$header_line"
        for r in "${rows[@]}"; do
            echo "$r"
        done
    } | awk -F'|' '
    {
        for (i = 1; i <= NF; i++) {
            len = length($i)
            if (len > max_w[i]) max_w[i] = len
            data[NR, i] = $i
        }
        if (NF > max_cols) max_cols = NF
    }
    END {
        sep = "+"
        for (i = 1; i <= max_cols; i++) {
            for (j = 1; j <= max_w[i] + 2; j++) sep = sep "-"
            sep = sep "+"
        }

        print sep
        row_str = "|"
        for (i = 1; i <= max_cols; i++) {
            row_str = row_str sprintf(" %-" max_w[i] "s |", data[1, i])
        }
        print row_str
        print sep

        for (r = 2; r <= NR; r++) {
            row_str = "|"
            for (i = 1; i <= max_cols; i++) {
                row_str = row_str sprintf(" %-" max_w[i] "s |", data[r, i])
            }
            print row_str
        }
        if (NR >= 2) print sep
    }'
}

_eval_condition() {
    local cell="$1"
    local op="$2"
    local target="$3"
    local dtype="$4"

    if [[ "$dtype" == "int" || "$dtype" == "float" ]]; then
        local res
        res=$(awk -v a="$cell" -v op="$op" -v b="$target" 'BEGIN {
            if (op=="=" && a==b) print 1;
            else if (op=="!=" && a!=b) print 1;
            else if (op==">" && a>b) print 1;
            else if (op=="<" && a<b) print 1;
            else if (op==">=" && a>=b) print 1;
            else if (op=="<=" && a<=b) print 1;
            else print 0;
        }')
        [[ "$res" == "1" ]] && return 0 || return 1
    else
        case "$op" in
            "=")  [[ "$cell" == "$target" ]] && return 0 || return 1 ;;
            "!=") [[ "$cell" != "$target" ]] && return 0 || return 1 ;;
            ">")  [[ "$cell" > "$target" ]] && return 0 || return 1 ;;
            "<")  [[ "$cell" < "$target" ]] && return 0 || return 1 ;;
            ">=") [[ "$cell" > "$target" || "$cell" == "$target" ]] && return 0 || return 1 ;;
            "<=") [[ "$cell" < "$target" || "$cell" == "$target" ]] && return 0 || return 1 ;;
            *)    return 1 ;;
        esac
    fi
}

# Validate Foreign Key value exists in parent table
_check_foreign_key() {
    local val="$1"
    local fk_ref="$2"

    [[ -z "$fk_ref" ]] && return 0

    local ref_tbl="${fk_ref%%.*}"
    local ref_col="${fk_ref##*.}"
    local ref_meta="$CURRENT_DB_PATH/${ref_tbl}.meta"
    local ref_data="$CURRENT_DB_PATH/${ref_tbl}.data"

    if [[ -f "$ref_meta" ]]; then
        local ref_col_idx
        ref_col_idx=$(awk -F'|' -v c="$ref_col" '$1==c {print NR; exit}' "$ref_meta")
        local fk_exists=""
        if [[ -s "$ref_data" && -n "$ref_col_idx" ]]; then
            fk_exists=$(awk -F'|' -v idx="$ref_col_idx" -v v="$val" '$idx == v {print "1"; exit}' "$ref_data")
        fi
        if [[ "$fk_exists" != "1" ]]; then
            print_error "Foreign Key violation: '$val' does not exist in parent table '${ref_tbl}.${ref_col}'!"
            return 1
        fi
    fi
    return 0
}

# Check if a parent PK value is referenced by any child table (ON DELETE / ON UPDATE RESTRICT)
_is_pk_referenced() {
    local parent_tbl="$1"
    local pk_col="$2"
    local pk_val="$3"

    for child_meta in "$CURRENT_DB_PATH"/*.meta; do
        [[ -f "$child_meta" ]] || continue
        local child_tbl
        child_tbl="$(basename "$child_meta" .meta)"
        [[ "$child_tbl" == "$parent_tbl" ]] && continue

        local child_col_idx
        child_col_idx=$(awk -F'|' -v target="${parent_tbl}.${pk_col}" '$4==target {print NR; exit}' "$child_meta")
        if [[ -n "$child_col_idx" ]]; then
            local child_data="$CURRENT_DB_PATH/${child_tbl}.data"
            if [[ -s "$child_data" ]]; then
                local in_use
                in_use=$(awk -F'|' -v idx="$child_col_idx" -v v="$pk_val" '$idx == v {print "1"; exit}' "$child_data")
                if [[ "$in_use" == "1" ]]; then
                    print_error "Referential Integrity (RESTRICT): '$parent_tbl.$pk_col = $pk_val' is referenced by table '$child_tbl'!"
                    return 0
                fi
            fi
        fi
    done
    return 1
}

insert_into_table() {
    _choose_table "Insert Into Table" || return

    local -a col_names=() col_types=() col_pks=() col_fks=()
    while IFS='|' read -r cname ctype cpk cfk; do
        col_names+=("$cname")
        col_types+=("$ctype")
        col_pks+=("$cpk")
        col_fks+=("$cfk")
    done < "$META_FILE"

    local num_cols=${#col_names[@]}
    local -a row_values=()

    echo -e "\n${CYAN}--- Insert Record into '$SELECTED_TABLE' (type 'exit' to cancel) ---${NC}"

    for (( i=0; i<num_cols; i++ )); do
        local cname="${col_names[$i]}"
        local ctype="${col_types[$i]}"
        local cpk="${col_pks[$i]}"
        local cfk="${col_fks[$i]}"
        local tags=""
        [[ "$cpk" == "pk" ]] && tags="${tags} [PK]"
        [[ -n "$cfk" ]] && tags="${tags} [FK->${cfk}]"

        local val=""
        while true; do
            read -rp "  Enter $cname ($ctype)${tags}: " val
            val="$(echo "$val" | xargs)"
            [[ "${val,,}" == "exit" ]] && return

            if ! validate_value_by_type "$val" "$ctype"; then
                continue
            fi

            [[ "$ctype" == "bool" ]] && val="${val,,}"

            if [[ "$cpk" == "pk" && -s "$DATA_FILE" ]]; then
                local col_idx=$((i + 1))
                local exists
                exists=$(awk -F'|' -v idx="$col_idx" -v v="$val" '$idx == v {print "1"; exit}' "$DATA_FILE")
                if [[ "$exists" == "1" ]]; then
                    print_error "Primary Key violation: '$val' already exists in column '$cname'!"
                    continue
                fi
            fi

            if ! _check_foreign_key "$val" "$cfk"; then
                continue
            fi

            break
        done

        row_values+=("$val")
    done

    local IFS='|'
    echo "${row_values[*]}" >> "$DATA_FILE"

    log_wal "DML" "INSERT" "Inserted 1 row into '$SELECTED_TABLE'"
    echo ""
    print_success "1 record inserted into '$SELECTED_TABLE'."
    pause_screen
}

select_from_table() {
    _choose_table "Select From Table" || return

    if [[ ! -s "$DATA_FILE" ]]; then
        print_warning "Table '$SELECTED_TABLE' is empty (0 rows)."
        pause_screen
        return
    fi

    local -a col_names=() col_types=()
    while IFS='|' read -r cname ctype cpk cfk; do
        col_names+=("$cname")
        col_types+=("$ctype")
    done < "$META_FILE"

    echo -e "\n${BOLD}Select Mode:${NC}"
    echo -e "  ${CYAN}1.${NC} Select All Records (*)"
    echo -e "  ${CYAN}2.${NC} Select Specific Columns"
    echo -e "  ${CYAN}3.${NC} Select With WHERE Condition"
    read -rp "Choose option [1-3]: " smode

    local -a selected_indices=() selected_headers=()

    if [[ "$smode" == "2" ]]; then
        echo -e "Available columns: ${CYAN}${col_names[*]}${NC}"
        read -rp "Enter column names separated by comma (e.g. id, name): " cols_input
        IFS=',' read -ra req_cols <<< "$cols_input"

        for rc in "${req_cols[@]}"; do
            rc="$(echo "$rc" | xargs)"
            local found=-1
            for (( i=0; i<${#col_names[@]}; i++ )); do
                if [[ "${col_names[$i]}" == "$rc" ]]; then
                    found=$i
                    break
                fi
            done
            if [[ $found -eq -1 ]]; then
                print_error "Column '$rc' does not exist in '$SELECTED_TABLE'."
                pause_screen
                return
            fi
            selected_indices+=("$found")
            selected_headers+=("${col_names[$found]}")
        done
    else
        for (( i=0; i<${#col_names[@]}; i++ )); do
            selected_indices+=("$i")
            selected_headers+=("${col_names[$i]}")
        done
    fi

    local filter_col_idx=-1 filter_op="" filter_val="" filter_type=""

    if [[ "$smode" == "3" ]]; then
        echo -e "Available columns: ${CYAN}${col_names[*]}${NC}"
        read -rp "WHERE column name: " wcol
        wcol="$(echo "$wcol" | xargs)"

        for (( i=0; i<${#col_names[@]}; i++ )); do
            if [[ "${col_names[$i]}" == "$wcol" ]]; then
                filter_col_idx=$i
                filter_type="${col_types[$i]}"
                break
            fi
        done

        if [[ $filter_col_idx -eq -1 ]]; then
            print_error "Column '$wcol' does not exist."
            pause_screen
            return
        fi

        read -rp "Operator (=, !=, >, <, >=, <=): " filter_op
        filter_op="$(echo "$filter_op" | xargs)"
        if [[ ! "$filter_op" =~ ^(=|!=|>|<|>=|<=)$ ]]; then
            print_error "Invalid operator '$filter_op'."
            pause_screen
            return
        fi

        read -rp "Value: " filter_val
        filter_val="$(echo "$filter_val" | xargs)"
        [[ "$filter_type" == "bool" ]] && filter_val="${filter_val,,}"
    elif [[ "$smode" != "1" && "$smode" != "2" ]]; then
        print_error "Invalid select option."
        pause_screen
        return
    fi

    local -a matched_rows=()
    while IFS='|' read -ra fields; do
        local match=1
        if [[ $filter_col_idx -ne -1 ]]; then
            if ! _eval_condition "${fields[$filter_col_idx]}" "$filter_op" "$filter_val" "$filter_type"; then
                match=0
            fi
        fi

        if [[ $match -eq 1 ]]; then
            local -a projected=()
            for idx in "${selected_indices[@]}"; do
                projected+=("${fields[$idx]}")
            done
            local IFS='|'
            matched_rows+=("${projected[*]}")
        fi
    done < "$DATA_FILE"

    echo ""
    if [[ ${#matched_rows[@]} -eq 0 ]]; then
        print_warning "No matching records found."
    else
        local IFS='|'
        local header_str="${selected_headers[*]}"
        echo -e "${CYAN}"
        _render_table "$header_str" "${matched_rows[@]}"
        echo -e "${NC}"
        print_info "${#matched_rows[@]} row(s) returned."
    fi

    pause_screen
}

delete_from_table() {
    _choose_table "Delete From Table" || return

    if [[ ! -s "$DATA_FILE" ]]; then
        print_warning "Table '$SELECTED_TABLE' is already empty (0 rows)."
        pause_screen
        return
    fi

    if ! require_sudo "DELETE FROM '$SELECTED_TABLE'"; then
        pause_screen
        return
    fi

    local -a col_names=() col_types=()
    local pk_idx=-1 pk_name="" pk_type="" idx=0

    while IFS='|' read -r cname ctype cpk cfk; do
        col_names+=("$cname")
        col_types+=("$ctype")
        if [[ "$cpk" == "pk" ]]; then
            pk_idx=$idx
            pk_name="$cname"
            pk_type="$ctype"
        fi
        ((idx++))
    done < "$META_FILE"

    echo -e "\n${BOLD}Delete Mode:${NC}"
    echo -e "  ${CYAN}1.${NC} Delete by Primary Key ($pk_name)"
    echo -e "  ${CYAN}2.${NC} Delete With WHERE Condition"
    read -rp "Choose option [1-2]: " dmode

    local target_col_idx=-1 target_op="=" target_val="" target_type=""

    if [[ "$dmode" == "1" ]]; then
        target_col_idx=$pk_idx
        target_type="$pk_type"
        read -rp "Enter $pk_name value to delete: " target_val
        target_val="$(echo "$target_val" | xargs)"
        [[ "$target_type" == "bool" ]] && target_val="${target_val,,}"
    elif [[ "$dmode" == "2" ]]; then
        echo -e "Available columns: ${CYAN}${col_names[*]}${NC}"
        read -rp "WHERE column name: " wcol
        wcol="$(echo "$wcol" | xargs)"

        for (( i=0; i<${#col_names[@]}; i++ )); do
            if [[ "${col_names[$i]}" == "$wcol" ]]; then
                target_col_idx=$i
                target_type="${col_types[$i]}"
                break
            fi
        done

        if [[ $target_col_idx -eq -1 ]]; then
            print_error "Column '$wcol' does not exist."
            pause_screen
            return
        fi

        read -rp "Operator (=, !=, >, <, >=, <=): " target_op
        target_op="$(echo "$target_op" | xargs)"
        if [[ ! "$target_op" =~ ^(=|!=|>|<|>=|<=)$ ]]; then
            print_error "Invalid operator '$target_op'."
            pause_screen
            return
        fi

        read -rp "Value: " target_val
        target_val="$(echo "$target_val" | xargs)"
        [[ "$target_type" == "bool" ]] && target_val="${target_type,,}"
    else
        print_error "Invalid delete option."
        pause_screen
        return
    fi

    local -a to_delete=() remaining=()
    local blocked=0

    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        IFS='|' read -ra fields <<< "$line"
        if _eval_condition "${fields[$target_col_idx]}" "$target_op" "$target_val" "$target_type"; then
            if [[ $pk_idx -ne -1 ]] && _is_pk_referenced "$SELECTED_TABLE" "$pk_name" "${fields[$pk_idx]}"; then
                blocked=1
                break
            fi
            to_delete+=("$line")
        else
            remaining+=("$line")
        fi
    done < "$DATA_FILE"

    if [[ $blocked -eq 1 ]]; then
        pause_screen
        return
    fi

    if [[ ${#to_delete[@]} -eq 0 ]]; then
        print_warning "No matching records found to delete."
        pause_screen
        return
    fi

    echo -e "\n${YELLOW}Matching record(s) to be deleted (${#to_delete[@]}):${NC}"
    local IFS='|'
    _render_table "${col_names[*]}" "${to_delete[@]}"
    echo ""

    read -rp "Confirm deletion of ${#to_delete[@]} record(s)? (y/n): " confirm
    if [[ "${confirm,,}" == "y" || "${confirm,,}" == "yes" ]]; then
        : > "$DATA_FILE"
        for r in "${remaining[@]}"; do
            echo "$r" >> "$DATA_FILE"
        done
        log_wal "DML" "DELETE" "Deleted ${#to_delete[@]} row(s) from '$SELECTED_TABLE'"
        print_success "${#to_delete[@]} record(s) deleted from '$SELECTED_TABLE'."
    else
        print_info "Delete operation cancelled."
    fi
    pause_screen
}

update_table() {
    _choose_table "Update Table" || return

    if [[ ! -s "$DATA_FILE" ]]; then
        print_warning "Table '$SELECTED_TABLE' is empty (0 rows)."
        pause_screen
        return
    fi

    local -a col_names=() col_types=() col_pks=() col_fks=()
    local pk_idx=-1 pk_name="" idx=0

    while IFS='|' read -r cname ctype cpk cfk; do
        col_names+=("$cname")
        col_types+=("$ctype")
        col_pks+=("$cpk")
        col_fks+=("$cfk")
        if [[ "$cpk" == "pk" ]]; then
            pk_idx=$idx
            pk_name="$cname"
        fi
        ((idx++))
    done < "$META_FILE"

    read -rp "Enter Primary Key ($pk_name) of the record to update: " search_pk
    search_pk="$(echo "$search_pk" | xargs)"

    local target_line="" target_line_num=-1 line_num=0
    while IFS= read -r line; do
        ((line_num++))
        [[ -z "$line" ]] && continue
        IFS='|' read -ra fields <<< "$line"
        if [[ "${fields[$pk_idx]}" == "$search_pk" ]]; then
            target_line="$line"
            target_line_num=$line_num
            break
        fi
    done < "$DATA_FILE"

    if [[ $target_line_num -eq -1 ]]; then
        print_error "No record found with $pk_name = '$search_pk'."
        pause_screen
        return
    fi

    echo -e "\n${CYAN}Current Record:${NC}"
    local IFS='|'
    _render_table "${col_names[*]}" "$target_line"
    echo ""

    echo -e "Available columns: ${CYAN}${col_names[*]}${NC}"
    read -rp "Enter column name to update: " upd_col
    upd_col="$(echo "$upd_col" | xargs)"

    local upd_idx=-1
    for (( i=0; i<${#col_names[@]}; i++ )); do
        if [[ "${col_names[$i]}" == "$upd_col" ]]; then
            upd_idx=$i
            break
        fi
    done

    if [[ $upd_idx -eq -1 ]]; then
        print_error "Column '$upd_col' does not exist."
        pause_screen
        return
    fi

    local upd_type="${col_types[$upd_idx]}"
    local upd_is_pk="${col_pks[$upd_idx]}"
    local upd_fk="${col_fks[$upd_idx]}"

    if [[ "$upd_is_pk" == "pk" ]] && _is_pk_referenced "$SELECTED_TABLE" "$pk_name" "$search_pk"; then
        pause_screen
        return
    fi

    local new_val=""
    while true; do
        read -rp "Enter new value for '$upd_col' ($upd_type) or 'exit': " new_val
        new_val="$(echo "$new_val" | xargs)"
        [[ "${new_val,,}" == "exit" ]] && return

        if ! validate_value_by_type "$new_val" "$upd_type"; then
            continue
        fi

        [[ "$upd_type" == "bool" ]] && new_val="${new_val,,}"

        if [[ "$upd_is_pk" == "pk" && "$new_val" != "$search_pk" ]]; then
            local col_pos=$((upd_idx + 1))
            local exists
            exists=$(awk -F'|' -v idx="$col_pos" -v v="$new_val" '$idx == v {print "1"; exit}' "$DATA_FILE")
            if [[ "$exists" == "1" ]]; then
                print_error "Primary Key violation: '$new_val' already exists!"
                continue
            fi
        fi

        if ! _check_foreign_key "$new_val" "$upd_fk"; then
            continue
        fi

        break
    done

    local temp_file="${DATA_FILE}.tmp"
    : > "$temp_file"
    local cur_num=0
    while IFS= read -r line; do
        ((cur_num++))
        [[ -z "$line" ]] && continue
        if [[ $cur_num -eq $target_line_num ]]; then
            IFS='|' read -ra fields <<< "$line"
            fields[$upd_idx]="$new_val"
            local IFS='|'
            echo "${fields[*]}" >> "$temp_file"
        else
            echo "$line" >> "$temp_file"
        fi
    done < "$DATA_FILE"

    mv "$temp_file" "$DATA_FILE"
    log_wal "DML" "UPDATE" "Updated '$SELECTED_TABLE' ($pk_name=$search_pk, set $upd_col=$new_val)"
    print_success "Record updated successfully ($pk_name = '$search_pk')."
    pause_screen
}

# Multi-Join Engine: Supports INNER JOIN, LEFT JOIN, and RIGHT JOIN
join_tables() {
    print_header "DB: [$CURRENT_DB] > Relational Joins (INNER / LEFT / RIGHT)"

    mapfile -t meta_files < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)
    if [[ ${#meta_files[@]} -lt 2 ]]; then
        print_warning "You need at least 2 tables in '$CURRENT_DB' to perform a JOIN."
        pause_screen
        return
    fi

    echo -e "${BOLD}Available Tables:${NC}"
    for mf in "${meta_files[@]}"; do
        echo -e "  - ${CYAN}$(basename "$mf" .meta)${NC}"
    done
    echo ""

    echo -e "${BOLD}Select Join Type:${NC}"
    echo -e "  ${CYAN}1.${NC} INNER JOIN (Matching rows in both tables)"
    echo -e "  ${CYAN}2.${NC} LEFT JOIN  (All rows from Left table + matching Right or NULL)"
    echo -e "  ${CYAN}3.${NC} RIGHT JOIN (All rows from Right table + matching Left or NULL)"
    read -rp "Choose Join Type [1-3]: " jtype
    if [[ ! "$jtype" =~ ^[1-3]$ ]]; then
        print_error "Invalid Join Type."
        pause_screen
        return
    fi

    read -rp "Enter Left Table name: " t1
    t1="$(echo "$t1" | xargs)"
    read -rp "Enter Right Table name: " t2
    t2="$(echo "$t2" | xargs)"

    local m1="$CURRENT_DB_PATH/${t1}.meta" d1="$CURRENT_DB_PATH/${t1}.data"
    local m2="$CURRENT_DB_PATH/${t2}.meta" d2="$CURRENT_DB_PATH/${t2}.data"

    if [[ ! -f "$m1" || ! -f "$m2" ]]; then
        print_error "One or both tables do not exist!"
        pause_screen
        return
    fi

    local -a cols1=() cols2=()
    while IFS='|' read -r cn ct cpk cfk; do cols1+=("$cn"); done < "$m1"
    while IFS='|' read -r cn ct cpk cfk; do cols2+=("$cn"); done < "$m2"

    echo -e "Columns in ${CYAN}$t1${NC}: ${cols1[*]}"
    read -rp "Join column from '$t1': " c1
    c1="$(echo "$c1" | xargs)"

    echo -e "Columns in ${CYAN}$t2${NC}: ${cols2[*]}"
    read -rp "Join column from '$t2': " c2
    c2="$(echo "$c2" | xargs)"

    local idx1=-1 idx2=-1
    for (( i=0; i<${#cols1[@]}; i++ )); do [[ "${cols1[$i]}" == "$c1" ]] && idx1=$i && break; done
    for (( i=0; i<${#cols2[@]}; i++ )); do [[ "${cols2[$i]}" == "$c2" ]] && idx2=$i && break; done

    if [[ $idx1 -eq -1 || $idx2 -eq -1 ]]; then
        print_error "Invalid join column(s)."
        pause_screen
        return
    fi

    local -a join_headers=()
    for col in "${cols1[@]}"; do join_headers+=("${t1}.${col}"); done
    for col in "${cols2[@]}"; do join_headers+=("${t2}.${col}"); done

    local -a null1=() null2=()
    for (( i=0; i<${#cols1[@]}; i++ )); do null1+=("NULL"); done
    for (( i=0; i<${#cols2[@]}; i++ )); do null2+=("NULL"); done

    local -a joined_rows=()

    if [[ "$jtype" == "1" || "$jtype" == "2" ]]; then
        if [[ -s "$d1" ]]; then
            while IFS='|' read -ra r1; do
                local matched_any=0
                if [[ -s "$d2" ]]; then
                    while IFS='|' read -ra r2; do
                        if [[ "${r1[$idx1]}" == "${r2[$idx2]}" ]]; then
                            local IFS='|'
                            joined_rows+=("${r1[*]}|${r2[*]}")
                            matched_any=1
                        fi
                    done < "$d2"
                fi
                if [[ "$jtype" == "2" && $matched_any -eq 0 ]]; then
                    local IFS='|'
                    joined_rows+=("${r1[*]}|${null2[*]}")
                fi
            done < "$d1"
        fi
    elif [[ "$jtype" == "3" ]]; then
        if [[ -s "$d2" ]]; then
            while IFS='|' read -ra r2; do
                local matched_any=0
                if [[ -s "$d1" ]]; then
                    while IFS='|' read -ra r1; do
                        if [[ "${r1[$idx1]}" == "${r2[$idx2]}" ]]; then
                            local IFS='|'
                            joined_rows+=("${r1[*]}|${r2[*]}")
                            matched_any=1
                        fi
                    done < "$d1"
                fi
                if [[ $matched_any -eq 0 ]]; then
                    local IFS='|'
                    joined_rows+=("${null1[*]}|${r2[*]}")
                fi
            done < "$d2"
        fi
    fi

    echo ""
    if [[ ${#joined_rows[@]} -eq 0 ]]; then
        print_warning "No rows returned for JOIN ($t1.$c1 = $t2.$c2)."
    else
        local IFS='|'
        echo -e "${CYAN}"
        _render_table "${join_headers[*]}" "${joined_rows[@]}"
        echo -e "${NC}"
        print_info "${#joined_rows[@]} row(s) returned."
    fi
    pause_screen
}

# SQL Aggregate Functions Engine: COUNT, SUM, AVG, MIN, MAX
aggregate_table() {
    _choose_table "Table Aggregations & Analytics" || return

    if [[ ! -s "$DATA_FILE" ]]; then
        print_warning "Table '$SELECTED_TABLE' is empty (0 rows)."
        pause_screen
        return
    fi

    local -a col_names=() col_types=()
    while IFS='|' read -r cname ctype cpk cfk; do
        col_names+=("$cname")
        col_types+=("$ctype")
    done < "$META_FILE"

    echo -e "\n${BOLD}Aggregate Function:${NC}"
    echo -e "  ${CYAN}1.${NC} COUNT(*) — Total row count"
    echo -e "  ${CYAN}2.${NC} SUM(col) — Sum of numeric column"
    echo -e "  ${CYAN}3.${NC} AVG(col) — Average of numeric column"
    echo -e "  ${CYAN}4.${NC} MIN(col) — Minimum value"
    echo -e "  ${CYAN}5.${NC} MAX(col) — Maximum value"
    read -rp "Choose function [1-5]: " agg_choice

    if [[ "$agg_choice" == "1" ]]; then
        local total
        total=$(wc -l < "$DATA_FILE")
        echo -e "${CYAN}"
        _render_table "COUNT(*)" "$total"
        echo -e "${NC}"
        pause_screen
        return
    fi

    if [[ ! "$agg_choice" =~ ^[2-5]$ ]]; then
        print_error "Invalid aggregate option."
        pause_screen
        return
    fi

    echo -e "Available columns: ${CYAN}${col_names[*]}${NC}"
    read -rp "Enter target column name: " target_col
    target_col="$(echo "$target_col" | xargs)"

    local c_idx=-1 c_type=""
    for (( i=0; i<${#col_names[@]}; i++ )); do
        if [[ "${col_names[$i]}" == "$target_col" ]]; then
            c_idx=$i
            c_type="${col_types[$i]}"
            break
        fi
    done

    if [[ $c_idx -eq -1 ]]; then
        print_error "Column '$target_col' does not exist."
        pause_screen
        return
    fi

    if [[ ("$agg_choice" == "2" || "$agg_choice" == "3") && "$c_type" != "int" && "$c_type" != "float" ]]; then
        print_error "SUM and AVG require a numeric column ('int' or 'float'). '$target_col' is '$c_type'."
        pause_screen
        return
    fi

    local awk_col=$((c_idx + 1))
    local fn_label="" result=""
    case "$agg_choice" in
        2)
            fn_label="SUM($target_col)"
            result=$(awk -F'|' -v idx="$awk_col" '{s+=$idx} END {printf "%.2f", s}' "$DATA_FILE")
            ;;
        3)
            fn_label="AVG($target_col)"
            result=$(awk -F'|' -v idx="$awk_col" '{s+=$idx; n++} END {if(n>0) printf "%.2f", s/n; else print 0}' "$DATA_FILE")
            ;;
        4)
            fn_label="MIN($target_col)"
            result=$(awk -F'|' -v idx="$awk_col" 'NR==1 || $idx < m {m=$idx} END {print m}' "$DATA_FILE")
            ;;
        5)
            fn_label="MAX($target_col)"
            result=$(awk -F'|' -v idx="$awk_col" 'NR==1 || $idx > m {m=$idx} END {print m}' "$DATA_FILE")
            ;;
    esac

    echo -e "${CYAN}"
    _render_table "$fn_label" "$result"
    echo -e "${NC}"
    pause_screen
}