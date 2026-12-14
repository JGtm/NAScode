#!/usr/bin/env bats
###########################################################
# TESTS RÉGRESSION - Finalisation / transferts
# But: éviter le cas "sortie manquante" + résumé à 0.
###########################################################

load 'test_helper'

setup() {
    setup_test_env

    # Environnement minimal
    export SCRIPT_DIR="$PROJECT_ROOT"
    source "$LIB_DIR/ui.sh"
    source "$LIB_DIR/utils.sh"

    # Logs isolés par test (ne pas dépendre de logging.sh qui force ./logs)
    export LOG_SUCCESS="$TEST_TEMP_DIR/success.log"
    export LOG_SKIPPED="$TEST_TEMP_DIR/skipped.log"
    export LOG_ERROR="$TEST_TEMP_DIR/error.log"
    export LOG_SESSION="$LOG_ERROR"
    export SUMMARY_FILE="$TEST_TEMP_DIR/summary.log"
    : > "$LOG_SUCCESS"
    : > "$LOG_SKIPPED"
    : > "$LOG_ERROR"
    : > "$SUMMARY_FILE"

    # Fichiers compteurs pour le gain de place
    export TOTAL_SIZE_BEFORE_FILE="$TEST_TEMP_DIR/.total_size_before"
    export TOTAL_SIZE_AFTER_FILE="$TEST_TEMP_DIR/.total_size_after"
    echo "0" > "$TOTAL_SIZE_BEFORE_FILE"
    echo "0" > "$TOTAL_SIZE_AFTER_FILE"

    # Désactiver les waits longs dans _finalize_try_move
    export MOVE_RETRY_MAX_TRY=1
    export MOVE_RETRY_SLEEP_SECONDS=0

    # Stubs pour éviter des dépendances
    process_vmaf_queue() { :; }

    # Charger les modules testés
    source "$LIB_DIR/summary.sh"
    source "$LIB_DIR/media_probe.sh"
    source "$LIB_DIR/finalize.sh"
}

teardown() {
    teardown_test_env
}

@test "_finalize_try_move: fallback utilise bien le nom final et retourne 1" {
    export FALLBACK_DIR="$TEST_TEMP_DIR/fallback"

    local tmp_output="$TEST_TEMP_DIR/tmp_out.bin"
    printf 'data' > "$tmp_output"

    local final_output="$TEST_TEMP_DIR/does_not_exist/out.mkv"

    run _finalize_try_move "$tmp_output" "$final_output" "/src/orig.mkv"
    [ "$status" -eq 1 ]

    local expected="$FALLBACK_DIR/out.mkv"
    [ "$output" = "$expected" ]
    [ -f "$expected" ]
}

@test "_finalize_try_move: publie atomiquement et ne laisse pas de .partial" {
    local tmp_output="$TEST_TEMP_DIR/tmp_out.bin"
    printf 'hello world data' > "$tmp_output"

    local dest_dir="$TEST_TEMP_DIR/dest"
    mkdir -p "$dest_dir"
    local final_output="$dest_dir/out.mkv"

    run _finalize_try_move "$tmp_output" "$final_output" "/src/orig.mkv"
    [ "$status" -eq 0 ]
    [ "$output" = "$final_output" ]

    # Sortie publiée, intègre, et aucun artefact .partial / tmp résiduel
    [ -f "$final_output" ]
    [ ! -f "${final_output}.partial" ]
    [ ! -f "$tmp_output" ]
    [ "$(cat "$final_output")" = "hello world data" ]
}

@test "_finalize_try_move: taille incohérente → quarantaine .corrupt, ne publie pas (statut 3)" {
    # Stub déterministe par chemin (un compteur ne survivrait pas aux sous-shells
    # de substitution de commande) : la source tmp "pèse" 100, le .partial acheminé
    # "paraît" tronqué à 50 → mismatch détecté AVANT publication.
    get_file_size_bytes() {
        case "$1" in
            *.partial) echo 50 ;;
            *)         echo 100 ;;
        esac
    }

    local tmp_output="$TEST_TEMP_DIR/tmp_out.bin"
    printf 'data' > "$tmp_output"
    local dest_dir="$TEST_TEMP_DIR/dest"
    mkdir -p "$dest_dir"
    local final_output="$dest_dir/out.mkv"

    run _finalize_try_move "$tmp_output" "$final_output" "/src/orig.mkv"
    [ "$status" -eq 3 ]

    # La sortie finale n'est JAMAIS publiée ; pas de .partial résiduel
    [ ! -f "$final_output" ]
    [ ! -f "${final_output}.partial" ]
    # Un fichier de quarantaine existe et c'est le chemin retourné
    [[ "$output" == "${final_output}.corrupt-"* ]]
    ls "${dest_dir}"/out.mkv.corrupt-* >/dev/null 2>&1
}

@test "_finalize_log_and_verify: move_status=3 → ERROR QUARANTINED, ni SUCCESS ni queue VMAF" {
    local corrupt="$TEST_TEMP_DIR/out.mkv.corrupt-x"
    printf 'partialdata' > "$corrupt"  # 11 octets

    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    printf 'x' > "$tmp_input"
    printf 'log' > "$ffmpeg_log_temp"

    export VMAF_QUEUE_FILE="$TEST_TEMP_DIR/.vmaf_queue"
    : > "$VMAF_QUEUE_FILE"
    # Détecte tout appel indu à la mise en queue VMAF
    _queue_vmaf_analysis() { echo "QUEUED" >> "$VMAF_QUEUE_FILE"; }

    _finalize_log_and_verify "/src/orig.mkv" "$corrupt" "$tmp_input" "$ffmpeg_log_temp" "" 1 11 "$TEST_TEMP_DIR/out.mkv" 3

    # Erreur de quarantaine loggée
    run grep -F "| ERROR QUARANTINED |" "$LOG_SESSION"
    [ "$status" -eq 0 ]
    # Pas de SUCCESS pour un fichier quarantiné
    run grep -F "| SUCCESS |" "$LOG_SESSION"
    [ "$status" -ne 0 ]
    # Pas de mise en queue VMAF
    [ ! -s "$VMAF_QUEUE_FILE" ]
}

@test "_finalize_log_and_verify: fichier final manquant -> ERROR TRANSFER_FAILED et show_summary compte une erreur" {
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    printf 'x' > "$tmp_input"
    printf 'ffmpeg' > "$ffmpeg_log_temp"

    # final_actual n'existe pas
    local final_actual="$TEST_TEMP_DIR/missing/out.mkv"

    # checksum/tailles "avant" (simulées)
    local checksum_before
    checksum_before=$(printf 'abc' | compute_sha256)

    run _finalize_log_and_verify "/src/orig.mkv" "$final_actual" "$tmp_input" "$ffmpeg_log_temp" "$checksum_before" 1 3 "$TEST_TEMP_DIR/expected/out.mkv" 0
    [ "$status" -eq 0 ]

    # Doit logger une erreur TRANSFER_FAILED
    run grep -F "| ERROR TRANSFER_FAILED |" "$LOG_ERROR"
    [ "$status" -eq 0 ]

    # Résumé: Erreurs >= 1 et pas de "Aucun fichier à traiter"
    export START_TS_TOTAL=1
    run show_summary
    [[ "$output" != *"Aucun fichier à traiter"* ]]

    # Le format du résumé utilise maintenant print_summary_item avec alignement
    run grep -E "Erreurs.*1" "$SUMMARY_FILE"
    [ "$status" -eq 0 ]

    # Le fichier résumé ne doit pas contenir de codes couleurs ANSI
    run grep -q $'\x1b' "$SUMMARY_FILE"
    [ "$status" -ne 0 ]
}

###########################################################
# Tests gain de place (space savings)
###########################################################

@test "_format_size_bytes: formate correctement les octets" {
    run _format_size_bytes 500
    [ "$output" = "500 octets" ]
}

@test "_format_size_bytes: formate correctement les Ko" {
    run _format_size_bytes 2048
    [[ "$output" =~ "2.00 Ko" ]]
}

@test "_format_size_bytes: formate correctement les Mo" {
    run _format_size_bytes 5242880
    [[ "$output" =~ "5.00 Mo" ]]
}

@test "_format_size_bytes: formate correctement les Go" {
    run _format_size_bytes 2147483648
    [[ "$output" =~ "2.00 Go" ]]
}

@test "_finalize_log_and_verify: incrémente les compteurs de taille sur succès" {
    # Créer un fichier "original" de 1000 octets
    local file_original="$TEST_TEMP_DIR/original.mkv"
    dd if=/dev/zero of="$file_original" bs=1000 count=1 2>/dev/null
    
    # Créer un fichier "converti" de 500 octets
    local final_actual="$TEST_TEMP_DIR/converted.mkv"
    dd if=/dev/zero of="$final_actual" bs=500 count=1 2>/dev/null
    
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"
    
    # Initialiser les compteurs
    echo "0" > "$TOTAL_SIZE_BEFORE_FILE"
    echo "0" > "$TOTAL_SIZE_AFTER_FILE"
    
    # Appeler la fonction
    _finalize_log_and_verify "$file_original" "$final_actual" "$tmp_input" "$ffmpeg_log_temp" "" 1 0 "$final_actual" 0
    
    # Vérifier que les compteurs ont été incrémentés
    local before=$(cat "$TOTAL_SIZE_BEFORE_FILE")
    local after=$(cat "$TOTAL_SIZE_AFTER_FILE")
    
    [ "$before" -eq 1000 ]
    [ "$after" -eq 500 ]
}

@test "_finalize_log_and_verify: accumule les tailles sur plusieurs fichiers" {
    # Premier fichier : 1000 -> 400
    local file1="$TEST_TEMP_DIR/file1.mkv"
    local conv1="$TEST_TEMP_DIR/conv1.mkv"
    dd if=/dev/zero of="$file1" bs=1000 count=1 2>/dev/null
    dd if=/dev/zero of="$conv1" bs=400 count=1 2>/dev/null
    
    # Deuxième fichier : 2000 -> 800
    local file2="$TEST_TEMP_DIR/file2.mkv"
    local conv2="$TEST_TEMP_DIR/conv2.mkv"
    dd if=/dev/zero of="$file2" bs=2000 count=1 2>/dev/null
    dd if=/dev/zero of="$conv2" bs=800 count=1 2>/dev/null
    
    local tmp="$TEST_TEMP_DIR/tmp.bin"
    local log="$TEST_TEMP_DIR/log.txt"
    touch "$tmp" "$log"
    
    echo "0" > "$TOTAL_SIZE_BEFORE_FILE"
    echo "0" > "$TOTAL_SIZE_AFTER_FILE"
    
    # Simuler deux conversions
    _finalize_log_and_verify "$file1" "$conv1" "$tmp" "$log" "" 1 0 "$conv1" 0
    touch "$tmp" "$log"  # Recréer car supprimés
    _finalize_log_and_verify "$file2" "$conv2" "$tmp" "$log" "" 2 0 "$conv2" 0
    
    local before=$(cat "$TOTAL_SIZE_BEFORE_FILE")
    local after=$(cat "$TOTAL_SIZE_AFTER_FILE")
    
    # Total : 3000 -> 1200
    [ "$before" -eq 3000 ]
    [ "$after" -eq 1200 ]
}

@test "show_summary: affiche l'espace économisé quand des fichiers ont été convertis" {
    # Simuler des conversions réussies
    echo "$(date '+%Y-%m-%d %H:%M:%S') | SUCCESS | /src/a.mkv → /out/a.mkv | 100MB → 40MB" >> "$LOG_SUCCESS"
    echo "$(date '+%Y-%m-%d %H:%M:%S') | SUCCESS | /src/b.mkv → /out/b.mkv | 200MB → 80MB" >> "$LOG_SUCCESS"
    
    # Simuler les compteurs (300 Mo -> 120 Mo = 180 Mo économisés, 60%)
    echo "314572800" > "$TOTAL_SIZE_BEFORE_FILE"  # 300 Mo
    echo "125829120" > "$TOTAL_SIZE_AFTER_FILE"   # 120 Mo
    
    export START_TS_TOTAL=1
    run show_summary
    
    # Vérifier que l'espace économisé est affiché
    [[ "$output" =~ "Espace économisé" ]]
    [[ "$output" =~ "Mo" ]]
}

@test "show_summary: n'affiche pas l'espace économisé si aucune conversion" {
    # Pas de SUCCESS dans les logs
    echo "0" > "$TOTAL_SIZE_BEFORE_FILE"
    echo "0" > "$TOTAL_SIZE_AFTER_FILE"
    
    export START_TS_TOTAL=1
    run show_summary
    
    # Ne doit pas afficher "Espace économisé"
    [[ "$output" != *"Espace économisé"* ]]
}

@test "show_summary: VMAF NA est compté comme anomalie" {
    # Forcer le rendu non-compact pour une vérification stable via SUMMARY_FILE
    export COLUMNS=999
    export VMAF_ENABLED=true

    # Simuler deux lignes VMAF dans le log de session (LOG_SESSION=$LOG_ERROR dans setup)
    echo "$(date '+%Y-%m-%d %H:%M:%S') | VMAF | /src/a.mkv → /out/a.mkv | score:NA | quality:NA" >> "$LOG_SESSION"
    echo "$(date '+%Y-%m-%d %H:%M:%S') | VMAF | /src/b.mkv → /out/b.mkv | score:65.00 | quality:DEGRADE" >> "$LOG_SESSION"

    export START_TS_TOTAL=1
    run show_summary
    [ "$status" -eq 0 ]

    # Doit afficher une anomalie VMAF=2
    run grep -E "VMAF.*2" "$SUMMARY_FILE"
    [ "$status" -eq 0 ]
}

###########################################################
# Tests --keep-metadata (préservation mtime/atime)
###########################################################

# Helper : retourne mtime epoch d'un fichier (portable Linux/macOS).
_get_mtime() {
    local f="$1"
    stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null
}

@test "_finalize_preserve_mtime: KEEP_METADATA=false → ne fait rien et retourne 1" {
    export KEEP_METADATA=false

    local src="$TEST_TEMP_DIR/source.mkv"
    local dst="$TEST_TEMP_DIR/dest.mkv"
    : > "$src"
    sleep 1
    : > "$dst"

    local mtime_dst_before
    mtime_dst_before=$(_get_mtime "$dst")

    run _finalize_preserve_mtime "$src" "$dst"
    [ "$status" -eq 1 ]

    # mtime non modifié
    local mtime_dst_after
    mtime_dst_after=$(_get_mtime "$dst")
    [ "$mtime_dst_before" = "$mtime_dst_after" ]

    # Aucune trace KEEP_METADATA dans les logs
    run grep -F "KEEP_METADATA" "$LOG_SESSION"
    [ "$status" -ne 0 ]
}

@test "_finalize_preserve_mtime: KEEP_METADATA=true réplique le mtime de la source" {
    export KEEP_METADATA=true

    local src="$TEST_TEMP_DIR/source.mkv"
    local dst="$TEST_TEMP_DIR/dest.mkv"
    : > "$src"
    # Forcer un mtime ancien sur la source
    touch -t 202001011200.00 "$src"
    sleep 1
    : > "$dst"

    local mtime_src
    mtime_src=$(_get_mtime "$src")
    local mtime_dst_before
    mtime_dst_before=$(_get_mtime "$dst")
    [ "$mtime_src" != "$mtime_dst_before" ]

    run _finalize_preserve_mtime "$src" "$dst"
    [ "$status" -eq 0 ]

    local mtime_dst_after
    mtime_dst_after=$(_get_mtime "$dst")
    [ "$mtime_dst_after" = "$mtime_src" ]

    # Trace OK loggée
    run grep -F "| KEEP_METADATA |" "$LOG_SESSION"
    [ "$status" -eq 0 ]
    run grep -F "status:OK" "$LOG_SESSION"
    [ "$status" -eq 0 ]
}

@test "_finalize_preserve_mtime: source manquante → SKIPPED loggé, pas d'erreur" {
    export KEEP_METADATA=true

    local src="$TEST_TEMP_DIR/missing_src.mkv"  # n'existe pas
    local dst="$TEST_TEMP_DIR/dest.mkv"
    : > "$dst"

    run _finalize_preserve_mtime "$src" "$dst"
    [ "$status" -eq 1 ]

    run grep -E "KEEP_METADATA.*status:SKIPPED.*reason:source_missing" "$LOG_SESSION"
    [ "$status" -eq 0 ]
    # Pas de ligne ERROR KEEP_METADATA
    run grep -F "ERROR KEEP_METADATA" "$LOG_SESSION"
    [ "$status" -ne 0 ]
}

@test "_finalize_preserve_mtime: cible manquante → ERROR KEEP_METADATA loggé" {
    export KEEP_METADATA=true

    local src="$TEST_TEMP_DIR/source.mkv"
    : > "$src"
    local dst="$TEST_TEMP_DIR/missing_target.mkv"  # n'existe pas

    run _finalize_preserve_mtime "$src" "$dst"
    [ "$status" -eq 1 ]

    run grep -E "ERROR KEEP_METADATA.*reason:target_missing" "$LOG_SESSION"
    [ "$status" -eq 0 ]
}

@test "_finalize_log_and_verify: KEEP_METADATA=true propage le mtime sur le fichier final" {
    export KEEP_METADATA=true

    # Source de référence avec mtime ancien
    local file_original="$TEST_TEMP_DIR/original.mkv"
    dd if=/dev/zero of="$file_original" bs=1000 count=1 2>/dev/null
    touch -t 202101011200.00 "$file_original"

    # Fichier final déjà déplacé (taille identique pour éviter SIZE_MISMATCH)
    local final_actual="$TEST_TEMP_DIR/converted.mkv"
    dd if=/dev/zero of="$final_actual" bs=1000 count=1 2>/dev/null

    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"

    local mtime_src
    mtime_src=$(_get_mtime "$file_original")

    # Pas de checksum_before → verify_status="SKIPPED" (déclenche quand même la copie mtime)
    _finalize_log_and_verify "$file_original" "$final_actual" "$tmp_input" "$ffmpeg_log_temp" "" 1 1000 "$final_actual" 0

    local mtime_dst
    mtime_dst=$(_get_mtime "$final_actual")
    [ "$mtime_dst" = "$mtime_src" ]

    run grep -F "| KEEP_METADATA |" "$LOG_SESSION"
    [ "$status" -eq 0 ]
}

@test "_finalize_log_and_verify: KEEP_METADATA=false n'altère pas le mtime du fichier final" {
    export KEEP_METADATA=false

    local file_original="$TEST_TEMP_DIR/original.mkv"
    dd if=/dev/zero of="$file_original" bs=1000 count=1 2>/dev/null
    touch -t 202101011200.00 "$file_original"

    local final_actual="$TEST_TEMP_DIR/converted.mkv"
    dd if=/dev/zero of="$final_actual" bs=1000 count=1 2>/dev/null

    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"

    local mtime_src
    mtime_src=$(_get_mtime "$file_original")
    local mtime_dst_before
    mtime_dst_before=$(_get_mtime "$final_actual")

    _finalize_log_and_verify "$file_original" "$final_actual" "$tmp_input" "$ffmpeg_log_temp" "" 1 1000 "$final_actual" 0

    local mtime_dst_after
    mtime_dst_after=$(_get_mtime "$final_actual")
    # mtime n'a pas pris la valeur de la source
    [ "$mtime_dst_after" != "$mtime_src" ] || [ "$mtime_dst_before" = "$mtime_src" ]
    # Et n'a pas changé par effet de bord
    [ "$mtime_dst_after" = "$mtime_dst_before" ]

    # Aucune trace KEEP_METADATA
    run grep -F "KEEP_METADATA" "$LOG_SESSION"
    [ "$status" -ne 0 ]
}

###########################################################
# --replace : remplacement de l'original
###########################################################

# Prépare src/<nom_src> (2000 o) et out/<nom_out> (1000 o par défaut).
# Durées simulées via DUR_SRC / DUR_OUT (stub ffprobe_safe).
_setup_replace() {
    local src_name="$1" out_name="$2" out_size="${3:-1000}"
    export REPLACE_ORIGINAL=true
    export OUTPUT_DIR="$TEST_TEMP_DIR/out"
    export HEAVY_OUTPUT_DIR_SUFFIX="_Heavier"
    export DUR_SRC=6000.0 DUR_OUT=6000.4
    mkdir -p "$TEST_TEMP_DIR/src" "$OUTPUT_DIR"
    REPL_SRC="$TEST_TEMP_DIR/src/$src_name"
    REPL_OUT="$OUTPUT_DIR/$out_name"
    dd if=/dev/zero of="$REPL_SRC" bs=2000 count=1 2>/dev/null
    dd if=/dev/urandom of="$REPL_OUT" bs="$out_size" count=1 2>/dev/null
    ffprobe_safe() {
        if [[ "${*: -1}" == "$OUTPUT_DIR"* ]]; then echo "duration=$DUR_OUT"; else echo "duration=$DUR_SRC"; fi
    }
}

@test "_finalize_replace_original: désactivé par défaut → ne touche à rien" {
    _setup_replace "Film.mkv" "Film.mkv"
    export REPLACE_ORIGINAL=false

    run _finalize_replace_original "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 1 ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 2000 ]
    [ -f "$REPL_OUT" ]
}

@test "_finalize_replace_original: même nom → original écrasé, copie locale supprimée" {
    _setup_replace "Film.mkv" "Film.mkv"
    local out_sum
    out_sum=$(compute_sha256 "$REPL_OUT")

    run _finalize_replace_original "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 0 ]
    [ "$(compute_sha256 "$REPL_SRC")" = "$out_sum" ]
    [ ! -e "$REPL_OUT" ]
    [ ! -e "${REPL_SRC}.partial" ]
    grep -q "| REPLACED | $REPL_SRC -> $REPL_SRC" "$LOG_SESSION"
}

@test "_finalize_replace_original: extension différente → .mkv publié, .mp4 supprimé" {
    _setup_replace "Film.mp4" "Film.mkv"

    run _finalize_replace_original "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 0 ]
    [ ! -e "$REPL_SRC" ]
    [ -f "$TEST_TEMP_DIR/src/Film.mkv" ]
    [ ! -e "$REPL_OUT" ]
}

@test "_finalize_replace_original: --keep-metadata reporte le mtime de l'original" {
    _setup_replace "Film.mkv" "Film.mkv"
    export KEEP_METADATA=true
    touch -t 202101011200.00 "$REPL_SRC"
    local mtime_src
    mtime_src=$(_get_mtime "$REPL_SRC")

    _finalize_replace_original "$REPL_SRC" "$REPL_OUT"
    [ "$(_get_mtime "$REPL_SRC")" = "$mtime_src" ]
}

@test "_finalize_replace_original: sortie pas plus légère → original conservé" {
    _setup_replace "Film.mkv" "Film.mkv" 2000

    run _finalize_replace_original "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 2 ]
    [ -f "$REPL_OUT" ]
    grep -q "ERROR REPLACE .*reason:not_smaller" "$LOG_SESSION"
}

@test "_finalize_replace_original: durée différente → original conservé" {
    _setup_replace "Film.mkv" "Film.mkv"
    export DUR_OUT=30.0

    run _finalize_replace_original "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 2 ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 2000 ]
    [ -f "$REPL_OUT" ]
    grep -q "reason:duration_mismatch" "$LOG_SESSION"
}

@test "_finalize_replace_original: durée illisible → original conservé" {
    _setup_replace "Film.mkv" "Film.mkv"
    export DUR_OUT=""

    run _finalize_replace_original "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 2 ]
    grep -q "reason:duration_unknown" "$LOG_SESSION"
}

@test "_finalize_replace_original: un autre fichier porte le nom cible → rien n'est écrasé" {
    _setup_replace "Film.mp4" "Film.mkv"
    echo "autre" > "$TEST_TEMP_DIR/src/Film.mkv"

    run _finalize_replace_original "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 2 ]
    [ -f "$REPL_SRC" ]
    [ "$(cat "$TEST_TEMP_DIR/src/Film.mkv")" = "autre" ]
    grep -q "reason:target_exists" "$LOG_SESSION"
}

@test "_finalize_replace_original: sortie redirigée vers _Heavier → original conservé" {
    _setup_replace "Film.mkv" "Film.mkv"
    local heavy="$TEST_TEMP_DIR/out_Heavier/Film.mkv"
    mkdir -p "$(dirname "$heavy")"
    mv "$REPL_OUT" "$heavy"

    run _finalize_replace_original "$REPL_SRC" "$heavy"
    [ "$status" -eq 2 ]
    [ -f "$heavy" ]
    # Original conservé comme prévu : pas une erreur (ne gonfle pas le compteur du résumé)
    ! grep -q "ERROR" "$LOG_SESSION"
}

@test "_finalize_log_and_verify: --replace remplace après vérif, compteurs sur la taille d'origine" {
    _setup_replace "Film.mkv" "Film.mkv"
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin" ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"
    local checksum
    checksum=$(compute_sha256 "$REPL_OUT")

    _finalize_log_and_verify "$REPL_SRC" "$REPL_OUT" "$tmp_input" "$ffmpeg_log_temp" "$checksum" 0 1000 "$REPL_OUT" 0

    [ "$(compute_sha256 "$REPL_SRC")" = "$checksum" ]
    [ ! -e "$REPL_OUT" ]
    [ "$(cat "$TOTAL_SIZE_BEFORE_FILE")" -eq 2000 ]
    [ "$(cat "$TOTAL_SIZE_AFTER_FILE")" -eq 1000 ]
}

@test "_finalize_log_and_verify: --replace ignoré si le transfert est passé en fallback" {
    _setup_replace "Film.mkv" "Film.mkv"
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin" ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"

    _finalize_log_and_verify "$REPL_SRC" "$REPL_OUT" "$tmp_input" "$ffmpeg_log_temp" "" 0 1000 "$REPL_OUT" 1

    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 2000 ]
    [ -f "$REPL_OUT" ]
}

###########################################################
# --replace et journal des tentatives : « converti » seulement une fois
# l'original réellement remplacé
###########################################################

# Active le journal des tentatives pour les tests --replace.
_setup_replace_journal() {
    source "$LIB_DIR/attempts.sh"
    export ATTEMPTS_FILE="$TEST_TEMP_DIR/Attempts.tsv"
    export DRYRUN=false SAMPLE_MODE=false NO_PROGRESS=true
    export STOP_FLAG="$TEST_TEMP_DIR/stop_flag"
    : > "$ATTEMPTS_FILE"
}

@test "--replace + journal: remplacement réussi → une ligne converted (tailles avant/après)" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_replace_journal
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin" ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"

    _finalize_log_and_verify "$REPL_SRC" "$REPL_OUT" "$tmp_input" "$ffmpeg_log_temp" "" 0 1000 "$REPL_OUT" 0

    [ "$(wc -l < "$ATTEMPTS_FILE")" -eq 1 ]
    awk -F'\t' -v p="$REPL_SRC" '$2 == "converted" && $5 == 2000 && $6 == 1000 && $8 == p { ok = 1 } END { exit !ok }' "$ATTEMPTS_FILE"
    [ ! -e "${REPL_OUT}.replace-pending" ]
}

@test "--replace + journal: remplacement refusé → erreur seule, pas de converted" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_replace_journal
    export DUR_OUT=30.0
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin" ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"

    _finalize_log_and_verify "$REPL_SRC" "$REPL_OUT" "$tmp_input" "$ffmpeg_log_temp" "" 0 1000 "$REPL_OUT" 0

    run grep -c $'\tconverted\t' "$ATTEMPTS_FILE"
    [ "$output" = "0" ]
    grep -q $'\terror\t' "$ATTEMPTS_FILE"
    [ -f "$REPL_OUT" ]
    # Marqueur de reprise : taille de la source d'origine
    [ "$(cat "${REPL_OUT}.replace-pending")" = "2000" ]
}

@test "--replace + journal: remplacement interrompu → rien de noté, copie locale gardée" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_replace_journal
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin" ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"

    # Coupure pendant la copie vers le NAS : le processus meurt dans cp.
    (
        cp() { exit 143; }
        _finalize_log_and_verify "$REPL_SRC" "$REPL_OUT" "$tmp_input" "$ffmpeg_log_temp" "" 0 1000 "$REPL_OUT" 0
    ) || true

    [ ! -s "$ATTEMPTS_FILE" ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 2000 ]
    [ -f "$REPL_OUT" ]
    [ "$(cat "${REPL_OUT}.replace-pending")" = "2000" ]

    # Lancement suivant : le remplacement reprend depuis la copie locale.
    run _finalize_resume_replace "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 0 ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 1000 ]
    [ ! -e "$REPL_OUT" ]
}

@test "--replace + journal: transfert en fallback → pas de converted (original non remplacé)" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_replace_journal
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin" ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"

    _finalize_log_and_verify "$REPL_SRC" "$REPL_OUT" "$tmp_input" "$ffmpeg_log_temp" "" 0 1000 "$REPL_OUT" 1

    ! grep -q $'\tconverted\t' "$ATTEMPTS_FILE"
}

@test "sans --replace: le journal note converted comme avant" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_replace_journal
    export REPLACE_ORIGINAL=false
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin" ffmpeg_log_temp="$TEST_TEMP_DIR/ffmpeg.log"
    touch "$tmp_input" "$ffmpeg_log_temp"

    _finalize_log_and_verify "$REPL_SRC" "$REPL_OUT" "$tmp_input" "$ffmpeg_log_temp" "" 0 1000 "$REPL_OUT" 0

    [ "$(wc -l < "$ATTEMPTS_FILE")" -eq 1 ]
    grep -q $'\tconverted\t' "$ATTEMPTS_FILE"
    [ -f "$REPL_OUT" ]
    [ ! -e "${REPL_OUT}.replace-pending" ]
}

###########################################################
# --replace : reprise d'un remplacement en attente depuis la copie locale
###########################################################

# Charge _check_output_exists avec le strict nécessaire.
_setup_resume() {
    _setup_replace_journal
    source "$LIB_DIR/conversion_prep.sh"
    export LIMIT_FILES=0
    _get_counter_prefix() { :; }
    # Marqueur laissé par le run qui a produit la copie (taille de la source).
    [[ -f "$REPL_OUT" ]] && echo 2000 > "${REPL_OUT}.replace-pending"
}

@test "_finalize_resume_replace: copie locale en attente → original remplacé, copie supprimée, converted noté" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_resume
    local out_sum
    out_sum=$(compute_sha256 "$REPL_OUT")

    run _finalize_resume_replace "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 0 ]
    [ "$(compute_sha256 "$REPL_SRC")" = "$out_sum" ]
    [ ! -e "$REPL_OUT" ]
    awk -F'\t' '$2 == "converted" && $5 == 2000 && $6 == 1000 { ok = 1 } END { exit !ok }' "$ATTEMPTS_FILE"
    [ "$(cat "$TOTAL_SIZE_BEFORE_FILE")" -eq 2000 ]
    [ "$(cat "$TOTAL_SIZE_AFTER_FILE")" -eq 1000 ]
    grep -q "| REPLACE_RESUMED | $REPL_SRC" "$LOG_SESSION"
    # Compté comme un succès dans le résumé du run, marqueur retiré
    grep -q " | SUCCESS | $REPL_SRC" "$LOG_SESSION"
    [ ! -e "${REPL_OUT}.replace-pending" ]
}

@test "_finalize_resume_replace: copie sans marqueur (ancien run sans --replace) → jamais utilisée" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_resume
    rm -f "${REPL_OUT}.replace-pending"

    run _finalize_resume_replace "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 1 ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 2000 ]
    [ -f "$REPL_OUT" ]
    [ ! -s "$ATTEMPTS_FILE" ]
}

@test "_finalize_resume_replace: source changée depuis (autre taille, même durée) → original intact" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_resume
    # Autre fichier du même nom déposé sur le NAS entre les deux runs
    dd if=/dev/zero of="$REPL_SRC" bs=3000 count=1 2>/dev/null

    run _finalize_resume_replace "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 1 ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 3000 ]
    [ -f "$REPL_OUT" ]
    [ ! -s "$ATTEMPTS_FILE" ]
    grep -q "REPLACE_RESUME_SKIPPED | $REPL_SRC | reason:source_changed" "$LOG_SESSION"
}

@test "_finalize_resume_replace: refus → copie locale gardée, original intact, pas de converted" {
    _setup_replace "Film.mp4" "Film.mkv"
    _setup_resume
    echo "autre" > "$TEST_TEMP_DIR/src/Film.mkv"

    run _finalize_resume_replace "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 2 ]
    [ -f "$REPL_OUT" ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 2000 ]
    run grep -c $'\tconverted\t' "$ATTEMPTS_FILE"
    [ "$output" = "0" ]
}

@test "_finalize_resume_replace: sans --replace → ne touche à rien" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_resume
    export REPLACE_ORIGINAL=false

    run _finalize_resume_replace "$REPL_SRC" "$REPL_OUT"
    [ "$status" -eq 1 ]
    [ -f "$REPL_OUT" ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 2000 ]
    [ ! -s "$ATTEMPTS_FILE" ]
}

@test "_check_output_exists: --replace + copie locale → remplacement terminé sans réencoder" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_resume

    run _check_output_exists "$REPL_SRC" "Film.mkv" "$REPL_OUT"
    [ "$status" -eq 0 ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 1000 ]
    [ ! -e "$REPL_OUT" ]
    [[ "$output" != *"$(msg MSG_UI_SKIP_EXISTS)"* ]]
}

@test "_check_output_exists: --replace refusé → film écarté comme avant, copie gardée" {
    _setup_replace "Film.mp4" "Film.mkv"
    _setup_resume
    echo "autre" > "$TEST_TEMP_DIR/src/Film.mkv"

    run _check_output_exists "$REPL_SRC" "Film.mp4" "$REPL_OUT"
    [ "$status" -eq 0 ]
    [ -f "$REPL_OUT" ]
    [[ "$output" == *"$(msg MSG_UI_SKIP_EXISTS)"* ]]
}

@test "_check_output_exists: sans --replace → sortie existante écartée, rien n'est remplacé" {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_resume
    export REPLACE_ORIGINAL=false

    run _check_output_exists "$REPL_SRC" "Film.mkv" "$REPL_OUT"
    [ "$status" -eq 0 ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 2000 ]
    [ -f "$REPL_OUT" ]
}

###########################################################
# --replace : une sortie sans gain est supprimée au lieu d'aller dans _Heavier
###########################################################

# Sortie temporaire de 1950 o pour une source de 2000 o (gain 2 %, seuil 10 %).
_setup_heavy_case() {
    _setup_replace "Film.mkv" "Film.mkv"
    _setup_replace_journal
    rm -f "$REPL_OUT"
    export HEAVY_OUTPUT_ENABLED=true HEAVY_MIN_SAVINGS_PERCENT=10 RETRY_HEAVIER=false
    HEAVY_TMP_IN="$TEST_TEMP_DIR/tmp_in.bin"
    HEAVY_TMP_OUT="$TEST_TEMP_DIR/tmp_out.mkv"
    HEAVY_LOG="$TEST_TEMP_DIR/tmp_x_1_err.log"
    touch "$HEAVY_TMP_IN" "$HEAVY_LOG"
    dd if=/dev/urandom of="$HEAVY_TMP_OUT" bs=1950 count=1 2>/dev/null
}

@test "--replace: sortie sans gain → supprimée, rien dans _Heavier, essai non refait" {
    _setup_heavy_case

    _finalize_conversion_success "Film.mkv" "$REPL_SRC" "$HEAVY_TMP_IN" "$HEAVY_TMP_OUT" "$REPL_OUT" "$HEAVY_LOG" 0

    [ ! -e "$HEAVY_TMP_OUT" ]
    [ ! -e "$HEAVY_TMP_IN" ]
    [ ! -e "$HEAVY_LOG" ]
    [ ! -e "$REPL_OUT" ]
    [ ! -d "${OUTPUT_DIR}_Heavier" ]
    [ "$(get_file_size_bytes "$REPL_SRC")" -eq 2000 ]
    grep -q "| HEAVY_OUTPUT_DISCARDED | $REPL_SRC" "$LOG_SESSION"
    grep -q " | SKIPPED (Insufficient gain, output deleted) | $REPL_SRC" "$LOG_SESSION"
    awk -F'\t' '$2 == "heavier" && $5 == 2000 && $6 == 1950 { ok = 1 } END { exit !ok }' "$ATTEMPTS_FILE"

    # Lancement suivant : le film sort de la queue (motif H).
    local skipped="$TEST_TEMP_DIR/skipped.tsv"
    run bash -c "printf '2000\t%s\n' '$REPL_SRC' | { source '$LIB_DIR/attempts.sh'; attempts_filter_index_lines '$skipped'; }"
    [ -z "$output" ]
    grep -q "^H"$'\t'"$REPL_SRC" "$skipped"
}

@test "sans --replace: sortie sans gain → toujours rangée dans _Heavier" {
    _setup_heavy_case
    export REPLACE_ORIGINAL=false

    _finalize_conversion_success "Film.mkv" "$REPL_SRC" "$HEAVY_TMP_IN" "$HEAVY_TMP_OUT" "$REPL_OUT" "$HEAVY_LOG" 0

    [ -f "${OUTPUT_DIR}_Heavier/Film.mkv" ]
    grep -q "| HEAVY_OUTPUT_REDIRECT | $REPL_SRC" "$LOG_SESSION"
    awk -F'\t' '$2 == "heavier" { ok = 1 } END { exit !ok }' "$ATTEMPTS_FILE"
}

###########################################################
# Logs de passe 1 (<log>.pass1) : supprimés avec le log principal
###########################################################

@test "_finalize_log_and_verify: supprime aussi le log de passe 1" {
    local file_original="$TEST_TEMP_DIR/original.mkv"
    local final_actual="$TEST_TEMP_DIR/converted.mkv"
    dd if=/dev/zero of="$file_original" bs=1000 count=1 2>/dev/null
    dd if=/dev/zero of="$final_actual" bs=500 count=1 2>/dev/null
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/tmp_x_1_err.log"
    touch "$tmp_input" "$ffmpeg_log_temp" "${ffmpeg_log_temp}.pass1"

    _finalize_log_and_verify "$file_original" "$final_actual" "$tmp_input" "$ffmpeg_log_temp" "" 1 0 "$final_actual" 0

    [ ! -e "$ffmpeg_log_temp" ]
    [ ! -e "${ffmpeg_log_temp}.pass1" ]
}

@test "_finalize_conversion_error: supprime aussi le log de passe 1 (après l'avoir recopié)" {
    _attempts_note_error() { :; }
    export STOP_FLAG="$TEST_TEMP_DIR/stop_flag_absent"
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local tmp_output="$TEST_TEMP_DIR/tmp_out.mkv"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/tmp_x_1_err.log"
    touch "$tmp_input" "$tmp_output"
    echo "erreur de passe 1" > "${ffmpeg_log_temp}.pass1"

    _finalize_conversion_error "film.mkv" "/src/film.mkv" "$tmp_input" "$tmp_output" "$ffmpeg_log_temp"

    grep -q "erreur de passe 1" "$LOG_SESSION"
    [ ! -e "${ffmpeg_log_temp}.pass1" ]
    [ ! -e "$tmp_input" ]
}

@test "_finalize_output_duration_ok: sortie rejetée → log de passe 1 supprimé" {
    _attempts_note_error() { :; }
    compare_video_durations() { echo "100|50"; return 1; }
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local tmp_output="$TEST_TEMP_DIR/tmp_out.mkv"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/tmp_x_1_err.log"
    touch "$tmp_input" "$tmp_output" "$ffmpeg_log_temp" "${ffmpeg_log_temp}.pass1"

    run _finalize_output_duration_ok "/src/film.mkv" "$tmp_input" "$tmp_output" "$ffmpeg_log_temp"

    [ "$status" -eq 1 ]
    [ ! -e "${ffmpeg_log_temp}.pass1" ]
}

@test "_finalize_remove_ffmpeg_logs: retire le log et ses dérivés, jamais « .* » sur un chemin vide" {
    local log="$TEST_TEMP_DIR/tmp_ab12_42_err.log"
    touch "$log" "$log.pass1" "$log.hwaccel" "$log.pass1.hwaccel" "$TEST_TEMP_DIR/tmp_autre_err.log"
    _finalize_remove_ffmpeg_logs "$log"
    [ ! -e "$log" ]
    [ ! -e "$log.pass1" ]
    [ ! -e "$log.hwaccel" ]
    [ ! -e "$log.pass1.hwaccel" ]
    [ -e "$TEST_TEMP_DIR/tmp_autre_err.log" ]

    mkdir -p "$TEST_TEMP_DIR/cwd" && touch "$TEST_TEMP_DIR/cwd/.garde"
    (cd "$TEST_TEMP_DIR/cwd" && _finalize_remove_ffmpeg_logs "")
    [ -e "$TEST_TEMP_DIR/cwd/.garde" ]
}

@test "_finalize_conversion_success: arrêt demandé → log et dérivés supprimés" {
    export STOP_FLAG="$TEST_TEMP_DIR/stop_flag"; touch "$STOP_FLAG"
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/tmp_x_1_err.log"
    touch "$tmp_input" "$ffmpeg_log_temp" "${ffmpeg_log_temp}.pass1" "${ffmpeg_log_temp}.hwaccel"

    run _finalize_conversion_success "film.mkv" "/src/film.mkv" "$tmp_input" "$TEST_TEMP_DIR/absent.mkv" "$TEST_TEMP_DIR/final.mkv" "$ffmpeg_log_temp" 1

    [ "$status" -eq 1 ]
    [ ! -e "$ffmpeg_log_temp" ]
    [ ! -e "${ffmpeg_log_temp}.pass1" ]
    [ ! -e "${ffmpeg_log_temp}.hwaccel" ]
}

@test "_finalize_conversion_success: sortie temporaire absente → log et dérivés supprimés" {
    _attempts_note_error() { :; }
    export STOP_FLAG="$TEST_TEMP_DIR/stop_flag_absent"
    local tmp_input="$TEST_TEMP_DIR/tmp_in.bin"
    local ffmpeg_log_temp="$TEST_TEMP_DIR/tmp_x_1_err.log"
    touch "$tmp_input" "$ffmpeg_log_temp" "${ffmpeg_log_temp}.pass1"

    run _finalize_conversion_success "film.mkv" "/src/film.mkv" "$tmp_input" "$TEST_TEMP_DIR/absent.mkv" "$TEST_TEMP_DIR/final.mkv" "$ffmpeg_log_temp" 1

    [ "$status" -eq 1 ]
    grep -q "ERROR MISSING_OUTPUT" "$LOG_SESSION"
    [ ! -e "$ffmpeg_log_temp" ]
    [ ! -e "${ffmpeg_log_temp}.pass1" ]
}
