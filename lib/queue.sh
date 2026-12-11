#!/bin/bash
###########################################################
# GESTION DE LA FILE D'ATTENTE
# Construction, tri et traitement de la queue de fichiers
# Note: Les fonctions d'index sont dans lib/index.sh
# Note: Les fonctions de compteurs sont dans lib/counters.sh
#
# NOTE: Ce module n'active pas `set -euo pipefail` car :
# 1. Le point d'entrée (nascode) l'active globalement
# 2. Certaines fonctions utilisent des codes retour non-zéro
#    intentionnels pour indiquer des états (ex: queue vide)
# 3. Les modules sont sourcés, pas exécutés directement
###########################################################

# Variables pour stocker les options actives (affichage groupé)
_LIMIT_MESSAGE=""
_LIMIT_MODE=""

###########################################################
# VALIDATION DU FICHIER QUEUE
###########################################################

# Valide qu'un fichier queue est bien formé (non vide, format null-separated).
# Utilisé pour les queues personnalisées (-q) et la validation interne.
validate_queue_file() {
    local queue_file="$1"
    
    if [[ ! -f "$queue_file" ]]; then
        print_error "$(msg MSG_QUEUE_FILE_NOT_FOUND "$queue_file")"
        return 1
    fi
    
    if [[ ! -s "$queue_file" ]]; then
        print_error "$(msg MSG_QUEUE_FILE_EMPTY)"
        return 1
    fi
    
    local file_count
    file_count=$(count_null_separated "$queue_file")
    if [[ $file_count -eq 0 ]]; then
        print_error "$(msg MSG_QUEUE_FORMAT_INVALID)"
        return 1
    fi
    
    local test_read
    test_read=$(head -c 100 "$queue_file" | tr '\0' '\n' | head -1)
    if [[ -z "$test_read" ]] && [[ $file_count -gt 0 ]]; then
        print_info "$(msg MSG_QUEUE_VALID "$file_count")"
    else
        print_success "$(msg MSG_QUEUE_VALIDATED "$queue_file")"
    fi
    
    return 0
}

###########################################################
# CONSTRUCTION DE LA QUEUE À PARTIR DE L'INDEX
###########################################################

_build_queue_from_index() {
    # Construction de la QUEUE à partir de l'INDEX (fichier permanent)
    # Appliquer le mode de tri configuré via SORT_MODE

    # Appliquer un filtre taille (si demandé) AVANT le tri.
    # Cela s'applique aussi quand un index existant est conservé.
    # Retire aussi les films déjà tentés sans gain avec les mêmes paramètres
    # (journal des tentatives, lib/attempts.sh), listés dans ATTEMPTS_SKIPPED_FILE.
    ATTEMPTS_SKIPPED_FILE="$LOG_DIR/.attempts_skipped_${EXECUTION_TIMESTAMP:-0}"
    _emit_index_lines() {
        {
            if [[ "${MIN_SIZE_BYTES:-0}" -gt 0 ]]; then
                awk -F'\t' -v min="$MIN_SIZE_BYTES" '$1+0 >= min {print}' "$INDEX"
            else
                cat "$INDEX"
            fi
        } | if declare -f attempts_filter_index_lines &>/dev/null; then
            attempts_filter_index_lines "$ATTEMPTS_SKIPPED_FILE"
        else
            cat
        fi
    }

    case "$SORT_MODE" in
        size_desc)
            # Trier par taille décroissante (par défaut)
            _emit_index_lines | sort -nrk1,1 | cut -f2- | tr '\n' '\0' > "$QUEUE"
            ;;
        size_asc)
            # Trier par taille croissante
            _emit_index_lines | sort -nk1,1 | cut -f2- | tr '\n' '\0' > "$QUEUE"
            ;;
        name_asc)
            # Trier par nom de fichier ascendant (utilise la 2ème colonne : chemin)
            _emit_index_lines | sort -t$'\t' -k2,2 | cut -f2- | tr '\n' '\0' > "$QUEUE"
            ;;
        name_desc)
            # Trier par nom de fichier descendant
            _emit_index_lines | sort -t$'\t' -k2,2 -r | cut -f2- | tr '\n' '\0' > "$QUEUE"
            ;;
        *)
            # Mode inconnu -> repli sur size_desc
            _emit_index_lines | sort -nrk1,1 | cut -f2- | tr '\n' '\0' > "$QUEUE"
            ;;
    esac
}

# Annonce les films retirés par le journal des tentatives et les note dans le
# log de session. Notés FILTERED et non SKIPPED : déjà traités lors d'un
# lancement précédent, ils ne sont pas recomptés dans SKIP au résumé.
_report_attempts_skipped() {
    local f="${ATTEMPTS_SKIPPED_FILE:-}"
    [[ -n "$f" && -f "$f" ]] || return 0
    local nh nc ns
    nh=$(grep -c $'^H	' "$f" 2>/dev/null) || nh=0
    nc=$(grep -c $'^C	' "$f" 2>/dev/null) || nc=0
    ns=$(grep -c $'^S	' "$f" 2>/dev/null) || ns=0
    if (( nh + nc + ns > 0 )); then
        if [[ -n "${LOG_SESSION:-}" ]]; then
            local now kind p
            now=$(date '+%Y-%m-%d %H:%M:%S')
            while IFS=$'	' read -r kind p; do
                case "$kind" in
                    H) echo "$now | FILTERED (Already tried, no gain) | $p" ;;
                    C) echo "$now | FILTERED (Already converted) | $p" ;;
                    S) echo "$now | FILTERED (Already skipped, no conversion needed) | $p" ;;
                esac
            done < "$f" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        if [[ "${NO_PROGRESS:-false}" != true ]]; then
            (( nh > 0 )) && print_info "$(msg MSG_ATTEMPTS_SKIPPED "$nh")"
            (( nc > 0 )) && print_info "$(msg MSG_ATTEMPTS_SKIPPED_CONVERTED "$nc")"
            (( ns > 0 )) && print_info "$(msg MSG_ATTEMPTS_SKIPPED_OPTIMIZED "$ns")"
        fi
    fi
    rm -f "$f" 2>/dev/null || true
    return 0
}

# Retire de l'INDEX réutilisé les fichiers qui n'existent plus (supprimés,
# renommés, remplacés par une version d'une autre extension). Sans ce tri, ils
# revenaient à chaque lancement avec « Fichier introuvable ».
# Si aucun fichier n'est trouvé, la source est sans doute injoignable :
# l'INDEX est laissé tel quel.
# Chaque dossier de l'INDEX est lu une seule fois : tester les fichiers un par
# un coûtait ~0,15 s chacun sur un partage réseau (~2 min pour 730 films),
# contre quelques secondes pour lister la vingtaine de dossiers concernés.
_prune_missing_from_index() {
    [[ -s "${INDEX:-}" ]] || return 0
    local present="$INDEX.present" missing="$INDEX.missing" listing="$INDEX.listing"
    local dir

    if [[ "${NO_PROGRESS:-false}" != true ]]; then
        print_status "$(msg MSG_QUEUE_CHECKING_INDEX "$(grep -c . "$INDEX" || true)")"
    fi

    # Dossier d'un chemin de l'INDEX ("." sans dossier, "/" à la racine).
    # Les "//" sont ramenés à "/" pour comparer : une SOURCE finie par "/" les
    # produit à l'indexation, pas au listage d'un dossier.
    local awk_lib='
        function norm(s) { gsub(/\/\/+/, "/", s); return s }
        function path_of(line,   p) { p = substr(line, index(line, "\t") + 1); gsub(/\r/, "", p); return p }
        function dir_of(p,   d) {
            if (p !~ /\//) return "."
            d = p; sub(/\/[^\/]*$/, "", d); sub(/\/+$/, "", d)
            return d == "" ? "/" : d
        }'

    # Fichiers présents dans les dossiers cités par l'INDEX. Un dossier dont le
    # listage échoue (droits, coupure réseau) est noté à part : ses films sont
    # gardés, comme avant, plutôt que retirés à tort.
    local failed="$INDEX.unlisted"
    : > "$listing"
    : > "$failed"
    while IFS= read -r dir; do
        [[ -d "$dir" ]] || continue
        if ! find "$dir" -mindepth 1 -maxdepth 1 -type f -print >> "$listing" 2>/dev/null; then
            printf '%s\n' "$dir" >> "$failed"
        fi
    done < <(LC_ALL=C awk "$awk_lib"'
        NF { d = dir_of(path_of($0)); if (!(d in seen)) { seen[d] = 1; print d } }' "$INDEX")

    # Chemins passés par l'environnement : awk -v interpréterait les "\".
    IDX_PRESENT="$present" IDX_MISSING="$missing" IDX_LISTING="$listing" IDX_FAILED="$failed" \
    LC_ALL=C awk "$awk_lib"'
        BEGIN {
            present = ENVIRON["IDX_PRESENT"]; missing = ENVIRON["IDX_MISSING"]
            listing = ENVIRON["IDX_LISTING"]; failed = ENVIRON["IDX_FAILED"]
            while ((getline l < listing) > 0) found[norm(l)] = 1
            close(listing)
            while ((getline l < failed) > 0) unlisted[l] = 1
            close(failed)
            printf "" > present; printf "" > missing
        }
        NF {
            p = path_of($0); q = norm(p)
            # Chemin sans dossier (index ancien ou fait à la main) : find écrit "./nom"
            if ((q in found) || (p !~ /\// && ("./" p) in found) || (dir_of(p) in unlisted)) print > present
            else print p > missing
        }' "$INDEX"
    rm -f "$listing" "$failed" 2>/dev/null || true

    local n_missing n_present
    n_missing=$(wc -l < "$missing" | tr -d '[:space:]')
    n_present=$(wc -l < "$present" | tr -d '[:space:]')
    if (( n_missing > 0 && n_present > 0 )); then
        mv -f "$present" "$INDEX"
        cut -f2- "$INDEX" > "$INDEX_READABLE"
        if [[ -n "${LOG_SESSION:-}" ]]; then
            local now
            now=$(date '+%Y-%m-%d %H:%M:%S')
            while IFS= read -r path; do
                echo "$now | FILTERED (File not found, removed from index) | $path"
            done < "$missing" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        [[ "${NO_PROGRESS:-false}" != true ]] && print_info "$(msg MSG_QUEUE_MISSING_PRUNED "$n_missing")"
    fi
    rm -f "$present" "$missing" 2>/dev/null || true
    return 0
}

###########################################################
# LIMITATIONS ET FILTRES
###########################################################

_apply_queue_limitations() {
    # APPLICATION DE LA LIMITATION (Unifiée, s'applique à la queue prête, peu importe sa source)
    local limit_count=$LIMIT_FILES
    
    if [[ "$limit_count" -eq 0 ]]; then
        return 0
    fi
    
    # Stocker les informations de limitation pour affichage groupé
    if [[ "$RANDOM_MODE" == true ]]; then
        _LIMIT_MESSAGE="$(msg MSG_QUEUE_LIMIT_RANDOM "$limit_count")"
        _LIMIT_MODE="random"
    else
        _LIMIT_MESSAGE="$(msg MSG_QUEUE_LIMIT_NORMAL "$limit_count")"
        _LIMIT_MODE="normal"
    fi
    
    local tmp_limit="$QUEUE.limit"
    local queue_content
    
    # Lire la queue (séparée par \0) et la convertir en lignes pour le traitement
    queue_content=$(tr '\0' '\n' < "$QUEUE")
    
    # Appliquer le tri (aléatoire si random) et la limite.
    # La liste complète passe par un fichier avant `head` : avec une grosse queue
    # (plusieurs centaines de Ko), `printf ... | head -n N` fait recevoir SIGPIPE à printf
    # quand head se ferme, et pipefail + errexit tuaient le script sans message (exit 141).
    local tmp_all="$QUEUE.limit.all"
    if [[ "$RANDOM_MODE" == true ]]; then
        # Mode RANDOM : Tri aléatoire puis limitation
        printf '%s\n' "$queue_content" | shuffle_lines > "$tmp_all"
    else
        # Mode Normal : Limitation du haut de la liste (déjà triée par taille décroissante)
        printf '%s\n' "$queue_content" > "$tmp_all"
    fi
    head -n "$limit_count" "$tmp_all" | tr '\n' '\0' > "$tmp_limit"
    rm -f "$tmp_all"

    mv "$tmp_limit" "$QUEUE"
}

_validate_queue_not_empty() {										   
    if ! [[ -s "$QUEUE" ]]; then
        msg MSG_QUEUE_NO_FILES
        exit 0
    fi

    local file_count
    file_count=$(count_null_separated "$QUEUE")
    if [[ "$file_count" -eq 0 ]]; then
        print_error "$(msg MSG_QUEUE_FORMAT_INVALID)"
        exit 1
    fi
}

_display_random_mode_selection() {													
    if [[ "$RANDOM_MODE" != true ]] || [[ "$NO_PROGRESS" == true ]]; then
        return 0
    fi

    local random_label
    random_label=$(msg MSG_QUEUE_RANDOM_SELECTED)
    if declare -f ui_print_raw &>/dev/null; then
        ui_print_raw "\n  ${CYAN}📋 ${random_label}${NOCOLOR}"
        ui_print_raw "  ${DIM}─────────────────────────────────────────────${NOCOLOR}"
    else
        echo -e "\n  ${CYAN}📋 ${random_label}${NOCOLOR}"
        echo -e "  ${DIM}─────────────────────────────────────────────${NOCOLOR}"
    fi
    tr '\0' '\n' < "$QUEUE" | sed 's|.*/||' | nl -w2 -s'. ' | sed 's/^/  /'

    if declare -f ui_print_raw &>/dev/null; then
        ui_print_raw ""
    else
        echo ""
    fi
}

_create_readable_queue_copy() {																							  
    tr '\0' '\n' < "$QUEUE" > "$LOG_DIR/Queue_readable_${EXECUTION_TIMESTAMP}.txt"
}

###########################################################
# AFFICHAGE DES OPTIONS ACTIVES (GROUPÉ)
###########################################################

# Affiche toutes les options actives dans un encadré après les questions interactives
_show_active_options() {
    [[ "$NO_PROGRESS" == true ]] && return 0
    
    local options=()
    
    # Chemins source et destination (toujours affichés)
    options+=("$(format_option_source "$SOURCE")")
    options+=("$(format_option_dest "$OUTPUT_DIR")")
    
    # Nombre de fichiers à traiter (seulement sans limite, car compteur actif)
    if [[ "${LIMIT_FILES:-0}" -eq 0 ]] && [[ -f "$QUEUE" ]]; then
        local file_count
        file_count=$(count_null_separated "$QUEUE")
        if [[ "$file_count" -gt 0 ]]; then
            options+=("$(format_option_file_count "$file_count")")
        fi
    fi
    
    # Option Dry-run (en premier car très important)
    if [[ "$DRYRUN" == true ]]; then
        options+=("$(format_option_dryrun)")
    fi
    
    # Codec vidéo (toujours affiché)
    options+=("$(format_option_video)")
    
    # Option VMAF
    if [[ "$VMAF_ENABLED" == true && "$HAS_LIBVMAF" -eq 1 ]]; then
        options+=("$(format_option_vmaf)")
    fi
    
    # Option Mode échantillon
    if [[ "$SAMPLE_MODE" == true ]]; then
        options+=("$(format_option_sample)")
    fi
    
    # Option Codec Audio (si différent de copy)
    if [[ "${AUDIO_CODEC:-copy}" != "copy" ]]; then
        options+=("$(format_option_audio)")
    fi

    # Ordre de tri de la queue
    options+=("$(format_option_sort_mode)")

    # Option Mode aléatoire
    if [[ "${RANDOM_MODE:-false}" == true ]]; then
        options+=("$(format_option_random_mode)")
    fi
    
    # Option Limitation
    if [[ -n "$_LIMIT_MESSAGE" ]]; then
        options+=("$(format_option_limit "$_LIMIT_MESSAGE" "$_LIMIT_MODE")")
    fi

    # Option LIMIT_FPS (HFR) - toujours affiché en mode série/film
    if [[ "${CONVERSION_MODE:-serie}" != "adaptatif" ]]; then
        options+=("$(format_option_limit_fps)")
    fi

    # Option KEEP_METADATA (conservation des dates/métadonnées source)
    if [[ "${KEEP_METADATA:-false}" == true ]]; then
        options+=("$(format_option_keep_metadata)")
    fi

    if [[ "${RETRY_HEAVIER:-false}" == true ]]; then
        options+=("$(format_option_retry_heavier)")
    fi

    # Afficher seulement si au moins une option est active
    if [[ ${#options[@]} -gt 0 ]]; then
        print_active_options "${options[@]}"
    fi
}

###########################################################
# FONCTION PRINCIPALE DE CONSTRUCTION DE LA QUEUE
###########################################################

build_queue() {
    # Étape 1 : Gestion de l'INDEX (source de vérité)
    # Note: fonctions _handle_custom_queue, _handle_existing_index, _generate_index
    # sont définies dans lib/index.sh
    
    # Priorité 1 : Utiliser une queue personnalisée (crée INDEX)
    if _handle_custom_queue; then
        _prune_missing_from_index
    # Priorité 2 : Réutiliser l'INDEX existant (avec demande à l'utilisateur)
    elif _handle_existing_index; then
        # L'INDEX existant a été accepté : il peut citer des fichiers disparus depuis
        _prune_missing_from_index
    # Priorité 3 : Générer un nouvel INDEX
    else
        _generate_index
    fi
    
    # Journal des tentatives : amorçage unique depuis _Heavier, puis position
    # de départ (les lignes au-delà seront écrites par ce run).
    if declare -f attempts_seed_from_heavy &>/dev/null; then
        attempts_seed_from_heavy || true
        ATTEMPTS_START_LINE=$(wc -l < "$(_attempts_file)" 2>/dev/null | tr -d '[:space:]') || ATTEMPTS_START_LINE=0
        export ATTEMPTS_START_LINE="${ATTEMPTS_START_LINE:-0}"
    fi

    # Étape 2 : Construire la QUEUE à partir de l'INDEX (tri par taille décroissante)
    _build_queue_from_index
    _report_attempts_skipped
    
    # Sauvegarder la queue complète avant limitation (pour alimentation dynamique)
    cp -f "$QUEUE" "$QUEUE.full" 2>/dev/null || true
    
    # Étape 3 : Appliquer les limitations (limit, random)
    _apply_queue_limitations
    
    # Étape 4 : Afficher les options actives (après les questions interactives)
    _show_active_options
    
    # Étape 5 : Finalisation et validation
    _validate_queue_not_empty
    _display_random_mode_selection
    _create_readable_queue_copy
}
