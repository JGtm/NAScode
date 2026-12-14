#!/bin/bash
###########################################################
# FINALISATION ET RÉSULTATS
# Note: Les fonctions de résumé (show_summary, etc.) sont dans lib/summary.sh
#
# NOTE: Ce module n'active pas `set -euo pipefail` car :
# 1. Le point d'entrée (nascode) l'active globalement
# 2. Les opérations de déplacement/nettoyage peuvent échouer
#    partiellement (comportement géré par le code)
# 3. Les modules sont sourcés, pas exécutés directement
###########################################################

###########################################################
# DÉPLACEMENT DU FICHIER CONVERTI
###########################################################

# Transfère tmp_output vers final_output de façon ATOMIQUE et vérifiée.
#
# Problème résolu : la destination est typiquement un montage NAS (autre
# filesystem que /tmp), donc `mv` = copy+unlink interruptible. Écrire
# directement sur le nom final laissait, en cas de kill (Ctrl+C → kill du
# process group), un fichier TRONQUÉ portant le nom final — que le run suivant
# considérait comme une sortie valide (skip définitif). Corruption silencieuse.
#
# Stratégie : on écrit dans "${final}.partial", on vérifie la taille, puis on
# rename .partial → final (même filesystem = rename atomique, jamais tronqué).
# Un kill pendant la copie laisse un .partial (jamais pris pour la sortie
# finale) ; une taille incohérente met le fichier en quarantaine ".corrupt-*"
# au lieu de le publier.
#
# Renvoie le chemin réel utilisé sur stdout.
# Codes retour : 0=publié OK | 1=repli dossier fallback | 2=échec (tmp gardé)
#                3=taille incohérente, mis en quarantaine (NON publié)
# Usage : _finalize_try_move <tmp_output> <final_output> <file_original>
_finalize_try_move() {
    local tmp_output="$1"
    local final_output="$2"
    local file_original="$3"

    local max_try="${MOVE_RETRY_MAX_TRY:-3}"
    local retry_sleep="${MOVE_RETRY_SLEEP_SECONDS:-2}"
    local partial="${final_output}.partial"

    # Taille attendue, capturée AVANT tout déplacement (tmp_output disparaît après).
    local expected_bytes
    expected_bytes=$(get_file_size_bytes "$tmp_output")

    # Nettoyer un éventuel .partial résiduel d'un run précédent interrompu.
    rm -f "$partial" 2>/dev/null || true

    # Acheminer tmp_output → .partial (mv puis cp+rm), avec retries.
    local staged=false
    local try=0
    while [[ $try -lt $max_try ]]; do
        if mv "$tmp_output" "$partial" 2>/dev/null; then
            staged=true
            break
        fi
        try=$((try+1))
        [[ "$retry_sleep" != "0" ]] && sleep "$retry_sleep"
    done
    if [[ "$staged" != true ]]; then
        try=0
        while [[ $try -lt $max_try ]]; do
            if cp "$tmp_output" "$partial" 2>/dev/null; then
                rm -f "$tmp_output" 2>/dev/null || true
                staged=true
                break
            fi
            try=$((try+1))
            [[ "$retry_sleep" != "0" ]] && sleep "$retry_sleep"
        done
    fi

    if [[ "$staged" == true ]]; then
        # Vérifier la taille AVANT de publier. Un transfert tronqué (kill,
        # disque plein, hoquet NAS) est attrapé ici et n'est jamais publié.
        local actual_bytes
        actual_bytes=$(get_file_size_bytes "$partial")
        if [[ "$expected_bytes" -gt 0 && "$actual_bytes" -ne "$expected_bytes" ]]; then
            # Quarantaine : on ne supprime pas (unique exemplaire converti), on
            # renomme pour analyse et on signale l'échec.
            local corrupt_target="${final_output}.corrupt-$(date +%Y%m%d_%H%M%S)_$$"
            mv "$partial" "$corrupt_target" 2>/dev/null || true
            printf "%s" "$corrupt_target"
            return 3
        fi
        # Publication atomique (rename même filesystem que la destination finale).
        if mv "$partial" "$final_output" 2>/dev/null; then
            printf "%s" "$final_output"
            return 0
        fi
        # Le rename a échoué (rare) : la donnée vérifiée reste dans .partial.
        printf "%s" "$partial"
        return 2
    fi

    # Repli local : dossier fallback (impossible d'atteindre la destination).
    local local_fallback_dir="${FALLBACK_DIR:-$HOME/Conversion_failed_uploads}"
    mkdir -p "$local_fallback_dir" 2>/dev/null || true
    local fallback_target
    fallback_target="$local_fallback_dir/$(basename "$final_output")"
    if mv "$tmp_output" "$fallback_target" 2>/dev/null; then
        printf "%s" "$fallback_target"
        return 1
    fi
    if cp "$tmp_output" "$fallback_target" 2>/dev/null; then
        rm -f "$tmp_output" 2>/dev/null || true
        printf "%s" "$fallback_target"
        return 1
    fi

    # Ultime repli : laisser le temporaire et l'utiliser
    printf "%s" "$tmp_output"
    return 2
}

###########################################################
# CONSERVATION DES MÉTADONNÉES (mtime/atime)
###########################################################

# Réplique la mtime + atime du fichier source sur le fichier final.
# Utilise touch -r (POSIX). La date de création (btime/crtime) n'est pas
# modifiable via les outils userspace standards sur Linux et n'est donc
# pas préservée — seul le mtime intéresse les indexeurs courants (Plex,
# Jellyfin, etc.).
#
# Usage: _finalize_preserve_mtime <file_original> <final_actual>
# Retour : 0 si succès, 1 si l'option est désactivée ou si touch a échoué
#          (cause loggée dans LOG_SESSION). N'interrompt jamais le pipeline.
_finalize_preserve_mtime() {
    local file_original="$1"
    local final_actual="$2"

    [[ "${KEEP_METADATA:-false}" != true ]] && return 1

    if [[ ! -e "$file_original" ]]; then
        if [[ -n "${LOG_SESSION:-}" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') | KEEP_METADATA | $file_original → $final_actual | status:SKIPPED reason:source_missing" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        return 1
    fi

    if [[ ! -e "$final_actual" ]]; then
        if [[ -n "${LOG_SESSION:-}" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') | ERROR KEEP_METADATA | $file_original → $final_actual | reason:target_missing" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        return 1
    fi

    if touch -r "$file_original" "$final_actual" 2>/dev/null; then
        if [[ -n "${LOG_SESSION:-}" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') | KEEP_METADATA | $file_original → $final_actual | status:OK" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        return 0
    fi

    if [[ -n "${LOG_SESSION:-}" ]]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') | ERROR KEEP_METADATA | $file_original → $final_actual | reason:touch_failed" >> "$LOG_SESSION" 2>/dev/null || true
    fi
    return 1
}

###########################################################
# REMPLACEMENT DE L'ORIGINAL (--replace)
###########################################################

# Marqueur "<copie locale>.replace-pending" : posé à côté de la copie locale tant
# que son remplacement n'a pas abouti. Contenu : taille en octets de la source
# d'origine. (Suffixe écrit en dur : les fonctions sont aussi exportées vers des
# shells enfants, où une variable de module n'existerait pas.)

# Remplace le fichier source par sa version convertie, à côté de l'original.
# Appelé uniquement après un transfert vérifié (status OK/SKIPPED).
#
# Garde-fous (le moindre doute → on garde l'original, rien n'est supprimé) :
#   - sortie redirigée vers _Heavier ou plus lourde que la source ;
#   - durée vidéo de la sortie différente de la source (cf. compare_video_durations) ;
#   - un autre fichier porte déjà le nom cible (ex: .mp4 → .mkv existant) ;
#   - copie vers le NAS tronquée.
# Publication atomique : copie vers "<cible>.partial" (même dossier que la
# source), vérification de taille, puis rename. L'original n'est supprimé
# qu'une fois la cible en place (cas d'une extension différente).
#
# Usage : _finalize_replace_original <file_original> <final_actual>
# Retour : 0 remplacé | 1 désactivé | 2 refusé/échec (original conservé)
_finalize_replace_original() {
    local file_original="$1"
    local final_actual="$2"

    [[ "${REPLACE_ORIGINAL:-false}" != true ]] && return 1

    local reason=""
    local heavy_root="${OUTPUT_DIR%/}${HEAVY_OUTPUT_DIR_SUFFIX:-_Heavier}"
    local original_bytes=0 converted_bytes=0

    if [[ ! -f "$file_original" ]]; then
        reason="source_missing"
    elif [[ ! -f "$final_actual" ]]; then
        reason="output_missing"
    elif [[ -n "${OUTPUT_DIR:-}" && "$(_posix_drive_path "$final_actual")" == "$(_posix_drive_path "$heavy_root")"/* ]]; then
        reason="heavier_output"
    else
        original_bytes=$(get_file_size_bytes "$file_original")
        converted_bytes=$(get_file_size_bytes "$final_actual")
        if [[ "$converted_bytes" -le 0 || "$converted_bytes" -ge "$original_bytes" ]]; then
            reason="not_smaller"
        fi
    fi

    if [[ -z "$reason" ]]; then
        local durations duration_rc=0
        durations=$(compare_video_durations "$file_original" "$final_actual") || duration_rc=$?
        if [[ "$duration_rc" -eq 2 ]]; then
            reason="duration_unknown"
        elif [[ "$duration_rc" -ne 0 ]]; then
            reason="duration_mismatch(${durations%|*}s/${durations#*|}s)"
        fi
    fi

    local target=""
    if [[ -z "$reason" ]]; then
        target="$(dirname "$file_original")/$(basename "$final_actual")"
        if [[ "$target" != "$file_original" && -e "$target" ]]; then
            reason="target_exists"
        fi
    fi

    if [[ -z "$reason" ]]; then
        local partial="${target}.partial"
        rm -f "$partial" 2>/dev/null || true
        if ! cp "$final_actual" "$partial" 2>/dev/null; then
            reason="copy_failed"
        elif [[ "$(get_file_size_bytes "$partial")" -ne "$converted_bytes" ]]; then
            reason="copy_truncated"
        else
            [[ "${KEEP_METADATA:-false}" == true ]] && touch -r "$file_original" "$partial" 2>/dev/null
            if ! mv -f "$partial" "$target" 2>/dev/null; then
                reason="rename_failed"
            fi
        fi
        [[ -n "$reason" ]] && rm -f "$partial" 2>/dev/null
    fi

    # Sortie plus lourde : l'original est conservé comme prévu, ce n'est pas une
    # erreur (la redirection est déjà journalisée en HEAVY_OUTPUT_REDIRECT).
    [[ "$reason" == "heavier_output" ]] && return 2

    if [[ -n "$reason" ]]; then
        print_warning "$(msg MSG_FINAL_REPLACE_REFUSED "$reason" "$(basename "$file_original")")"
        if [[ -n "${LOG_SESSION:-}" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') | ERROR REPLACE | $file_original -> ${target:-$final_actual} | reason:$reason" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        _attempts_note_error "$file_original"
        return 2
    fi

    # Cible en place : supprimer l'original s'il portait un autre nom, puis
    # la copie locale devenue inutile.
    [[ "$target" != "$file_original" ]] && rm -f "$file_original" 2>/dev/null
    rm -f "$final_actual" "${final_actual}.replace-pending" 2>/dev/null || true

    if [[ "${NO_PROGRESS:-false}" != true ]]; then
        print_success "$(msg MSG_FINAL_REPLACED "$target")"
    fi
    if [[ -n "${LOG_SESSION:-}" ]]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') | REPLACED | $file_original -> $target | size:${original_bytes}B->${converted_bytes}B" >> "$LOG_SESSION" 2>/dev/null || true
    fi
    return 0
}

# Termine un remplacement resté en attente : la copie convertie est déjà dans
# OUTPUT_DIR (coupure pendant la copie vers le NAS, ou refus passager au run
# précédent) et l'original est toujours en place. Aucun réencodage : les
# garde-fous de _finalize_replace_original s'appliquent tels quels.
#
# La reprise exige le marqueur posé par le run qui a produit la copie, et une
# source de la même taille qu'alors. Une copie sans marqueur (ancien run sans
# --replace) ou une source changée entre-temps (autre fichier du même nom) ne
# sont jamais utilisées pour écraser un original.
#
# Usage : _finalize_resume_replace <file_original> <copie_locale>
# Retour : 0 remplacé | 1 non applicable | 2 refusé (copie locale conservée)
_finalize_resume_replace() {
    local file_original="$1"
    local local_copy="$2"

    [[ "${REPLACE_ORIGINAL:-false}" == true ]] || return 1
    [[ "${DRYRUN:-false}" == true || "${SAMPLE_MODE:-false}" == true ]] && return 1
    [[ -f "$file_original" && -f "$local_copy" ]] || return 1

    local marker="${local_copy}.replace-pending"
    [[ -f "$marker" ]] || return 1

    # Tailles lues avant le remplacement, qui change la source.
    local src_bytes out_bytes expected_bytes=""
    src_bytes=$(get_file_size_bytes "$file_original")
    out_bytes=$(get_file_size_bytes "$local_copy")
    IFS= read -r expected_bytes < "$marker" 2>/dev/null || true
    if [[ ! "$expected_bytes" =~ ^[0-9]+$ || "$expected_bytes" -le 0 || "$expected_bytes" -ne "$src_bytes" ]]; then
        if [[ -n "${LOG_SESSION:-}" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') | WARNING: REPLACE_RESUME_SKIPPED | $file_original | reason:source_changed (${expected_bytes:-?}B->${src_bytes}B)" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        return 1
    fi

    _finalize_replace_original "$file_original" "$local_copy" || return 2

    # SUCCESS : le film compte dans le résumé du run, comme une conversion publiée.
    if [[ -n "${LOG_SESSION:-}" ]]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') | REPLACE_RESUMED | $file_original <- $local_copy" >> "$LOG_SESSION" 2>/dev/null || true
        echo "$(date '+%Y-%m-%d %H:%M:%S') | SUCCESS | $file_original → $local_copy | $((src_bytes / 1048576))MB → $((out_bytes / 1048576))MB" >> "$LOG_SESSION" 2>/dev/null || true
    fi
    if declare -f atomic_add_int_to_file &>/dev/null; then
        [[ -n "${TOTAL_SIZE_BEFORE_FILE:-}" ]] && atomic_add_int_to_file "$TOTAL_SIZE_BEFORE_FILE" "$src_bytes"
        [[ -n "${TOTAL_SIZE_AFTER_FILE:-}" ]] && atomic_add_int_to_file "$TOTAL_SIZE_AFTER_FILE" "$out_bytes"
    fi
    if declare -f attempts_record &>/dev/null; then
        attempts_record converted "$file_original" "$src_bytes" "$out_bytes"
    fi
    return 0
}

###########################################################
# VÉRIFICATION D'INTÉGRITÉ ET LOGGING
###########################################################

# Nettoyage local des artefacts temporaires et calculs de taille/checksum.
# Supprime le log ffmpeg d'un fichier et ses dérivés (<log>.pass1, <log>.hwaccel,
# <log>.pass1.hwaccel...). Le motif n'est appliqué qu'à un chemin de log
# reconnu : un chemin vide ne doit jamais devenir « .* » dans le dossier courant.
# Usage : _finalize_remove_ffmpeg_logs <ffmpeg_log_temp>
_finalize_remove_ffmpeg_logs() {
    local log="${1:-}"
    [[ -n "$log" && "$log" == *_err.log ]] || { [[ -n "$log" ]] && rm -f -- "$log" 2>/dev/null; return 0; }
    rm -f -- "$log" "$log".* 2>/dev/null || true
    return 0
}

# Usage : _finalize_log_and_verify <file_original> <final_actual> <tmp_input> <ffmpeg_log_temp> <checksum_before> <size_before_mb> <size_before_bytes> <final_intended> <move_status>
_finalize_log_and_verify() {
    local file_original="$1"
    local final_actual="$2"
    local tmp_input="$3"
    local ffmpeg_log_temp="$4"
    local checksum_before="$5"
    local size_before_mb="$6"
    local size_before_bytes="${7:-0}"
    local final_intended="${8:-}"
    local move_status="${9:-0}"

    # Nettoyer les artefacts temporaires liés à l'entrée et au log ffmpeg
    rm -f "$tmp_input" 2>/dev/null || true
    _finalize_remove_ffmpeg_logs "$ffmpeg_log_temp"

    # Taille après (en MB et en octets)
    local size_after_mb=0 size_after_bytes=0
    if [[ -e "$final_actual" ]]; then
        size_after_mb=$(du -m "$final_actual" 2>/dev/null | awk '{print $1}') || size_after_mb=0
        size_after_bytes=$(get_file_size_bytes "$final_actual")
    fi

    local size_comparison="${size_before_mb}MB → ${size_after_mb}MB"

    if [[ "$size_after_mb" -ge "$size_before_mb" ]]; then
        if [[ -n "$LOG_SESSION" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') | WARNING: $(msg MSG_LOG_HEAVIER_FILE) ($size_comparison). | $file_original" >> "$LOG_SESSION" 2>/dev/null || true
        fi
    fi

    # Si le transfert ne s'est pas fait vers la destination prévue, le signaler comme erreur.
    # move_status: 0=OK vers destination, 1=fallback, 2=échec (temporaire)
    if [[ "$move_status" != "0" ]]; then
        if [[ -n "$LOG_SESSION" ]]; then
            local intended_msg="${final_intended:-$final_actual}"
            echo "$(date '+%Y-%m-%d %H:%M:%S') | ERROR TRANSFER_FALLBACK | $file_original -> $intended_msg | actual:$final_actual | move_status:$move_status" >> "$LOG_SESSION" 2>/dev/null || true
        fi
    fi

    # Log success (conversion OK) — même si le transfert a dû passer par un fallback, on garde la trace.
    # Exception : statut 3 = quarantaine (taille incohérente), ce n'est pas un succès.
    if [[ "$move_status" != "3" ]] && [[ -n "$LOG_SESSION" ]]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') | SUCCESS | $file_original → $final_actual | $size_comparison" >> "$LOG_SESSION" 2>/dev/null || true
    fi

    # Vérification d'intégrité : d'abord comparer la taille exacte (rapide), puis checksum si nécessaire
    local verify_status="OK"
    local checksum_after=""
    
    # Nettoyer le checksum_before (supprimer espaces/newlines parasites)
    checksum_before="${checksum_before//[$'\n\r\t ']/}"
    
    if [[ "$move_status" == "3" ]]; then
        # _finalize_try_move a détecté une taille incohérente et a mis le fichier
        # en quarantaine (.corrupt-*) sans publier la sortie finale.
        verify_status="QUARANTINED"
    elif [[ ! -e "$final_actual" ]]; then
        verify_status="TRANSFER_FAILED"
    elif [[ "$size_before_bytes" -gt 0 && "$size_after_bytes" -gt 0 && "$size_before_bytes" -ne "$size_after_bytes" ]]; then
        # Taille différente = transfert incomplet ou corrompu
        verify_status="SIZE_MISMATCH"
    elif [[ -n "$checksum_before" ]]; then
        # Taille identique, vérifier le checksum
        checksum_after=$(compute_sha256 "$final_actual" 2>/dev/null || echo "")
        # Nettoyer le checksum_after également
        checksum_after="${checksum_after//[$'\n\r\t ']/}"
        if [[ -z "$checksum_after" ]]; then
            verify_status="NO_CHECKSUM"
        elif [[ "$checksum_before" != "$checksum_after" ]]; then
            verify_status="MISMATCH"
        fi
    elif [[ -z "$checksum_before" ]]; then
        verify_status="SKIPPED"
    fi

    # Écrire uniquement dans les logs : VERIFY
    if [[ -n "$LOG_SESSION" ]]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') | VERIFY | $file_original → $final_actual | size:${size_before_bytes}B->${size_after_bytes}B | checksum:${checksum_before:-NA}/${checksum_after:-NA} | status:${verify_status}" >> "$LOG_SESSION" 2>/dev/null || true
    fi

    # Conservation des dates fichier (mtime/atime) si --keep-metadata est actif.
    # On ne tente la copie de mtime que si le fichier final est utilisable.
    if [[ "$verify_status" == "OK" || "$verify_status" == "SKIPPED" ]]; then
        _finalize_preserve_mtime "$file_original" "$final_actual" || true
    fi

    # Enregistrer pour analyse VMAF ultérieure (sera traité après toutes les
    # conversions). Uniquement si la sortie est intègre : pas de VMAF sur un
    # transfert échoué ou un fichier mis en quarantaine.
    # Avec --replace, la source et la copie locale disparaissent : pas de VMAF.
    if [[ "$verify_status" == "OK" || "$verify_status" == "SKIPPED" ]] \
        && [[ "${REPLACE_ORIGINAL:-false}" != true ]] \
        && declare -f _queue_vmaf_analysis &>/dev/null; then
        _queue_vmaf_analysis "$file_original" "$final_actual"
    fi

    # En cas de problème, journaliser dans le log d'erreur
    if [[ "$verify_status" != "OK" && "$verify_status" != "SKIPPED" ]]; then
        if [[ -n "$LOG_SESSION" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') | ERROR ${verify_status} | $file_original -> $final_actual | size:${size_before_bytes}B->${size_after_bytes}B | checksum:${checksum_before:-NA}/${checksum_after:-NA}" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        _attempts_note_error "$file_original"
    fi

    # --- Comptabiliser les gains de place (uniquement si conversion réussie) ---
    # Note: size_before_mb vient du fichier original, size_after_bytes du fichier converti
    if [[ "$verify_status" == "OK" || "$verify_status" == "SKIPPED" ]] && [[ -e "$final_actual" ]]; then
        # Taille originale en octets (convertir depuis MB ou recalculer si le fichier existe encore)
        local original_size_bytes=0
        if [[ -e "$file_original" ]]; then
            original_size_bytes=$(get_file_size_bytes "$file_original")
        else
            # Fichier original supprimé, estimer depuis size_before_mb
            original_size_bytes=$((size_before_mb * 1024 * 1024))
        fi
        
        # Incrémenter les compteurs de façon robuste (flock si dispo, sinon lock portable).
        if declare -f atomic_add_int_to_file &>/dev/null; then
            [[ -n "${TOTAL_SIZE_BEFORE_FILE:-}" ]] && atomic_add_int_to_file "$TOTAL_SIZE_BEFORE_FILE" "$original_size_bytes"
            [[ -n "${TOTAL_SIZE_AFTER_FILE:-}" ]] && atomic_add_int_to_file "$TOTAL_SIZE_AFTER_FILE" "$size_after_bytes"
        fi
    fi

    # Issue à noter au journal des tentatives (reprise). Les tailles sont lues
    # ici, avant --replace, qui change la source.
    # Sortie dans _Heavier = tentative sans gain suffisant, à ne pas refaire.
    local attempt_result="" attempt_src_bytes=0
    if [[ "$verify_status" == "OK" || "$verify_status" == "SKIPPED" ]] && [[ -e "$final_actual" ]]; then
        local heavy_root="${OUTPUT_DIR%/}${HEAVY_OUTPUT_DIR_SUFFIX:-_Heavier}"
        attempt_result="converted"
        [[ -n "${OUTPUT_DIR:-}" && "$(_posix_drive_path "$final_actual")" == "$(_posix_drive_path "$heavy_root")"/* ]] && attempt_result="heavier"
        [[ -e "$file_original" ]] && attempt_src_bytes=$(get_file_size_bytes "$file_original")
    fi

    # --replace : une fois les compteurs calculés sur l'original.
    # replaced : true = original remplacé | false = refusé ou non tenté.
    local replaced=false
    if [[ "$verify_status" == "OK" || "$verify_status" == "SKIPPED" ]] && [[ "$move_status" == "0" ]]; then
        # Marqueur de remplacement en attente : lie la copie locale à la source
        # dont elle est issue (taille). Sans lui, aucune reprise au run suivant.
        if [[ "${REPLACE_ORIGINAL:-false}" == true && "$attempt_result" == "converted" ]]; then
            printf '%s\n' "$attempt_src_bytes" > "${final_actual}.replace-pending" 2>/dev/null || true
        fi
        _finalize_replace_original "$file_original" "$final_actual" && replaced=true
    fi

    # Journal : avec --replace, « converted » n'est noté qu'une fois l'original
    # remplacé. Une coupure pendant la copie vers le NAS ne note donc rien : le
    # film reste dans la queue et le remplacement reprend au lancement suivant
    # depuis la copie locale (cf. _finalize_resume_replace). Un refus a déjà
    # noté son erreur.
    if [[ -n "$attempt_result" ]] && declare -f attempts_record &>/dev/null; then
        if [[ "$attempt_result" == "heavier" || "${REPLACE_ORIGINAL:-false}" != true || "$replaced" == true ]]; then
            attempts_record "$attempt_result" "$file_original" "$attempt_src_bytes" "$size_after_bytes"
        fi
    fi

    return 0
}

###########################################################
# CONTRÔLE DE COMPLÉTUDE DE LA SORTIE
###########################################################

# Vérifie qu'un encodage terminé sans erreur couvre bien tout le film, avant
# toute publication : ffmpeg sort en code 0 sur une entrée tronquée.
# Une sortie rejetée est supprimée (la source reste intacte et le prochain
# run la reconvertira, puisqu'aucune sortie n'est publiée).
#
# Source illisible (NAS) : on compare à la copie locale. Si aucune référence
# n'est lisible, on publie sans conclure ; --replace refusera faute de durée.
#
# Usage : _finalize_output_duration_ok <file_original> <tmp_input> <tmp_output> <ffmpeg_log_temp>
# Retour : 0 poursuivre la finalisation | 1 sortie rejetée
_finalize_output_duration_ok() {
    local file_original="$1"
    local tmp_input="$2"
    local tmp_output="$3"
    local ffmpeg_log_temp="$4"

    # Extrait volontairement court, interruption et sortie absente : traités ailleurs.
    [[ "${SAMPLE_MODE:-false}" == true ]] && return 0
    [[ -n "${STOP_FLAG:-}" && -f "$STOP_FLAG" ]] && return 0
    [[ -f "$tmp_output" ]] || return 0

    local durations rc=0
    durations=$(compare_video_durations "$file_original" "$tmp_output") || rc=$?
    if [[ "$rc" -eq 2 && -z "${durations%|*}" && -f "$tmp_input" ]]; then
        rc=0
        durations=$(compare_video_durations "$tmp_input" "$tmp_output") || rc=$?
    fi

    local dur_ref="${durations%|*}" dur_out="${durations#*|}"
    if [[ "$rc" -eq 0 ]]; then
        return 0
    fi
    if [[ "$rc" -eq 2 && -z "$dur_ref" && -n "$dur_out" ]]; then
        if [[ -n "${LOG_SESSION:-}" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') | WARNING: DURATION_UNVERIFIED | $file_original" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        return 0
    fi

    print_error "$(msg MSG_CONV_INCOMPLETE "${dur_ref:-?}" "${dur_out:-?}" "$(basename "$file_original")")"
    if [[ -n "${LOG_SESSION:-}" ]]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') | ERROR DURATION | $file_original | source:${dur_ref:-?}s output:${dur_out:-?}s" >> "$LOG_SESSION" 2>/dev/null || true
    fi
    _attempts_note_error "$file_original"
    rm -f "$tmp_input" "$tmp_output" 2>/dev/null || true
    _finalize_remove_ffmpeg_logs "$ffmpeg_log_temp"
    return 1
}

###########################################################
# FINALISATION CONVERSION SUCCÈS
###########################################################

# Fonction principale de finalisation (regroupe l'affichage, le déplacement, le logging)
# Le transfert est lancé en arrière-plan pour ne pas bloquer les conversions suivantes
_finalize_conversion_success() {
    local filename="$1"
    local file_original="$2"
    local tmp_input="$3"
    local tmp_output="$4"
    local final_output="$5"
    local ffmpeg_log_temp="$6"
    local size_before_mb="$7"

    # Si un marqueur d'arrêt global existe, ne pas finaliser normalement.
    # IMPORTANT: On garde tmp_output si le fichier existe pour ne pas perdre le travail.
    # Le fichier sera nettoyé au prochain lancement ou manuellement récupéré.
    if [[ -f "$STOP_FLAG" ]]; then
        rm -f "$tmp_input" 2>/dev/null || true
        _finalize_remove_ffmpeg_logs "$ffmpeg_log_temp"
        # Avertir si un fichier converti risque d'être perdu
        if [[ -f "$tmp_output" ]]; then
            print_warning "$(msg MSG_CONV_INTERRUPTED "$tmp_output")"
            # Log pour récupération manuelle si besoin
            if [[ -n "$LOG_SESSION" ]]; then
                echo "$(date '+%Y-%m-%d %H:%M:%S') | $(msg MSG_FINAL_INTERRUPTED) | $file_original -> $tmp_output ($(msg MSG_FINAL_TEMP_KEPT))" >> "$LOG_SESSION" 2>/dev/null || true
            fi
        fi
        return 1
    fi

    # Métriques de fin de fichier — calculées même en headless car la notif
    # Discord les utilise (cf. ci-dessous).
    local elapsed_display="N/A"
    local start_for_file="${FILE_START_TS:-${START_TS:-}}"
    if [[ -n "${start_for_file:-}" ]] && [[ "${start_for_file}" =~ ^[0-9]+$ ]]; then
        local end_ts
        end_ts=$(date +%s)
        elapsed_display=$(format_duration_compact "$((end_ts - start_for_file))")
    fi

    local before_fmt="" after_fmt="" size_part=""
    if [[ "${SAMPLE_MODE:-false}" != true ]]; then
        local before_bytes=0 after_bytes=0
        if [[ -e "$file_original" ]]; then
            before_bytes=$(get_file_size_bytes "$file_original")
        elif [[ -n "${size_before_mb:-}" ]] && [[ "${size_before_mb}" =~ ^[0-9]+$ ]]; then
            before_bytes=$((size_before_mb * 1024 * 1024))
        fi
        if [[ -e "$tmp_output" ]]; then
            after_bytes=$(get_file_size_bytes "$tmp_output")
        fi
        before_fmt=$(_format_size_bytes_compact "$before_bytes")
        after_fmt=$(_format_size_bytes_compact "$after_bytes")
        size_part=" | ${before_fmt} → ${after_fmt}"
    fi

    # Notification Discord (best-effort) : fin fichier. Émise INCONDITIONNELLEMENT
    # — y compris en --no-progress / -Q (headless), précisément le cas cron où
    # Discord est le seul retour. Auparavant piégée dans le bloc NO_PROGRESS, elle
    # rendait l'événement "fichier terminé" muet alors que "fichier démarré"
    # partait, créant une asymétrie déroutante.
    if declare -f notify_event &>/dev/null; then
        if [[ "${SAMPLE_MODE:-false}" == true ]]; then
            notify_event file_completed "${elapsed_display}" "" "" || true
        else
            notify_event file_completed "${elapsed_display}" "${before_fmt:-}" "${after_fmt:-}" || true
        fi
    fi

    # Affichage console (uniquement si la progression est activée).
    if [[ "$NO_PROGRESS" != true ]]; then
        print_success "$(msg MSG_FINAL_CONV_DONE "$elapsed_display")${size_part}"
    fi

    # Vérifier que le fichier de sortie temporaire existe
    if [[ ! -f "$tmp_output" ]]; then
        print_error "$(msg MSG_CONV_TMP_NOT_FOUND "$tmp_output")"
        if [[ -n "$LOG_SESSION" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') | ERROR MISSING_OUTPUT | $file_original -> $tmp_output ($(msg MSG_FINAL_TEMP_MISSING))" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        _attempts_note_error "$file_original"
        rm -f "$tmp_input" 2>/dev/null || true
        _finalize_remove_ffmpeg_logs "$ffmpeg_log_temp"
        return 1
    fi

    # checksum et taille exacte avant déplacement (pour vérification intégrité)
    local checksum_before size_before_bytes
    checksum_before=$(compute_sha256 "$tmp_output" 2>/dev/null || echo "")
    size_before_bytes=$(get_file_size_bytes "$tmp_output")

    # Gestion des sorties "lourdes" : si la sortie n'apporte pas assez de gain (ou grossit),
    # rediriger vers un dossier séparé (OUTPUT_DIR + suffix) en conservant l'arborescence.
    local final_output_target="$final_output"
    if [[ "${HEAVY_OUTPUT_ENABLED:-true}" == true ]] && [[ "${SAMPLE_MODE:-false}" != true ]]; then
        local original_bytes encoded_bytes
        original_bytes=0
        encoded_bytes=0

        if [[ -e "$file_original" ]]; then
            original_bytes=$(get_file_size_bytes "$file_original")
        elif [[ -n "${size_before_mb:-}" ]] && [[ "${size_before_mb}" =~ ^[0-9]+$ ]]; then
            original_bytes=$((size_before_mb * 1024 * 1024))
        fi
        if [[ -e "$tmp_output" ]]; then
            encoded_bytes=$(get_file_size_bytes "$tmp_output")
        fi

        local min_savings="${HEAVY_MIN_SAVINGS_PERCENT:-10}"
        if [[ "$min_savings" =~ ^[0-9]+$ ]] && [[ "$original_bytes" -gt 0 ]] && [[ "$encoded_bytes" -gt 0 ]]; then
            local savings_percent
            savings_percent=$(((original_bytes - encoded_bytes) * 100 / original_bytes))

            if [[ "$encoded_bytes" -ge "$original_bytes" || "$savings_percent" -lt "$min_savings" ]]; then
                # --replace : l'original ne sera pas remplacé par une sortie sans
                # gain, et la garder dans _Heavier ne ferait qu'occuper le disque.
                # On la supprime ; le journal des tentatives suffit à ne pas
                # refaire l'essai.
                if [[ "${REPLACE_ORIGINAL:-false}" == true ]] && declare -f attempts_record &>/dev/null; then
                    print_warning "$(msg MSG_CONV_GAIN_DISCARDED)"
                    if [[ -n "$LOG_SESSION" ]]; then
                        echo "$(date '+%Y-%m-%d %H:%M:%S') | HEAVY_OUTPUT_DISCARDED | $file_original | savings:${savings_percent}% (threshold:${min_savings}%)" >> "$LOG_SESSION" 2>/dev/null || true
                        # SKIPPED : le film compte dans les « Ignorés » du résumé du run.
                        echo "$(date '+%Y-%m-%d %H:%M:%S') | SKIPPED (Insufficient gain, output deleted) | $file_original" >> "$LOG_SESSION" 2>/dev/null || true
                    fi
                    attempts_record heavier "$file_original" "$original_bytes" "$encoded_bytes"
                    rm -f "$tmp_input" "$tmp_output" 2>/dev/null || true
                    _finalize_remove_ffmpeg_logs "$ffmpeg_log_temp"
                    return 0
                fi
                if declare -f compute_heavy_output_path &>/dev/null; then
                    local heavy_target
                    heavy_target=$(compute_heavy_output_path "$final_output" "$OUTPUT_DIR" 2>/dev/null || echo "")
                    if [[ -n "$heavy_target" ]]; then
                        final_output_target="$heavy_target"
                        mkdir -p "$(dirname "$final_output_target")" 2>/dev/null || true

                        if declare -f print_heavy_output_redirect &>/dev/null; then
                            print_heavy_output_redirect "$final_output_target"
                        else
                            print_warning "$(msg MSG_CONV_GAIN_REDIRECT "$final_output_target")"
                        fi

                        if [[ -n "$LOG_SESSION" ]]; then
                            echo "$(date '+%Y-%m-%d %H:%M:%S') | HEAVY_OUTPUT_REDIRECT | $file_original -> $final_output_target | savings:${savings_percent}% (threshold:${min_savings}%)" >> "$LOG_SESSION" 2>/dev/null || true
                        fi
                    fi
                fi
            fi
        fi
    fi

    # Vérifier si le système de transfert asynchrone est initialisé
    if [[ -n "${TRANSFER_PIDS_FILE:-}" ]] && declare -f start_async_transfer &>/dev/null; then
        # Attendre qu'un slot de transfert soit disponible (max 2 simultanés)
        wait_for_transfer_slot
        
        # Préparer les données de callback pour le transfert asynchrone
        # Format: checksum_before|size_before_mb|size_before_bytes|tmp_input|ffmpeg_log_temp
        local callback_data="${checksum_before}|${size_before_mb}|${size_before_bytes}|${tmp_input}|${ffmpeg_log_temp}"
        
        # Lancer le transfert en arrière-plan
        start_async_transfer "$tmp_output" "$final_output_target" "$file_original" "$callback_data"
    else
        # Mode synchrone (fallback si transfert asynchrone non initialisé)
        # Déplacer / copier / fallback et récupérer le chemin réel
        local final_actual move_status
        final_actual=$(_finalize_try_move "$tmp_output" "$final_output_target" "$file_original")
        move_status=$?

        # Nettoyage, logs et vérifications
        _finalize_log_and_verify "$file_original" "$final_actual" "$tmp_input" "$ffmpeg_log_temp" "$checksum_before" "$size_before_mb" "$size_before_bytes" "$final_output_target" "$move_status"
    fi
}

###########################################################
# FINALISATION CONVERSION ERREUR
###########################################################

_finalize_conversion_error() {
    local filename="$1"
    local file_original="$2"
    local tmp_input="$3"
    local tmp_output="$4"
    local ffmpeg_log_temp="$5"
    
    if [[ ! -f "$STOP_FLAG" ]]; then
        print_error "$(msg MSG_CONV_FAILED "$filename")"
    fi
    _attempts_note_error "$file_original"
    if [[ -n "$LOG_SESSION" ]]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') | ERROR ffmpeg | $file_original" >> "$LOG_SESSION" 2>/dev/null || true
        echo "--- $(msg MSG_FINAL_FFMPEG_ERROR) ---" >> "$LOG_SESSION" 2>/dev/null || true
        # Échec en pass 1 : ffmpeg a écrit dans <log>.pass1, le log principal n'existe pas
        local err_log="$ffmpeg_log_temp"
        if [[ -n "$err_log" && ! -s "$err_log" && -s "${err_log}.pass1" ]]; then
            err_log="${err_log}.pass1"
        fi
        if [[ -n "$err_log" ]] && [[ -f "$err_log" ]] && [[ -s "$err_log" ]]; then
            cat "$err_log" >> "$LOG_SESSION" 2>/dev/null || true
        else
            echo "(Log error: ffmpeg_log_temp='$ffmpeg_log_temp' exists=$([ -f "$ffmpeg_log_temp" ] && echo 'YES' || echo 'NO'))" >> "$LOG_SESSION" 2>/dev/null || true
        fi
        echo "-------------------------------" >> "$LOG_SESSION" 2>/dev/null || true
    fi
    rm -f "$tmp_input" "$tmp_output" 2>/dev/null
    _finalize_remove_ffmpeg_logs "$ffmpeg_log_temp"
}

###########################################################
# DRY RUN AVANCÉ (Comparaison et Anomalies de nommage)
###########################################################

dry_run_compare_names() {
    # /dev/tty seulement s'il est réellement ouvrable en écriture (cf. run_tests.sh) :
    # sous MSYS et en non-interactif, -w peut passer alors que l'open échoue.
    local TTY_DEV="/dev/tty"
    if ! { : >"$TTY_DEV"; } 2>/dev/null; then
        TTY_DEV="/dev/null"
    fi
    local LOG_FILE="$LOG_DRYRUN_COMPARISON"

    ask_question "$(msg MSG_FINAL_SHOW_COMPARISON)"
    read -r response
    
    case "$response" in
        [oO]|[yY]|'')
            {
                print_header "$(msg MSG_FINAL_FILENAME_SIM_TITLE)"
            } | tee -a "$LOG_FILE"
            
            local total_files
            total_files=$(count_null_separated "$QUEUE")
            local count=0
            local anomaly_count=0
            
            while IFS= read -r -d $'\0' file_original; do
                local filename_raw
                filename_raw=$(basename "$file_original")
                local filename
                filename=$(echo "$filename_raw" | tr -d '\r\n')
                local base_name="${filename%.*}"
                
                local relative_path="${file_original#$SOURCE}"
                relative_path="${relative_path#/}"
                local relative_dir
                relative_dir=$(dirname "$relative_path")
                local final_dir="$OUTPUT_DIR/$relative_dir"

                # Suffixe effectif (par fichier) : inclut bitrate adapté + résolution.
                # Fallback : si les fonctions ne sont pas chargées, on garde SUFFIX_STRING.
                local effective_suffix="$SUFFIX_STRING"
                if [[ -n "$SUFFIX_STRING" ]] && declare -f get_video_stream_props &>/dev/null && declare -f _build_effective_suffix_for_dims &>/dev/null; then
                    local stream_props
                    stream_props=$(get_video_stream_props "$file_original")
                    local input_width input_height _pix_fmt
                    IFS='|' read -r input_width input_height _pix_fmt <<< "$stream_props"
                    effective_suffix=$(_build_effective_suffix_for_dims "$input_width" "$input_height")
                fi

                if [[ "$DRYRUN" == true ]]; then
                    effective_suffix="${effective_suffix}${DRYRUN_SUFFIX}"
                fi

                local final_output="$final_dir/${base_name}${effective_suffix}.mkv"
                local final_output_basename
                final_output_basename=$(basename "$final_output")

                # --- PRÉPARATION POUR LA VÉRIFICATION D'ANOMALIE ---
                local generated_base_name="${final_output_basename%.mkv}"
                
                # 1. RETRAIT DU SUFFIXE DRY RUN (toujours en premier car il est le dernier ajouté)
                if [[ "$DRYRUN" == true ]]; then
                    generated_base_name="${generated_base_name%"$DRYRUN_SUFFIX"}"
                fi
                
                # 2. RETRAIT DU SUFFIXE EFFECTIF (par fichier)
                if [[ -n "$effective_suffix" ]]; then
                    local effective_suffix_no_dryrun="$effective_suffix"
                    if [[ "$DRYRUN" == true ]]; then
                        effective_suffix_no_dryrun="${effective_suffix_no_dryrun%"$DRYRUN_SUFFIX"}"
                    fi
                    generated_base_name="${generated_base_name%"$effective_suffix_no_dryrun"}"
                fi

                count=$((count + 1))
                
                {
                    echo -e "[ $count / $total_files ]"
                    
                    local anomaly_message=""
                    
                    # --- VÉRIFICATION D'ANOMALIE ---
                    if [[ "$base_name" != "$generated_base_name" ]]; then
                        anomaly_count=$((anomaly_count + 1))
                        anomaly_message="$(msg MSG_FINAL_ANOMALY_DETECTED)"
                    fi

                    if [[ -n "$anomaly_message" ]]; then
                        echo "$anomaly_message"
                        echo -e "${RED}  $anomaly_message${NOCOLOR}" > "$TTY_DEV"
                    fi
                    
                    # Affichage des noms
                    printf "  ${ORANGE}%-10s${NOCOLOR} : %s\n" "ORIGINAL" "$filename"
                    printf "  ${GREEN}%-10s${NOCOLOR}    : %s\n" "$(msg MSG_FINAL_GENERATED)" "$final_output_basename"
                    
                    echo ""
                
                } | tee -a "$LOG_FILE"
                
            done < "$QUEUE"
            
            # AFFICHAGE ET LOG DU RÉSUMÉ DES ANOMALIES
            {
                echo "-------------------------------------------"
                if [[ "$anomaly_count" -gt 0 ]]; then
                    msg MSG_FINAL_ANOMALY_COUNT "$anomaly_count"
                    echo ""
                    msg MSG_FINAL_ANOMALY_HINT
                else
                    printf " ${GREEN}$(msg MSG_FINAL_NO_ANOMALY)${NOCOLOR}"
                fi
				echo ""
                echo "-------------------------------------------"
            } | tee -a "$LOG_FILE"         
            ;;
        [nN]|*)
            msg MSG_FINAL_COMPARE_IGNORED
            ;;
    esac
}
