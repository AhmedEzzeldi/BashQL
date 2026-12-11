#!/usr/bin/env bash

render_relational_schema() {
    echo -e "${YELLOW}${BOLD}=== 1. FORMAL RELATIONAL SCHEMA ===${NC}"
    mapfile -t mfiles < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)
    if [[ ${#mfiles[@]} -eq 0 ]]; then
        print_warning "Database '$CURRENT_DB' has no tables yet."
        return 1
    fi

    for mf in "${mfiles[@]}"; do
        local tname
        tname="$(basename "$mf" .meta)"
        local -a attrs=() fk_notes=()
        while IFS='|' read -r cn ct cpk cfk; do
            local label="$cn"
            if [[ "$cpk" == "pk" ]]; then
                label="${UNDERLINE:-}${BOLD}${cn}${NC} [PK]"
            fi
            if [[ -n "$cfk" ]]; then
                label="${label} [FK -> ${cfk}]"
                fk_notes+=("${tname}.${cn} references ${cfk}")
            fi
            attrs+=("$label")
        done < "$mf"

        local joined_attrs=""
        for (( i=0; i<${#attrs[@]}; i++ )); do
            [[ $i -gt 0 ]] && joined_attrs+=", "
            joined_attrs+="${attrs[$i]}"
        done
        echo -e "  ${CYAN}${BOLD}${tname}${NC}( ${joined_attrs} )"
    done
    echo ""
}

render_ascii_erd() {
    echo -e "${YELLOW}${BOLD}=== 2. ENTITY-RELATIONSHIP DIAGRAM (ERD) ===${NC}"
    mapfile -t mfiles < <(find "$CURRENT_DB_PATH" -maxdepth 1 -type f -name "*.meta" | sort)
    if [[ ${#mfiles[@]} -eq 0 ]]; then
        return 1
    fi

    local -a relations=()

    for mf in "${mfiles[@]}"; do
        local tname rc
        tname="$(basename "$mf" .meta)"
        rc=$(wc -l < "$CURRENT_DB_PATH/${tname}.data" 2>/dev/null || echo 0)

        echo -e "${CYAN}+------------------------------------------------------+${NC}"
        printf "${CYAN}|${NC} ${BOLD}%-38s${NC} %13s ${CYAN}|${NC}\n" "ENTITY: $tname" "(Rows: $rc)"
        echo -e "${CYAN}+------+----------------------+------------+-----------+${NC}"
        printf "${CYAN}|${NC} %-4s ${CYAN}|${NC} %-20s ${CYAN}|${NC} %-10s ${CYAN}|${NC} %-9s ${CYAN}|${NC}\n" "KEY" "ATTRIBUTE" "TYPE" "REF"
        echo -e "${CYAN}+------+----------------------+------------+-----------+${NC}"

        while IFS='|' read -r cn ct cpk cfk; do
            local key_tag="" ref_tag="-"
            [[ "$cpk" == "pk" ]] && key_tag="PK"
            if [[ -n "$cfk" ]]; then
                key_tag="${key_tag:+$key_tag/}FK"
                ref_tag="${cfk%%.*}"
                relations+=("${cfk%%.*} (1) ──────< (N) ${tname}  [via ${tname}.${cn} -> ${cfk}]")
            fi
            printf "${CYAN}|${NC} %-4s ${CYAN}|${NC} %-20s ${CYAN}|${NC} %-10s ${CYAN}|${NC} %-9s ${CYAN}|${NC}\n" "$key_tag" "$cn" "$ct" "$ref_tag"
        done < "$mf"
        echo -e "${CYAN}+------+----------------------+------------+-----------+${NC}"
        echo ""
    done

    echo -e "${YELLOW}${BOLD}=== 3. CARDINALITY & RELATIONSHIPS ===${NC}"
    if [[ ${#relations[@]} -eq 0 ]]; then
        echo -e "  ${MAGENTA}(No Foreign Key relationships defined yet)${NC}"
    else
        for rel in "${relations[@]}"; do
            echo -e "  ${GREEN}●${NC} $rel"
        done
    fi
    echo ""
}

view_schema_diagram() {
    while true; do
        print_header "DB: [$CURRENT_DB] > ERD & Relational Schema"
        render_relational_schema
        render_ascii_erd
        echo -e "${CYAN}------------------------------------------------------------${NC}"
        echo -e "  ${CYAN}1.${NC} Export ERD & Schema to text file (schema_erd.txt)"
        echo -e "  ${RED}2.${NC} Back to Database Menu"
        read -rp "Choose an option [1-2]: " sch_choice

        case "$sch_choice" in
            1)
                local out_file="$CURRENT_DB_PATH/schema_erd.txt"
                {
                    echo "DATABASE: $CURRENT_DB | GENERATED: $(date '+%Y-%m-%d %H:%M:%S')"
                    echo "============================================================"
                    render_relational_schema | sed -r 's/\x1B\[[0-9;]*[mK]//g'
                    render_ascii_erd | sed -r 's/\x1B\[[0-9;]*[mK]//g'
                } > "$out_file"
                print_success "Exported clean ERD & Relational Schema to: $out_file"
                pause_screen
                ;;
            2|"")
                return 0
                ;;
            *)
                print_error "Invalid option."
                pause_screen
                ;;
        esac
    done
}
