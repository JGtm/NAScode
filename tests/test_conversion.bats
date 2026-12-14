#!/usr/bin/env bats
###########################################################
# TESTS UNITAIRES - lib/conversion.sh
# Tests des fonctions de conversion et préparation
###########################################################

load 'test_helper'

setup() {
    setup_test_env
    load_base_modules
    source "$LIB_DIR/conversion.sh"
}

teardown() {
    teardown_test_env
}

###########################################################
# Tests non-régression : mode FIFO ne doit pas se bloquer
###########################################################

@test "convert_file: incrémente processed_count si fichier introuvable (mode FIFO)" {
    export LIMIT_FILES=1
    export PROCESSED_COUNT_FILE="$LOG_DIR/processed_count_test"
    echo "0" > "$PROCESSED_COUNT_FILE"

    export OUTPUT_DIR="$TEST_TEMP_DIR/out"
    mkdir -p "$OUTPUT_DIR"

    run convert_file "$TEST_TEMP_DIR/does_not_exist.mkv" "$OUTPUT_DIR"
    [ "$status" -eq 0 ]

    local count
    count=$(cat "$PROCESSED_COUNT_FILE")
    [ "$count" -eq 1 ]
}

@test "convert_file: incrémente processed_count si entrée vide dans la queue (mode FIFO)" {
    export LIMIT_FILES=1
    export PROCESSED_COUNT_FILE="$LOG_DIR/processed_count_test_empty"
    echo "0" > "$PROCESSED_COUNT_FILE"

    export OUTPUT_DIR="$TEST_TEMP_DIR/out"
    mkdir -p "$OUTPUT_DIR"

    run convert_file "" "$OUTPUT_DIR"
    [ "$status" -eq 0 ]

    local count
    count=$(cat "$PROCESSED_COUNT_FILE")
    [ "$count" -eq 1 ]
}

###########################################################
# Tests de _prepare_file_paths()
###########################################################

@test "_get_counter_prefix: mode limite affiche un slot 1-based" {
    LIMIT_FILES=5
    LIMIT_DISPLAY_SLOT=1
    local result
    result=$(_get_counter_prefix)
    [[ "$result" =~ "[1/5]" ]]
}

@test "_prepare_file_paths: extrait correctement le nom de fichier" {
    local result
    result=$(_prepare_file_paths "/source/videos/test.mkv" "/output")
    
    local filename
    filename=$(echo "$result" | cut -d'|' -f1)
    
    [ "$filename" = "test.mkv" ]
}

@test "_prepare_file_paths: calcule correctement le base_name" {
    local result
    result=$(_prepare_file_paths "/source/video.test.mkv" "/output")
    
    local base_name
    base_name=$(echo "$result" | cut -d'|' -f3)
    
    [ "$base_name" = "video.test" ]
}

@test "_prepare_file_paths: gère les fichiers à la racine" {
    SOURCE="/videos"
    local result
    result=$(_prepare_file_paths "/videos/movie.mkv" "/output")
    
    local final_dir
    final_dir=$(echo "$result" | cut -d'|' -f2)
    
    [ "$final_dir" = "/output" ]
}

@test "_prepare_file_paths: préserve les sous-dossiers relatifs" {
    SOURCE="/videos"
    local result
    result=$(_prepare_file_paths "/videos/season1/episode01.mkv" "/output")
    
    local final_dir
    final_dir=$(echo "$result" | cut -d'|' -f2)
    
    [ "$final_dir" = "/output/season1" ]
}

@test "_prepare_file_paths: inclut le suffix dans final_output" {
    SOURCE="/videos"
    # Le suffixe dépend du mode (CRF en single-pass, bitrate en two-pass)
    # On initialise les paramètres pour avoir un suffixe cohérent
    set_conversion_mode_parameters
    DRYRUN=false
    VIDEO_CODEC="hevc"
    
    local result
    result=$(_prepare_file_paths "/videos/test.mkv" "/output")
    
    local final_output
    final_output=$(echo "$result" | cut -d'|' -f5)
    
    # Vérifier que le suffixe contient le codec (x265 pour hevc)
    [[ "$final_output" =~ "_x265_" ]] || [[ "$final_output" =~ "_av1_" ]]
}

@test "_prepare_file_paths: ajoute le suffix dryrun si activé" {
    # DRYRUN_SUFFIX est readonly dans config.sh, on teste avec la valeur par défaut
    # La valeur par défaut est "-dryrun-sample", donc on vérifie juste que DRYRUN=true l'ajoute
    SOURCE="/videos"
    SUFFIX_STRING="_x265"
    DRYRUN=true
    
    local result
    result=$(_prepare_file_paths "/videos/test.mkv" "/output")
    
    local final_output
    final_output=$(echo "$result" | cut -d'|' -f5)
    
    # Vérifier que le suffix dryrun est présent (valeur par défaut: -dryrun-sample)
    [[ "$final_output" =~ "-dryrun-sample.mkv" ]]
}

@test "_prepare_file_paths: utilise SUFFIX_MODE=custom si défini" {
    SOURCE="/videos"
    SUFFIX_MODE="custom:_mon_suffixe_perso"
    SUFFIX_STRING="_x265_ignored"
    
    local result
    result=$(_prepare_file_paths "/videos/test.mkv" "/output")
    
    local effective_suffix
    effective_suffix=$(echo "$result" | cut -d'|' -f4)
    
    [ "$effective_suffix" = "_mon_suffixe_perso" ]
}

###########################################################
# Tests de should_skip_conversion()
###########################################################

@test "should_skip_conversion: skip si pas de codec" {
    set_conversion_mode_parameters  # Initialise MAXRATE_KBPS
    run should_skip_conversion "" "5000000" "test.mkv" "/source/test.mkv"
    [ "$status" -eq 0 ]
}

@test "should_skip_conversion: skip si hevc avec bitrate bas" {
    # Le seuil dynamique = MAXRATE_KBPS * (1 + SKIP_TOLERANCE_PERCENT%)
    # Pour série : 2520 * 1.1 = 2772 kbps = 2772000 bits
    set_conversion_mode_parameters
    
    # Stub ffprobe pour simuler audio déjà optimisé (Opus 128k)
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
echo "codec_name=opus"
echo "bit_rate=128000"
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    PATH="$stub_dir:$PATH"
    
    run should_skip_conversion "hevc" "2000000" "test.mkv" "/source/test.mkv"
    [ "$status" -eq 0 ]
}

@test "should_skip_conversion: pas de skip si hevc avec bitrate élevé" {
    # Bitrate au-dessus du seuil dynamique (5 Mbps >> seuil)
    set_conversion_mode_parameters
    run should_skip_conversion "hevc" "5000000" "test.mkv" "/source/test.mkv"
    [ "$status" -ne 0 ]
}

@test "should_skip_conversion: pas de skip si h264 même avec bitrate bas" {
    # H264 doit toujours être converti (pas de skip basé sur le bitrate)
    set_conversion_mode_parameters
    run should_skip_conversion "h264" "2000000" "test.mkv" "/source/test.mkv"
    [ "$status" -ne 0 ]
}

###########################################################
# Tests de should_skip_conversion() - Multi-codec
###########################################################

@test "should_skip_conversion: skip si av1 avec bitrate bas quand cible av1" {
    VIDEO_CODEC="av1"
    set_conversion_mode_parameters  # Initialise MAXRATE_KBPS pour av1/serie (~1800 kbps)
    
    # Stub ffprobe pour simuler audio déjà optimisé
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
echo "codec_name=opus"
echo "bit_rate=128000"
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    PATH="$stub_dir:$PATH"
    
    # Bitrate de 1500 kbps = 1500000 bits, bien sous le seuil AV1 (~1980 kbps)
    run should_skip_conversion "av1" "1500000" "test.mkv" "/source/test.mkv"
    [ "$status" -eq 0 ]
}

@test "should_skip_conversion: pas de skip si av1 avec bitrate élevé quand cible av1" {
    VIDEO_CODEC="av1"
    set_conversion_mode_parameters
    # Bitrate de 5000 kbps, bien au-dessus du seuil AV1 (~1980 kbps)
    run should_skip_conversion "av1" "5000000" "test.mkv" "/source/test.mkv"
    [ "$status" -ne 0 ]
}

@test "should_skip_conversion: skip si av1 avec bitrate bas quand cible hevc (codec meilleur)" {
    # AV1 est plus moderne que HEVC, donc on skip même si on cible HEVC
    VIDEO_CODEC="hevc"
    set_conversion_mode_parameters
    
    # Stub ffprobe pour simuler audio déjà optimisé
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
echo "codec_name=opus"
echo "bit_rate=128000"
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    PATH="$stub_dir:$PATH"
    
    # Seuil HEVC serie : 2520k (+10% tolérance) = 2772k
    # Traduit en AV1 (efficacité 50 vs 70) : 2772 * 50/70 ≈ 1980k
    run should_skip_conversion "av1" "1900000" "test.mkv" "/source/test.mkv"
    [ "$status" -eq 0 ]
}

@test "should_skip_conversion: pas de skip si av1 au-dessus du seuil traduit quand cible hevc" {
    VIDEO_CODEC="hevc"
    set_conversion_mode_parameters

    # Audio déjà optimisé
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
echo "codec_name=opus"
echo "bit_rate=128000"
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    PATH="$stub_dir:$PATH"

    # 2000k > ~1980k (seuil AV1 traduit) => conversion nécessaire
    run should_skip_conversion "av1" "2000000" "test.mkv" "/source/test.mkv"
    [ "$status" -ne 0 ]
}

@test "should_skip_conversion: pas de skip si hevc quand cible av1" {
    # HEVC n'est pas meilleur que AV1, donc on convertit
    VIDEO_CODEC="av1"
    set_conversion_mode_parameters
    run should_skip_conversion "hevc" "2000000" "test.mkv" "/source/test.mkv"
    [ "$status" -ne 0 ]
}

###########################################################
# Tests de _determine_conversion_mode() et CONVERSION_ACTION
###########################################################

@test "_determine_conversion_mode: mode skip si pas de codec" {
    set_conversion_mode_parameters
    CONVERSION_ACTION=""
    _determine_conversion_mode "" "5000000" "test.mkv" "/source/test.mkv" || true
    [ "$CONVERSION_ACTION" = "skip" ]
}

@test "_determine_conversion_mode: mode skip si vidéo conforme (hevc + bitrate ok)" {
    set_conversion_mode_parameters
    AUDIO_CODEC="copy"  # Pas de conversion audio
    CONVERSION_ACTION=""
    # Fichier fictif - _should_convert_audio retournera 1 (false) car AUDIO_CODEC=copy
    _determine_conversion_mode "hevc" "2000000" "test.mkv" "/nonexistent/test.mkv" || true
    [ "$CONVERSION_ACTION" = "skip" ]
}

@test "_determine_conversion_mode: mode full si h264" {
    set_conversion_mode_parameters
    CONVERSION_ACTION=""
    _determine_conversion_mode "h264" "2000000" "test.mkv" "/source/test.mkv" || true
    [ "$CONVERSION_ACTION" = "full" ]
}

@test "_determine_conversion_mode: mode full si hevc avec bitrate élevé" {
    set_conversion_mode_parameters
    CONVERSION_ACTION=""
    _determine_conversion_mode "hevc" "5000000" "test.mkv" "/source/test.mkv" || true
    [ "$CONVERSION_ACTION" = "full" ]
}

###########################################################
# Tests de _get_temp_filename()
###########################################################

@test "_get_temp_filename: génère un chemin dans TMP_DIR" {
    # TMP_DIR est readonly, utiliser sa valeur actuelle
    local result
    result=$(_get_temp_filename "/source/video.mkv" ".in")
    
    [[ "$result" =~ ^"$TMP_DIR"/tmp_ ]]
}

@test "_get_temp_filename: inclut le suffix demandé" {
    local result
    result=$(_get_temp_filename "/source/video.mkv" ".out.mkv")
    
    [[ "$result" =~ ".out.mkv"$ ]]
}

@test "_get_temp_filename: génère des noms différents pour fichiers différents" {
    local result1
    local result2
    result1=$(_get_temp_filename "/source/video1.mkv" ".in")
    result2=$(_get_temp_filename "/source/video2.mkv" ".in")
    
    [ "$result1" != "$result2" ]
}

###########################################################
# Tests de _check_disk_space()
###########################################################

# Simule l'espace libre de TMP_DIR (en Mo) via un faux df.
_fake_df() {
    export FAKE_FREE_MB="$1"
    df() { printf 'Filesystem 1M-blocks Used Available Use%% Mounted on\n/dev/x 100000 1 %s 1%% /\n' "$FAKE_FREE_MB"; }
}

@test "_check_disk_space: film plus gros que l'espace libre → écarté avec un message" {
    local film="$TEST_TEMP_DIR/gros.mkv"
    # Film de 20 Go simulé par un faux get_file_size_bytes
    touch "$film"
    get_file_size_bytes() { echo $((20 * 1024 * 1048576)); }
    _fake_df 10000

    run _check_disk_space "$film"
    [ "$status" -eq 1 ]
    [[ "$output" == *"gros.mkv"* ]]
    [[ "$output" == *"10000"* ]]
}

@test "_check_disk_space: film qui tient (copie + sortie + marge) → accepté" {
    local film="$TEST_TEMP_DIR/petit.mkv"
    touch "$film"
    get_file_size_bytes() { echo $((4 * 1024 * 1048576)); }
    # 4 Go x 150 % + 2048 Mo de marge = 8192 Mo
    _fake_df 8192

    run _check_disk_space "$film"
    [ "$status" -eq 0 ]

    _fake_df 8191
    run _check_disk_space "$film"
    [ "$status" -eq 1 ]
}

@test "_check_disk_space: marge fixe seule sous le seuil → écarté comme avant" {
    _fake_df 100
    run _check_disk_space "/source/test.mkv"
    [ "$status" -eq 1 ]
}

@test "_check_disk_space: retourne 0 si assez d'espace" {
    # TMP_DIR et MIN_TMP_FREE_MB sont readonly, utiliser les valeurs par défaut
    run _check_disk_space "/source/test.mkv"
    [ "$status" -eq 0 ]
}

###########################################################
# Tests des paramètres audio
###########################################################

@test "config: AUDIO_BITRATE_AAC_DEFAULT défini et valide" {
    # AUDIO_BITRATE_AAC_DEFAULT est readonly et déjà chargé par load_base_modules
    [ -n "$AUDIO_BITRATE_AAC_DEFAULT" ]
    [ "$AUDIO_BITRATE_AAC_DEFAULT" -gt 0 ]
    [ "$AUDIO_BITRATE_AAC_DEFAULT" -le 512 ]  # Plage raisonnable pour AAC
}

###########################################################
# Tests de chemins avec espaces
###########################################################

@test "_prepare_file_paths: gère les espaces dans le nom de fichier" {
    SOURCE="/videos"
    SUFFIX_STRING="_x265"
    DRYRUN=false
    
    local result
    result=$(_prepare_file_paths "/videos/my movie file.mkv" "/output")
    
    local filename
    filename=$(echo "$result" | cut -d'|' -f1)
    
    [ "$filename" = "my movie file.mkv" ]
}

@test "_prepare_file_paths: gère les espaces dans le chemin" {
    SOURCE="/videos"
    SUFFIX_STRING="_x265"
    DRYRUN=false
    
    local result
    result=$(_prepare_file_paths "/videos/season one/episode 01.mkv" "/output")
    
    local final_dir
    final_dir=$(echo "$result" | cut -d'|' -f2)
    
    [[ "$final_dir" =~ "season one" ]]
}

###########################################################
# Tests de chemins avec caractères spéciaux (accents, apostrophes)
###########################################################

@test "_prepare_file_paths: gère les accents dans le nom de fichier" {
    SOURCE="/videos"
    SUFFIX_STRING="_x265"
    DRYRUN=false
    
    local result
    result=$(_prepare_file_paths "/videos/épisode_spécial.mkv" "/output")
    
    local filename
    filename=$(echo "$result" | cut -d'|' -f1)
    
    [ "$filename" = "épisode_spécial.mkv" ]
}

@test "_prepare_file_paths: gère les apostrophes dans le chemin" {
    SOURCE="/videos"
    SUFFIX_STRING="_x265"
    DRYRUN=false
    
    local result
    result=$(_prepare_file_paths "/videos/L'Odyssée/film.mkv" "/output")
    
    local final_dir
    final_dir=$(echo "$result" | cut -d'|' -f2)
    
    [[ "$final_dir" =~ "L'Odyssée" ]]
}

@test "_prepare_file_paths: gère les caractères mixtes (espaces + accents + apostrophes)" {
    SOURCE="/videos"
    SUFFIX_STRING="_x265"
    DRYRUN=false
    
    local result
    result=$(_prepare_file_paths "/videos/Ma Série/S01E01 - L'épisode préféré.mkv" "/output")
    
    local filename final_dir
    filename=$(echo "$result" | cut -d'|' -f1)
    final_dir=$(echo "$result" | cut -d'|' -f2)
    
    [ "$filename" = "S01E01 - L'épisode préféré.mkv" ]
    [[ "$final_dir" =~ "Ma Série" ]]
}
