#!/bin/bash
###########################################################
# GESTION DES TRANSFERTS ASYNCHRONES
# Transfert des fichiers convertis en arrière-plan
#
# NOTE: Ce module n'active pas `set -euo pipefail` car :
# 1. Le point d'entrée (nascode) l'active globalement
# 2. Les opérations de transfert peuvent échouer
#    partiellement (comportement géré par le code)
# 3. Les modules sont sourcés, pas exécutés directement
###########################################################

###########################################################
# CONFIGURATION DES TRANSFERTS
###########################################################

# Nombre maximum de transferts simultanés
# Au-delà, on attend qu'un transfert se termine avant d'en lancer un nouveau
readonly MAX_CONCURRENT_TRANSFERS=2

# Fichier pour stocker les PIDs des transferts en cours
# Format: un PID par ligne
TRANSFER_PIDS_FILE=""

# Dossier des messages laissés par les transferts terminés.
# Un transfert n'écrit jamais dans le terminal : la barre de progression du
# fichier suivant remonte d'une ligne pour se redessiner, elle effacerait le
# message et laisserait sa propre ligne en double. Chaque transfert dépose sa
# sortie dans un fichier, affiché plus tard par flush_transfer_messages.
TRANSFER_MSG_DIR=""

###########################################################
# INITIALISATION
###########################################################

# Initialiser le système de transferts asynchrones
# Appelé une fois au démarrage du script
init_async_transfers() {
    TRANSFER_PIDS_FILE="$LOG_DIR/.transfer_pids_${EXECUTION_TIMESTAMP}"
    # Créer le fichier vide
    : > "$TRANSFER_PIDS_FILE"
    export TRANSFER_PIDS_FILE

    TRANSFER_MSG_DIR="$LOG_DIR/.transfer_msgs_${EXECUTION_TIMESTAMP}"
    mkdir -p "$TRANSFER_MSG_DIR" 2>/dev/null || TRANSFER_MSG_DIR=""
    export TRANSFER_MSG_DIR
}

###########################################################
# MESSAGES DES TRANSFERTS
###########################################################

# Affiche les messages des transferts terminés, puis les supprime.
# À appeler seulement quand aucune barre de progression n'est active :
# début d'un fichier, attente d'un slot de transfert, attente finale.
# Chaque fichier est d'abord renommé : si deux workers vident la file en
# même temps, un seul affiche le message.
flush_transfer_messages() {
    [[ -n "${TRANSFER_MSG_DIR:-}" && -d "$TRANSFER_MSG_DIR" ]] || return 0
    local f claimed
    for f in "$TRANSFER_MSG_DIR"/*.msg; do
        [[ -f "$f" ]] || continue
        claimed="${f%.msg}.shown.$BASHPID"
        mv -f "$f" "$claimed" 2>/dev/null || continue
        cat "$claimed" 2>/dev/null || true
        rm -f "$claimed" 2>/dev/null || true
    done
    return 0
}

###########################################################
# GESTION DES PIDs DE TRANSFERT
###########################################################

# Ajouter un PID de transfert à la liste
# Usage: _add_transfer_pid <pid>
_add_transfer_pid() {
    local pid="$1"
    if [[ -n "$TRANSFER_PIDS_FILE" ]]; then
        echo "$pid" >> "$TRANSFER_PIDS_FILE"
    fi
}

# Nettoyer les PIDs de transferts terminés de la liste
# Met à jour le fichier en ne gardant que les processus encore actifs
_cleanup_finished_transfers() {
    if [[ -z "$TRANSFER_PIDS_FILE" ]] || [[ ! -f "$TRANSFER_PIDS_FILE" ]]; then
        return 0
    fi
    
    local tmp_file="${TRANSFER_PIDS_FILE}.tmp"
    : > "$tmp_file"
    
    while read -r pid; do
        # Vérifier si le processus est encore actif
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            echo "$pid" >> "$tmp_file"
        fi
    done < "$TRANSFER_PIDS_FILE"
    
    mv "$tmp_file" "$TRANSFER_PIDS_FILE"
}

# Compter le nombre de transferts actuellement en cours
# Retourne le nombre sur stdout
_count_active_transfers() {
    _cleanup_finished_transfers
    
    if [[ -z "$TRANSFER_PIDS_FILE" ]] || [[ ! -f "$TRANSFER_PIDS_FILE" ]]; then
        echo "0"
        return
    fi
    
    # Compter les lignes non vides (wc -l plus fiable que grep -c)
    local count
    count=$(grep -c '[0-9]' "$TRANSFER_PIDS_FILE" 2>/dev/null) || count=0
    # Nettoyer les espaces et retours à la ligne
    count=$(echo "$count" | tr -d '[:space:]')
    [[ -z "$count" ]] && count=0
    echo "$count"
}

###########################################################
# ATTENTE DE TRANSFERTS
###########################################################

# Attendre qu'un slot de transfert soit disponible
# Si le nombre max est atteint, affiche un message et attend
wait_for_transfer_slot() {
    local active_count
    active_count=$(_count_active_transfers)
    
    # Si on n'a pas atteint la limite, on peut continuer
    if [[ "$active_count" -lt "$MAX_CONCURRENT_TRANSFERS" ]]; then
        return 0
    fi
    
    # Moment sûr : l'encodage du fichier courant est fini, aucune barre active.
    flush_transfer_messages

    # Afficher le message d'attente
    if [[ "$NO_PROGRESS" != true ]]; then
        print_status "$(msg MSG_TRANSFER_WAIT "$active_count")" "$YELLOW"
    fi
    
    # Attendre qu'au moins un transfert se termine
    while [[ "$active_count" -ge "$MAX_CONCURRENT_TRANSFERS" ]]; do
        sleep 0.5
        active_count=$(_count_active_transfers)
    done

    flush_transfer_messages

    if [[ "$NO_PROGRESS" != true ]]; then
        print_success "$(msg MSG_TRANSFER_SLOT_AVAILABLE)"
    fi
}

# Attendre que TOUS les transferts en cours soient terminés
# Appelé avant le résumé final et l'analyse VMAF
wait_all_transfers() {
    # Vérifier s'il y a eu des transferts (fichier de PIDs existe et contenait au moins un PID)
    local had_transfers=false
    if [[ -n "$TRANSFER_PIDS_FILE" ]] && [[ -f "$TRANSFER_PIDS_FILE" ]]; then
        # Vérifier si le fichier a contenu des PIDs (taille > 0 initialement)
        # On vérifie le nombre total de lignes (même vides après cleanup)
        local total_lines
        total_lines=$(wc -l < "$TRANSFER_PIDS_FILE" 2>/dev/null | tr -d '[:space:]') || total_lines=0
        if [[ "$total_lines" -gt 0 ]]; then
            had_transfers=true
        fi
    fi
    
    local active_count
    active_count=$(_count_active_transfers)

    # Notification Discord (best-effort) : transferts en attente
    if [[ "$active_count" -gt 0 ]] && [[ "${NASCODE_NOTIFY_TRANSFERS_PENDING_SENT:-0}" != "1" ]]; then
        NASCODE_NOTIFY_TRANSFERS_PENDING_SENT=1
        if declare -f notify_event &>/dev/null; then
            notify_event transfers_pending "$active_count" || true
        fi
    fi
    
    # Messages des transferts déjà terminés pendant le dernier encodage.
    flush_transfer_messages

    # Si aucun transfert actif ET aucun transfert lancé, sortir silencieusement
    if [[ "$active_count" -eq 0 ]] && [[ "$had_transfers" == false ]]; then
        return 0
    fi
    
    # Si des transferts ont été lancés mais sont déjà terminés
    if [[ "$active_count" -eq 0 ]] && [[ "$had_transfers" == true ]]; then
        if [[ "$NO_PROGRESS" != true ]]; then
            echo ""
            print_transfer_complete
        fi

        # Notification Discord (best-effort) : transferts terminés
        if [[ "${NASCODE_NOTIFY_TRANSFERS_DONE_SENT:-0}" != "1" ]]; then
            NASCODE_NOTIFY_TRANSFERS_DONE_SENT=1
            if declare -f notify_event &>/dev/null; then
                notify_event transfers_done || true
            fi
        fi
        return 0
    fi
    
    # Des transferts sont encore en cours
    if [[ "$NO_PROGRESS" != true ]]; then
        print_transfer_start "$active_count"
    fi

    # Attendre tous les transferts
    local has_status_updates=false
    while [[ "$active_count" -gt 0 ]]; do
        sleep 0.5
        local new_count
        new_count=$(_count_active_transfers)

        # Afficher la progression si le nombre a changé
        if [[ "$new_count" -ne "$active_count" ]]; then
            flush_transfer_messages
        fi
        if [[ "$new_count" -ne "$active_count" ]] && [[ "$NO_PROGRESS" != true ]]; then
            if [[ "$new_count" -gt 0 ]]; then
                print_status "$(msg MSG_TRANSFER_REMAINING "$new_count")" "$MAGENTA"
                has_status_updates=true
            fi
        fi
        active_count="$new_count"
    done

    if [[ "$NO_PROGRESS" != true ]]; then
        # Si des lignes de progression ont été affichées, ajouter un saut pour
        # séparer de la box finale. Sinon, le saut de print_transfer_start
        # suffit déjà — éviterait sinon un double saut de ligne disgracieux.
        if [[ "$has_status_updates" == true ]]; then
            echo ""
        fi
        print_transfer_complete
    fi

    # Notification Discord (best-effort) : transferts terminés
    if [[ "${NASCODE_NOTIFY_TRANSFERS_DONE_SENT:-0}" != "1" ]]; then
        NASCODE_NOTIFY_TRANSFERS_DONE_SENT=1
        if declare -f notify_event &>/dev/null; then
            notify_event transfers_done || true
        fi
    fi
}

###########################################################
# TRANSFERT ASYNCHRONE
###########################################################

# Lancer un transfert en arrière-plan
# Usage: start_async_transfer <tmp_output> <final_output> <file_original> <callback_data>
# callback_data: données pour le logging (checksum_before|size_before_mb|size_before_bytes|tmp_input|ffmpeg_log_temp)
start_async_transfer() {
    local tmp_output="$1"
    local final_output="$2"
    local file_original="$3"
    local callback_data="$4"
    
    # Lancer le transfert dans un sous-shell en arrière-plan.
    # Sa sortie va dans un fichier .part, renommé en .msg une fois le transfert
    # fini (fichier fermé) : flush_transfer_messages n'affiche que des messages
    # complets. Sans dossier de messages, la sortie reste sur le terminal.
    local msg_base=""
    [[ -n "${TRANSFER_MSG_DIR:-}" && -d "$TRANSFER_MSG_DIR" ]]         && msg_base="$TRANSFER_MSG_DIR/$(date +%s)_${RANDOM}_${RANDOM}"
    (
        if [[ -n "$msg_base" ]]; then
            _transfer_run "$tmp_output" "$final_output" "$file_original" "$callback_data" > "${msg_base}.part" 2>&1 || true
            if [[ -s "${msg_base}.part" ]]; then
                mv -f "${msg_base}.part" "${msg_base}.msg" 2>/dev/null || true
            else
                rm -f "${msg_base}.part" 2>/dev/null || true
            fi
        else
            _transfer_run "$tmp_output" "$final_output" "$file_original" "$callback_data" || true
        fi
    ) &
    
    local transfer_pid=$!
    _add_transfer_pid "$transfer_pid"
    
    if [[ "$NO_PROGRESS" != true ]]; then
        print_info "$(msg MSG_TRANSFER_BG_STARTED)" >&2
    fi
}

# Corps d'un transfert : déplacement, journal, vérification.
# Usage: _transfer_run <tmp_output> <final_output> <file_original> <callback_data>
_transfer_run() {
    local tmp_output="$1"
    local final_output="$2"
    local file_original="$3"
    local callback_data="$4"
    local checksum_before size_before_mb size_before_bytes tmp_input ffmpeg_log_temp
    # Extraire les données du callback
    IFS='|' read -r checksum_before size_before_mb size_before_bytes tmp_input ffmpeg_log_temp <<< "$callback_data"
    
    # Effectuer le déplacement/copie
    local final_actual move_status
    final_actual=$(_finalize_try_move "$tmp_output" "$final_output" "$file_original")
    move_status=$?
    
    # Effectuer le logging et la vérification d'intégrité
    _finalize_log_and_verify "$file_original" "$final_actual" "$tmp_input" "$ffmpeg_log_temp" "$checksum_before" "$size_before_mb" "$size_before_bytes" "$final_output" "$move_status"
}

###########################################################
# NETTOYAGE
###########################################################

# Nettoyer les ressources de transfert à la fin du script
cleanup_transfers() {
    # Attendre tous les transferts
    wait_all_transfers
    
    # Supprimer le fichier de PIDs
    if [[ -n "$TRANSFER_PIDS_FILE" ]] && [[ -f "$TRANSFER_PIDS_FILE" ]]; then
        rm -f "$TRANSFER_PIDS_FILE" 2>/dev/null || true
    fi

    # wait_all_transfers a déjà affiché les messages : on retire le dossier
    # (et un éventuel .part d'un transfert tué).
    if [[ -n "${TRANSFER_MSG_DIR:-}" ]] && [[ -d "$TRANSFER_MSG_DIR" ]]; then
        flush_transfer_messages
        rm -rf "$TRANSFER_MSG_DIR" 2>/dev/null || true
    fi
}
