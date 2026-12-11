#!/usr/bin/env bash

create_table() {
    print_header "DB: [$CURRENT_DB] > Create Table"

    local table_name=""
    while true; do
        read -rp "Enter new table name (or 'exit' to cancel): " table_name
        table_name="$(echo "$table_name" | xargs)"
        [[ "${table_name,,}" == "exit" ]] && return

        if ! is_valid_name "$table_name"; then
            continue
        fi

        if [[ -f "$CURRENT_DB_PATH/${table_name}.meta" ]]; then
            print_error "Table '$table_name' already exists in '$CURRENT_DB'!"
            continue
        fi

        local hint
        hint="$(_find_case_hint "$table_name" "$CURRENT_DB_PATH" "meta")"
        if [[ -n "$hint" ]]; then
            print_warning "A table named '$hint' already exists (case-conflict). Choose a distinct name."
            continue
        fi
        break
    done

    local meta_file="$CURRENT_DB_PATH/${table_name}.meta"
    local data_file="$CURRENT_DB_PATH/${table_name}.data"

    local num_cols=""
    while true; do
        read -rp "Enter number of columns (or 'exit' to cancel): " num_cols
        num_cols="$(echo "$num_cols" | xargs)"
        [[ "${num_cols,,}" == "exit" ]] && return
        if [[ "$num_cols" =~ ^[1-9][0-9]*$ ]]; then
            break
        else
            print_error "Please enter a valid positive integer (1 or greater)."
        fi
    done

    local -a col_names=()
    local -a col_types=()
    local -a col_pks=()
    local -a col_fks=()
    local pk_assigned=0

    mapfile -t existing_metas < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)

    echo -e "\n${CYAN}--- Define Table Columns ---${NC}"

    for (( i=1; i<=num_cols; i++ )); do
        echo -e "\n${YELLOW}Column #$i:${NC}"

        local cname=""
        while true; do
            read -rp "  Column name: " cname
            cname="$(echo "$cname" | xargs)"

            if ! is_valid_name "$cname"; then
                continue
            fi

            local duplicate=0
            for existing in "${col_names[@]}"; do
                if [[ "${existing,,}" == "${cname,,}" ]]; then
                    duplicate=1
                    break
                fi
            done

            if [[ $duplicate -eq 1 ]]; then
                print_error "Column '$cname' already exists in this table."
            else
                break
            fi
        done

        local ctype=""
        while true; do
            read -rp "  Data type (int / str / float / bool / date / email): " ctype
            ctype="$(echo "${ctype,,}" | xargs)"
            if [[ "$ctype" =~ ^(int|str|float|bool|date|email)$ ]]; then
                break
            else
                print_error "Invalid data type. Choose: int, str, float, bool, date, or email."
            fi
        done

        local is_pk=""
        if [[ $pk_assigned -eq 0 ]]; then
            if [[ $i -eq $num_cols ]]; then
                print_info "Automatically setting '$cname' as Primary Key (every table requires a PK)."
                is_pk="pk"
                pk_assigned=1
            else
                while true; do
                    read -rp "  Make '$cname' Primary Key? (y/n): " pk_choice
                    pk_choice="$(echo "${pk_choice,,}" | xargs)"
                    if [[ "$pk_choice" == "y" || "$pk_choice" == "yes" ]]; then
                        is_pk="pk"
                        pk_assigned=1
                        break
                    elif [[ "$pk_choice" == "n" || "$pk_choice" == "no" ]]; then
                        is_pk=""
                        break
                    else
                        print_error "Please answer 'y' or 'n'."
                    fi
                done
            fi
        fi

        local fk_ref=""
        if [[ ${#existing_metas[@]} -gt 0 ]]; then
            read -rp "  Link '$cname' as Foreign Key to another table? (y/n): " fk_choice
            fk_choice="$(echo "${fk_choice,,}" | xargs)"
            if [[ "$fk_choice" == "y" || "$fk_choice" == "yes" ]]; then
                echo -e "  ${BLUE}Available Parent Tables:${NC}"
                for em in "${existing_metas[@]}"; do
                    local pt_name
                    pt_name="$(basename "$em" .meta)"
                    local pt_pk
                    pt_pk=$(awk -F'|' '$3=="pk" {print $1 " (" $2 ")"}' "$em")
                    echo -e "    - ${CYAN}${pt_name}${NC} -> PK: ${pt_pk}"
                done

                while true; do
                    read -rp "  Enter parent table name (or 'cancel'): " ref_table
                    ref_table="$(echo "$ref_table" | xargs)"
                    [[ "${ref_table,,}" == "cancel" ]] && break

                    local ref_meta="$CURRENT_DB_PATH/${ref_table}.meta"
                    if [[ ! -f "$ref_meta" ]]; then
                        print_error "Parent table '$ref_table' does not exist."
                        continue
                    fi

                    local ref_pk_col ref_pk_type
                    ref_pk_col=$(awk -F'|' '$3=="pk" {print $1}' "$ref_meta")
                    ref_pk_type=$(awk -F'|' '$3=="pk" {print $2}' "$ref_meta")

                    if [[ "$ref_pk_type" != "$ctype" ]]; then
                        print_error "Type mismatch! '$cname' is '$ctype', but '$ref_table.$ref_pk_col' is '$ref_pk_type'."
                        continue
                    fi

                    fk_ref="${ref_table}.${ref_pk_col}"
                    print_success "Foreign Key linked: $table_name.$cname -> $fk_ref"
                    break
                done
            fi
        fi

        col_names+=("$cname")
        col_types+=("$ctype")
        col_pks+=("$is_pk")
        col_fks+=("$fk_ref")
    done

    : > "$meta_file"
    for (( idx=0; idx<num_cols; idx++ )); do
        echo "${col_names[$idx]}|${col_types[$idx]}|${col_pks[$idx]}|${col_fks[$idx]}" >> "$meta_file"
    done
    : > "$data_file"

    log_wal "DDL" "CREATE_TABLE" "Created table '$table_name' ($num_cols cols)"
    echo ""
    print_success "Table '$table_name' created successfully with $num_cols column(s)."
    pause_screen
}

list_tables() {
    print_header "DB: [$CURRENT_DB] > List Tables"

    mapfile -t meta_files < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)

    if [[ ${#meta_files[@]} -eq 0 ]]; then
        print_warning "No tables found in database '$CURRENT_DB'."
    else
        echo -e "${BOLD}Tables in '$CURRENT_DB' (${#meta_files[@]}):${NC}"
        echo "------------------------------------------------------------------------"
        printf "  ${CYAN}%-4s %-16s %-8s %-14s %-18s %-6s${NC}\n" "#" "Table Name" "Cols" "Primary Key" "Foreign Keys" "Rows"
        echo "------------------------------------------------------------------------"

        local i=1
        for mf in "${meta_files[@]}"; do
            local tname
            tname="$(basename "$mf" .meta)"
            local df="$CURRENT_DB_PATH/${tname}.data"

            local col_count
            col_count=$(wc -l < "$mf")

            local pk_col
            pk_col=$(awk -F'|' '$3=="pk" {print $1}' "$mf")
            [[ -z "$pk_col" ]] && pk_col="None"

            local fk_list
            fk_list=$(awk -F'|' '$4!="" {print $1 "->" $4}' "$mf" | paste -sd "," -)
            [[ -z "$fk_list" ]] && fk_list="-"

            local row_count=0
            [[ -f "$df" ]] && row_count=$(wc -l < "$df")

            printf "  %-4s %-16s %-8s %-14s %-18s %-6s\n" "$i" "$tname" "$col_count" "$pk_col" "$fk_list" "$row_count"
            ((i++))
        done
        echo "------------------------------------------------------------------------"
    fi
    pause_screen
}

alter_table() {
    print_header "DB: [$CURRENT_DB] > Alter Table Schema"

    mapfile -t meta_files < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)
    if [[ ${#meta_files[@]} -eq 0 ]]; then
        print_warning "No tables available in '$CURRENT_DB'."
        pause_screen
        return
    fi

    if ! require_sudo "ALTER TABLE SCHEMA"; then
        pause_screen
        return
    fi

    echo -e "\n${BOLD}Available Tables:${NC}"
    for mf in "${meta_files[@]}"; do
        echo -e "  - ${CYAN}$(basename "$mf" .meta)${NC}"
    done
    echo ""

    local tname="" mfile="" dfile=""
    while true; do
        read -rp "Enter table name to alter (or 'exit' to cancel): " tname
        tname="$(echo "$tname" | xargs)"
        [[ "${tname,,}" == "exit" ]] && return

        mfile="$CURRENT_DB_PATH/${tname}.meta"
        dfile="$CURRENT_DB_PATH/${tname}.data"

        if [[ -z "$tname" || ! -f "$mfile" ]]; then
            local hint
            hint="$(_find_case_hint "$tname" "$CURRENT_DB_PATH" "meta")"
            if [[ -n "$hint" ]]; then
                print_error "Table '$tname' does not exist (Case-Sensitive)! Did you mean '$hint'?"
            else
                print_error "Table '$tname' does not exist! Try again."
            fi
            continue
        fi
        break
    done

    local -a col_names=() col_types=() col_pks=() col_fks=()
    while IFS='|' read -r cn ct cpk cfk; do
        col_names+=("$cn")
        col_types+=("$ct")
        col_pks+=("$cpk")
        col_fks+=("$cfk")
    done < "$mfile"

    echo -e "\n${CYAN}Current Schema of '$tname':${NC}"
    for (( i=0; i<${#col_names[@]}; i++ )); do
        echo -e "  $((i+1)). ${BOLD}${col_names[$i]}${NC} (${col_types[$i]}) ${col_pks[$i]:+[PK]} ${col_fks[$i]:+[FK -> ${col_fks[$i]}]}"
    done

    while true; do
        echo -e "\n${BOLD}Alter Operation:${NC}"
        echo -e "  ${CYAN}1.${NC} Rename Column (RENAME COLUMN)"
        echo -e "  ${CYAN}2.${NC} Modify Column Data Type (MODIFY COLUMN)"
        echo -e "  ${CYAN}3.${NC} Add New Column (ADD COLUMN)"
        echo -e "  ${RED}0.${NC} Cancel / Exit"
        read -rp "Choose option [0-3]: " amode
        amode="$(echo "$amode" | xargs)"
        [[ "$amode" == "0" || "${amode,,}" == "exit" ]] && return

        if [[ "$amode" == "1" ]]; then
            local target_idx=-1 old_col=""
            while true; do
                read -rp "Enter current column name to rename (or 'exit' to cancel): " old_col
                old_col="$(echo "$old_col" | xargs)"
                [[ "${old_col,,}" == "exit" ]] && return

                for (( i=0; i<${#col_names[@]}; i++ )); do
                    [[ "${col_names[$i]}" == "$old_col" ]] && target_idx=$i && break
                done

                if [[ $target_idx -eq -1 ]]; then
                    print_error "Column '$old_col' not found in '$tname'. Try again."
                else
                    break
                fi
            done

            local new_col=""
            while true; do
                read -rp "Enter new column name (or 'exit' to cancel): " new_col
                new_col="$(echo "$new_col" | xargs)"
                [[ "${new_col,,}" == "exit" ]] && return

                if ! is_valid_name "$new_col"; then
                    continue
                fi

                local dup=0
                for existing in "${col_names[@]}"; do
                    if [[ "${existing,,}" == "${new_col,,}" ]]; then
                        dup=1
                        break
                    fi
                done

                if [[ $dup -eq 1 ]]; then
                    print_error "Column '$new_col' already exists in '$tname'. Choose another name."
                else
                    break
                fi
            done

            col_names[$target_idx]="$new_col"
            : > "$mfile"
            for (( i=0; i<${#col_names[@]}; i++ )); do
                echo "${col_names[$i]}|${col_types[$i]}|${col_pks[$i]}|${col_fks[$i]}" >> "$mfile"
            done

            for other_meta in "${meta_files[@]}"; do
                [[ "$other_meta" == "$mfile" ]] && continue
                sed -i "s/|${tname}\.${old_col}$/|${tname}.${new_col}/g" "$other_meta"
            done

            log_wal "DDL" "ALTER_RENAME" "$tname: renamed '$old_col' -> '$new_col'"
            print_success "Column '$old_col' renamed to '$new_col' successfully!"
            pause_screen
            return

        elif [[ "$amode" == "2" ]]; then
            local target_idx=-1 target_col=""
            while true; do
                read -rp "Enter column name to modify type (or 'exit' to cancel): " target_col
                target_col="$(echo "$target_col" | xargs)"
                [[ "${target_col,,}" == "exit" ]] && return

                for (( i=0; i<${#col_names[@]}; i++ )); do
                    [[ "${col_names[$i]}" == "$target_col" ]] && target_idx=$i && break
                done

                if [[ $target_idx -eq -1 ]]; then
                    print_error "Column '$target_col' not found in '$tname'. Try again."
                    continue
                fi

                if [[ -n "${col_fks[$target_idx]}" ]]; then
                    print_error "Cannot modify type of Foreign Key column '$target_col' while linked to '${col_fks[$target_idx]}'."
                    target_idx=-1
                    continue
                fi

                if [[ "${col_pks[$target_idx]}" == "pk" ]]; then
                    local fk_locked=0
                    for other_meta in "${meta_files[@]}"; do
                        [[ "$other_meta" == "$mfile" ]] && continue
                        if grep -q "|${tname}\.${target_col}$" "$other_meta"; then
                            print_error "Cannot modify Primary Key type while referenced by another table's Foreign Key."
                            fk_locked=1
                            break
                        fi
                    done
                    [[ $fk_locked -eq 1 ]] && target_idx=-1 && continue
                fi
                break
            done

            local old_type="${col_types[$target_idx]}"
            while true; do
                read -rp "Current type is '$old_type'. Enter new data type (int/str/float/bool/date/email) or 'exit': " new_type
                new_type="$(echo "${new_type,,}" | xargs)"
                [[ "$new_type" == "exit" ]] && return

                if [[ ! "$new_type" =~ ^(int|str|float|bool|date|email)$ ]]; then
                    print_error "Invalid data type '$new_type'. Choose: int, str, float, bool, date, or email."
                    continue
                fi

                if [[ "$new_type" == "$old_type" ]]; then
                    print_warning "Column '$target_col' is already of type '$new_type'. Choose a different type or 'exit'."
                    continue
                fi

                local cast_failed=0
                if [[ -s "$dfile" ]]; then
                    local row_num=0
                    while IFS= read -r line; do
                        ((row_num++))
                        [[ -z "$line" ]] && continue
                        IFS='|' read -ra fields <<< "$line"
                        local cell_val="${fields[$target_idx]}"
                        if ! validate_value_by_type "$cell_val" "$new_type" >/dev/null 2>&1; then
                            print_error "Type Conversion Rejected at Row #$row_num: existing value '$cell_val' is incompatible with '$new_type'!"
                            print_warning "ALTER TABLE aborted safely; schema remains '$old_type'. Try another type or type 'exit'."
                            cast_failed=1
                            break
                        fi
                    done < "$dfile"
                fi

                [[ $cast_failed -eq 1 ]] && continue
                break
            done

            col_types[$target_idx]="$new_type"
            : > "$mfile"
            for (( i=0; i<${#col_names[@]}; i++ )); do
                echo "${col_names[$i]}|${col_types[$i]}|${col_pks[$i]}|${col_fks[$i]}" >> "$mfile"
            done

            if [[ "$new_type" == "bool" && -s "$dfile" ]]; then
                local tmp="${dfile}.tmp"
                : > "$tmp"
                while IFS= read -r line; do
                    [[ -z "$line" ]] && continue
                    IFS='|' read -ra fields <<< "$line"
                    fields[$target_idx]="${fields[$target_idx],,}"
                    local IFS='|'
                    echo "${fields[*]}" >> "$tmp"
                done < "$dfile"
                mv "$tmp" "$dfile"
            fi

            log_wal "DDL" "ALTER_MODIFY" "$tname.$target_col: '$old_type' -> '$new_type'"
            print_success "Column '$target_col' type modified from '$old_type' to '$new_type'!"
            pause_screen
            return

        elif [[ "$amode" == "3" ]]; then
            local new_col=""
            while true; do
                read -rp "Enter new column name (or 'exit' to cancel): " new_col
                new_col="$(echo "$new_col" | xargs)"
                [[ "${new_col,,}" == "exit" ]] && return

                if ! is_valid_name "$new_col"; then
                    continue
                fi

                local dup=0
                for existing in "${col_names[@]}"; do
                    if [[ "${existing,,}" == "${new_col,,}" ]]; then
                        dup=1
                        break
                    fi
                done

                if [[ $dup -eq 1 ]]; then
                    print_error "Column '$new_col' already exists in '$tname'. Try another name."
                else
                    break
                fi
            done

            local new_type=""
            while true; do
                read -rp "Data type (int / str / float / bool / date / email) or 'exit': " new_type
                new_type="$(echo "${new_type,,}" | xargs)"
                [[ "$new_type" == "exit" ]] && return
                if [[ "$new_type" =~ ^(int|str|float|bool|date|email)$ ]]; then
                    break
                else
                    print_error "Invalid data type. Choose: int, str, float, bool, date, or email."
                fi
            done

            local def_val=""
            if [[ -s "$dfile" ]]; then
                while true; do
                    read -rp "Table has existing rows. Enter DEFAULT value ($new_type) or 'exit': " def_val
                    def_val="$(echo "$def_val" | xargs)"
                    [[ "${def_val,,}" == "exit" ]] && return
                    if validate_value_by_type "$def_val" "$new_type"; then
                        [[ "$new_type" == "bool" ]] && def_val="${def_val,,}"
                        break
                    fi
                done

                local tmp="${dfile}.tmp"
                : > "$tmp"
                while IFS= read -r line; do
                    [[ -z "$line" ]] && continue
                    echo "${line}|${def_val}" >> "$tmp"
                done < "$dfile"
                mv "$tmp" "$dfile"
            fi

            echo "${new_col}|${new_type}||" >> "$mfile"
            log_wal "DDL" "ALTER_ADD" "$tname: added column '$new_col' ($new_type)"
            print_success "Column '$new_col' ($new_type) added to '$tname'!"
            pause_screen
            return
        else
            print_error "Invalid alter option. Choose 0, 1, 2, or 3."
        fi
    done
}

view_schema_diagram() {
    print_header "DB: [$CURRENT_DB] > Database Schema & Relationships Diagram"

    mapfile -t meta_files < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)
    if [[ ${#meta_files[@]} -eq 0 ]]; then
        print_warning "No tables in '$CURRENT_DB' to visualize."
        pause_screen
        return
    fi

    local -a relations=()

    for mf in "${meta_files[@]}"; do
        local tname
        tname="$(basename "$mf" .meta)"
        echo -e "${CYAN}${BOLD}+--------------------------------------------------+${NC}"
        printf "${CYAN}${BOLD}| TABLE: %-41s |${NC}\n" "${tname^^}"
        echo -e "${CYAN}${BOLD}+--------------------------------------------------+${NC}"

        while IFS='|' read -r cn ct cpk cfk; do
            local badge=""
            [[ "$cpk" == "pk" ]] && badge="[PK]"
            if [[ -n "$cfk" ]]; then
                badge="${badge}[FK]"
                relations+=("${tname}.${cn}  ──────▶  ${cfk}")
            fi
            printf "|  %-18s %-10s %-17s |\n" "$cn" "($ct)" "$badge"
        done < "$mf"

        echo -e "${CYAN}+--------------------------------------------------+${NC}\n"
    done

    echo -e "${YELLOW}${BOLD}=== ENTITY RELATIONSHIPS (FOREIGN KEYS) ===${NC}"
    if [[ ${#relations[@]} -eq 0 ]]; then
        print_info "No Foreign Key relationships defined yet."
    else
        for rel in "${relations[@]}"; do
            echo -e "  ${GREEN}●${NC} ${BOLD}${rel}${NC}"
        done
    fi
    echo ""
    pause_screen
}

view_audit_log() {
    print_header "DB: [$CURRENT_DB] > Write-Ahead / Audit Log (WAL)"
    local wal_file="$CURRENT_DB_PATH/audit.wal"

    if [[ ! -s "$wal_file" ]]; then
        print_warning "No audit log entries recorded yet for '$CURRENT_DB'."
        pause_screen
        return
    fi

    echo -e "${BOLD}Recent Database Transactions & Schema Events:${NC}"
    echo "------------------------------------------------------------------------------------"
    printf "  ${CYAN}%-19s %-12s %-8s %-14s %s${NC}\n" "Timestamp" "User" "Type" "Operation" "Details"
    echo "------------------------------------------------------------------------------------"
    tail -n 25 "$wal_file" | while IFS='|' read -r ts actor cat op det; do
        printf "  %-19s %-12s %-8s %-14s %s\n" "$ts" "$actor" "$cat" "$op" "$det"
    done
    echo "------------------------------------------------------------------------------------"
    pause_screen
}

drop_table() {
    print_header "DB: [$CURRENT_DB] > Drop Table"

    mapfile -t meta_files < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)
    if [[ ${#meta_files[@]} -eq 0 ]]; then
        print_warning "No tables available to drop in '$CURRENT_DB'."
        pause_screen
        return
    fi

    echo -e "${BOLD}Available Tables:${NC}"
    for mf in "${meta_files[@]}"; do
        echo -e "  - ${CYAN}$(basename "$mf" .meta)${NC}"
    done
    echo ""

    while true; do
        read -rp "Enter table name to drop (or 'exit' to cancel): " table_name
        table_name="$(echo "$table_name" | xargs)"
        [[ "${table_name,,}" == "exit" ]] && return

        local meta_file="$CURRENT_DB_PATH/${table_name}.meta"
        local data_file="$CURRENT_DB_PATH/${table_name}.data"

        if [[ -z "$table_name" || ! -f "$meta_file" ]]; then
            local hint
            hint="$(_find_case_hint "$table_name" "$CURRENT_DB_PATH" "meta")"
            if [[ -n "$hint" ]]; then
                print_error "Table '$table_name' does not exist (Case-Sensitive)! Did you mean '$hint'?"
            else
                print_error "Table '$table_name' does not exist! Try again."
            fi
            continue
        fi

        for other_meta in "${meta_files[@]}"; do
            [[ "$other_meta" == "$meta_file" ]] && continue
            if grep -q "|${table_name}\." "$other_meta"; then
                local child_tbl
                child_tbl="$(basename "$other_meta" .meta)"
                print_error "Referential Integrity Violation: Cannot drop '$table_name' because '$child_tbl' references it!"
                pause_screen
                return
            fi
        done

        if ! require_sudo "DROP TABLE '$table_name'"; then
            pause_screen
            return
        fi

        read -rp "Are you sure you want to permanently delete table '$table_name'? (y/n): " confirm
        if [[ "${confirm,,}" == "y" || "${confirm,,}" == "yes" ]]; then
            rm -f "$meta_file" "$data_file"
            log_wal "DDL" "DROP_TABLE" "Dropped table '$table_name'"
            print_success "Table '$table_name' dropped successfully."
        else
            print_info "Drop table cancelled."
        fi
        pause_screen
        return
    done
}