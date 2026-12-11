#!/usr/bin/env bash

ALL_PERMS=("SELECT" "INSERT" "UPDATE" "DELETE" "CREATE_TABLE" "ALTER_TABLE" "DROP_TABLE" "SQL_MODE")

# Migrate legacy 2-field .auth (user|hash) to 4-field RBAC format (user|hash|ADMIN|ALL)
init_auth_store() {
    [[ ! -f "$AUTH_FILE" ]] && return 0
    local first_line
    first_line="$(head -n 1 "$AUTH_FILE")"
    local field_count
    field_count=$(awk -F'|' '{print NF}' <<< "$first_line")
    if [[ "$field_count" -eq 2 ]]; then
        local u h
        IFS='|' read -r u h <<< "$first_line"
        echo "${u}|${h}|ADMIN|ALL" > "$AUTH_FILE"
        chmod 600 "$AUTH_FILE" 2>/dev/null
    fi
}

authenticate_user() {
    init_auth_store
    ACTIVE_USER=""
    ACTIVE_ROLE=""
    ACTIVE_PERMS=""

    if [[ ! -s "$AUTH_FILE" ]]; then
        print_header "Security Setup (First-Time Admin Account)"
        print_info "Create the master Administrator account. Only Admins can create other users."
        echo ""

        local admin_user=""
        while true; do
            read -rp "Set Admin Username: " admin_user
            admin_user="$(echo "$admin_user" | xargs)"
            [[ "$admin_user" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] && break
            print_error "Invalid username (letters, numbers, underscore only)."
        done

        local admin_pass=""
        while true; do
            read -rsp "Set Admin Password (min 4 chars): " admin_pass
            echo ""
            [[ ${#admin_pass} -ge 4 ]] && break
            print_error "Password must be at least 4 characters."
        done

        local pass_hash
        pass_hash="$(printf "%s" "$admin_pass" | sha256sum | awk '{print $1}')"
        echo "${admin_user}|${pass_hash}|ADMIN|ALL" > "$AUTH_FILE"
        chmod 600 "$AUTH_FILE" 2>/dev/null

        ACTIVE_USER="$admin_user"
        ACTIVE_ROLE="ADMIN"
        ACTIVE_PERMS="ALL"
        print_success "Master Admin account '$admin_user' created!"
        sleep 1
        return
    fi

    local attempts=3
    while (( attempts > 0 )); do
        print_header "DBMS Authentication Required"
        read -rp "Username: " in_user
        in_user="$(echo "$in_user" | xargs)"
        read -rsp "Password: " in_pass
        echo ""

        local in_hash
        in_hash="$(printf "%s" "$in_pass" | sha256sum | awk '{print $1}')"

        local matched_line=""
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            local u h r p
            IFS='|' read -r u h r p <<< "$line"
            if [[ "$u" == "$in_user" && "$h" == "$in_hash" ]]; then
                matched_line="$line"
                break
            fi
        done < "$AUTH_FILE"

        if [[ -n "$matched_line" ]]; then
            IFS='|' read -r ACTIVE_USER _ ACTIVE_ROLE ACTIVE_PERMS <<< "$matched_line"
            print_success "Welcome, $ACTIVE_USER! Logged in as [$ACTIVE_ROLE]."
            sleep 0.7
            return
        else
            ((attempts--))
            print_error "Invalid username or password. Attempts remaining: $attempts"
            sleep 1
        fi
    done

    print_error "Maximum login attempts exceeded. Exiting."
    exit 1
}

# Central Permission Guardrail
check_permission() {
    local req_perm="$1"
    [[ "$ACTIVE_ROLE" == "ADMIN" || "$ACTIVE_PERMS" == "ALL" ]] && return 0

    if [[ ",${ACTIVE_PERMS}," == *",${req_perm},"* ]]; then
        return 0
    fi

    log_wal "SECURITY" "ACCESS_DENIED" "User '$ACTIVE_USER' blocked from '$req_perm'"
    print_error "Access Denied: Your account ($ACTIVE_USER) does not have '$req_perm' permission."
    print_info "Contact the database Administrator to enable '$req_perm'."
    return 1
}

# Admin-Only User & Permission Management Console
manage_users_menu() {
    if [[ "$ACTIVE_ROLE" != "ADMIN" ]]; then
        print_error "Access Denied: Only Administrators can manage users and permissions."
        pause_screen
        return
    fi

    while true; do
        print_header "Admin Console > Users & Permissions Management"
        echo -e "${BOLD}Registered System Users:${NC}"
        echo "--------------------------------------------------------------------------------"
        printf "  ${CYAN}%-15s %-10s %s${NC}\n" "Username" "Role" "Active Permissions"
        echo "--------------------------------------------------------------------------------"
        while IFS='|' read -r u h r p; do
            [[ -z "$u" ]] && continue
            local disp_p="$p"
            [[ -z "$disp_p" ]] && disp_p="(None)"
            printf "  %-15s %-10s %s\n" "$u" "$r" "$disp_p"
        done < "$AUTH_FILE"
        echo "--------------------------------------------------------------------------------"
        echo ""
        echo -e "  ${CYAN}1.${NC} Create New User (Default: Read-Only SELECT)"
        echo -e "  ${CYAN}2.${NC} Toggle User Permissions (ON / OFF)"
        echo -e "  ${CYAN}3.${NC} Reset User Password"
        echo -e "  ${CYAN}4.${NC} Delete User"
        echo -e "  ${RED}0.${NC} Back to Main Menu"
        echo -e "${CYAN}----------------------------------------------------${NC}"
        read -rp "Choose an option [0-4]: " uchoice

        case "$uchoice" in
            1) _create_normal_user ;;
            2) _toggle_user_permissions ;;
            3) _reset_user_password ;;
            4) _delete_normal_user ;;
            0) return ;;
            *) print_error "Invalid option." ; pause_screen ;;
        esac
    done
}

_create_normal_user() {
    echo ""
    local new_u=""
    while true; do
        read -rp "Enter new username (or 'exit' to cancel): " new_u
        new_u="$(echo "$new_u" | xargs)"
        [[ "${new_u,,}" == "exit" ]] && return

        if [[ ! "$new_u" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
            print_error "Invalid username format."
            continue
        fi

        if grep -q "^${new_u}|" "$AUTH_FILE"; then
            print_error "User '$new_u' already exists!"
            continue
        fi
        break
    done

    local new_p=""
    while true; do
        read -rsp "Set password for '$new_u' (min 4 chars): " new_p
        echo ""
        [[ ${#new_p} -ge 4 ]] && break
        print_error "Password must be at least 4 characters."
    done

    local p_hash
    p_hash="$(printf "%s" "$new_p" | sha256sum | awk '{print $1}')"
    # Default safe permission: SELECT only
    echo "${new_u}|${p_hash}|USER|SELECT" >> "$AUTH_FILE"

    print_success "User '$new_u' created with [USER] role (Default: SELECT=ON, all write/DDL=OFF)."
    read -rp "Configure custom permissions for '$new_u' right now? (y/n): " cfg_now
    if [[ "${cfg_now,,}" == "y" || "${cfg_now,,}" == "yes" ]]; then
        _edit_perms_for_user "$new_u"
    else
        pause_screen
    fi
}

_toggle_user_permissions() {
    echo ""
    read -rp "Enter username to configure permissions (or 'exit'): " target_u
    target_u="$(echo "$target_u" | xargs)"
    [[ "${target_u,,}" == "exit" ]] && return

    local line
    line=$(grep "^${target_u}|" "$AUTH_FILE")
    if [[ -z "$line" ]]; then
        print_error "User '$target_u' not found."
        pause_screen
        return
    fi

    local role
    role=$(awk -F'|' '{print $3}' <<< "$line")
    if [[ "$role" == "ADMIN" ]]; then
        print_warning "'$target_u' is an ADMIN and always holds full privileges."
        pause_screen
        return
    fi

    _edit_perms_for_user "$target_u"
}

_edit_perms_for_user() {
    local target_u="$1"

    while true; do
        local line
        line=$(grep "^${target_u}|" "$AUTH_FILE")
        local u h r cur_perms
        IFS='|' read -r u h r cur_perms <<< "$line"

        print_header "Permissions Switchboard > User: [$target_u]"
        echo -e "${BLUE}[i] Enter a permission number [1-${#ALL_PERMS[@]}] to flip ON/OFF, or 0 when done:${NC}\n"

        for (( i=0; i<${#ALL_PERMS[@]}; i++ )); do
            local perm="${ALL_PERMS[$i]}"
            local status="${RED}[OFF]${NC}"
            if [[ ",${cur_perms}," == *",${perm},"* ]]; then
                status="${GREEN}[ON ]${NC}"
            fi
            printf "  ${CYAN}%d.${NC} %-15s %b\n" "$((i+1))" "$perm" "$status"
        done
        echo -e "\n  ${YELLOW}9.${NC} Enable ALL Permissions (Turn All ON)"
        echo -e "  ${YELLOW}10.${NC} Reset to Read-Only (SELECT ON, Others OFF)"
        echo -e "  ${GREEN}0.${NC} Save & Return"
        echo -e "${CYAN}----------------------------------------------------${NC}"
        read -rp "Toggle option: " pchoice

        if [[ "$pchoice" == "0" ]]; then
            print_success "Permissions saved for '$target_u'."
            pause_screen
            return
        elif [[ "$pchoice" == "9" ]]; then
            cur_perms="$(IFS=,; echo "${ALL_PERMS[*]}")"
        elif [[ "$pchoice" == "10" ]]; then
            cur_perms="SELECT"
        elif [[ "$pchoice" =~ ^[1-8]$ ]]; then
            local sel_perm="${ALL_PERMS[$((pchoice-1))]}"
            local -a new_list=()
            local found=0
            IFS=',' read -ra existing_arr <<< "$cur_perms"
            for ep in "${existing_arr[@]}"; do
                [[ -z "$ep" ]] && continue
                if [[ "$ep" == "$sel_perm" ]]; then
                    found=1
                else
                    new_list+=("$ep")
                fi
            done
            [[ $found -eq 0 ]] && new_list+=("$sel_perm")
            cur_perms="$(IFS=,; echo "${new_list[*]}")"
        else
            print_error "Invalid selection."
            sleep 0.6
            continue
        fi

        # Persist updated permissions to .auth
        local tmp="${AUTH_FILE}.tmp"
        : > "$tmp"
        while IFS= read -r rline; do
            [[ -z "$rline" ]] && continue
            if [[ "$rline" == "${target_u}|"* ]]; then
                echo "${u}|${h}|${r}|${cur_perms}" >> "$tmp"
            else
                echo "$rline" >> "$tmp"
            fi
        done < "$AUTH_FILE"
        mv "$tmp" "$AUTH_FILE"
        chmod 600 "$AUTH_FILE" 2>/dev/null
    done
}

_reset_user_password() {
    echo ""
    read -rp "Enter username to reset password (or 'exit'): " target_u
    target_u="$(echo "$target_u" | xargs)"
    [[ "${target_u,,}" == "exit" ]] && return

    local line
    line=$(grep "^${target_u}|" "$AUTH_FILE")
    if [[ -z "$line" ]]; then
        print_error "User '$target_u' not found."
        pause_screen
        return
    fi

    local new_p=""
    while true; do
        read -rsp "Enter new password for '$target_u' (min 4 chars): " new_p
        echo ""
        [[ ${#new_p} -ge 4 ]] && break
        print_error "Password must be at least 4 characters."
    done

    local new_hash
    new_hash="$(printf "%s" "$new_p" | sha256sum | awk '{print $1}')"

    local tmp="${AUTH_FILE}.tmp"
    : > "$tmp"
    while IFS= read -r rline; do
        [[ -z "$rline" ]] && continue
        if [[ "$rline" == "${target_u}|"* ]]; then
            local u _ r p
            IFS='|' read -r u _ r p <<< "$rline"
            echo "${u}|${new_hash}|${r}|${p}" >> "$tmp"
        else
            echo "$rline" >> "$tmp"
        fi
    done < "$AUTH_FILE"
    mv "$tmp" "$AUTH_FILE"
    chmod 600 "$AUTH_FILE" 2>/dev/null

    print_success "Password updated successfully for '$target_u'."
    pause_screen
}

_delete_normal_user() {
    echo ""
    read -rp "Enter username to delete (or 'exit'): " target_u
    target_u="$(echo "$target_u" | xargs)"
    [[ "${target_u,,}" == "exit" ]] && return

    if [[ "$target_u" == "$ACTIVE_USER" ]]; then
        print_error "You cannot delete your own active Admin account!"
        pause_screen
        return
    fi

    local line
    line=$(grep "^${target_u}|" "$AUTH_FILE")
    if [[ -z "$line" ]]; then
        print_error "User '$target_u' not found."
        pause_screen
        return
    fi

    read -rp "Type '${target_u}' to permanently delete this user: " conf
    if [[ "$conf" == "$target_u" ]]; then
        grep -v "^${target_u}|" "$AUTH_FILE" > "${AUTH_FILE}.tmp"
        mv "${AUTH_FILE}.tmp" "$AUTH_FILE"
        chmod 600 "$AUTH_FILE" 2>/dev/null
        print_success "User '$target_u' deleted."
    else
        print_info "User deletion cancelled."
    fi
    pause_screen
}
