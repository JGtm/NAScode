#!/usr/bin/env bats
###########################################################
# TESTS DE NON-RÉGRESSION - Couverture supplémentaire
#
# Ce fichier ajoute des tests pour les cas limites :
# 1. Fallback HWACCEL (GPU absent → software)
# 2. Mapping sous-titres FR/EN avec fallback
# 3. Média corrompu / échec ffmpeg
# 4. Audio Opus copy vs convert (décisionnel)
# 5. Downscale 4K vers 1080p
###########################################################

load 'test_helper'

setup() {
    setup_test_env
    load_base_modules
    source "$LIB_DIR/transcode_video.sh"
    source "$LIB_DIR/media_probe.sh"
    
    # Nettoyer le lock global
    rm -f /tmp/conversion_video.lock
}

teardown() {
    rm -f /tmp/conversion_video.lock
    teardown_test_env
}

###########################################################
# SECTION 1: FALLBACK HWACCEL (simulation absence GPU)
###########################################################

@test "HWACCEL: detect_hwaccel définit une valeur par défaut" {
    # Sur Linux/Windows sans nvidia-smi (runners CI headless), detect_hwaccel
    # laisse HWACCEL vide volontairement — pas un bug. On skip dans ce cas.
    if [[ "$(uname -s)" != "Darwin" ]] && ! command -v nvidia-smi &>/dev/null; then
        skip "no GPU acceleration available on this host"
    fi

    detect_hwaccel

    # HWACCEL doit être défini (videotoolbox sur Mac, cuda si nvidia-smi)
    [ -n "$HWACCEL" ]
}

@test "HWACCEL: fallback software quand HWACCEL=none" {
    # Forcer mode software
    HWACCEL="none"
    
    # Les fonctions doivent accepter HWACCEL vide ou "none"
    # Test que les paramètres vidéo se construisent sans erreur
    CONVERSION_MODE="serie"
    set_conversion_mode_parameters
    
    # Vérifier que le script ne plante pas avec HWACCEL=none
    local result
    result=$(_build_effective_suffix_for_dims 1920 1080)
    [ -n "$result" ]
}

@test "HWACCEL: fallback software quand HWACCEL vide" {
    # Forcer mode software
    HWACCEL=""
    
    CONVERSION_MODE="serie"
    set_conversion_mode_parameters
    
    # Vérifier que le script ne plante pas avec HWACCEL vide
    local result
    result=$(_build_effective_suffix_for_dims 1920 1080)
    [ -n "$result" ]
}

###########################################################
# SECTION 2: MAPPING SOUS-TITRES FR/EN AVEC FALLBACK
###########################################################

@test "SUBTITLES: _build_stream_mapping retourne mapping vidéo+audio de base" {
    # Créer un fichier factice (ffprobe échouera mais la fonction doit gérer)
    local fake_file="$TEST_TEMP_DIR/fake.mkv"
    touch "$fake_file"
    
    local result
    result=$(_build_stream_mapping "$fake_file")
    
    # Doit contenir au minimum -map 0:v (fallback) et -map 0:a?
    [[ "$result" =~ "-map 0:v" ]]
    [[ "$result" =~ "-map 0:a" ]]
}

@test "VIDEO: _build_stream_mapping exclut attached_pic (cover art)" {
    # Créer un stub ffprobe qui simule 2 flux vidéo :
    # - v:0 = attached_pic (cover)
    # - v:1 = vidéo principale
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"

    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
if [[ "$*" =~ "-select_streams v" ]]; then
    echo "0,1"
    echo "1,0"
fi
if [[ "$*" =~ "-select_streams s" ]]; then
    echo "2,fre"
fi
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"

    PATH="$stub_dir:$PATH"

    local result
    result=$(_build_stream_mapping "/fake/file.mkv")

    # Expect absolute index 1 (main video)
    [[ "$result" =~ "-map 0:1" ]]
    # Should not contain index 0 (cover art)
    [[ ! "$result" =~ "-map 0:0" ]]
}

@test "VIDEO: _build_stream_mapping exclut les jaquettes avec une sortie ffprobe CRLF (Windows)" {
    # ffprobe natif Windows : "5,1\r". Le \r faisait mapper les jaquettes,
    # encodées ensuite en x265 (« fps mismatch with 1st pass » en 2 passes).
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"

    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
if [[ "$*" =~ "-select_streams v" ]]; then
    printf '0,0\r\n5,1\r\n6,1\r\n'
fi
if [[ "$*" =~ "-select_streams s" ]]; then
    printf '3,fre\r\n4,eng\r\n'
fi
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"

    PATH="$stub_dir:$PATH"

    local result
    result=$(_build_stream_mapping "/fake/file.mkv")

    [[ "$result" =~ "-map 0:0 " ]]
    [[ ! "$result" =~ "-map 0:5" ]]
    [[ ! "$result" =~ "-map 0:6" ]]
    [[ "$result" =~ "-map 0:3 " ]]
    [[ ! "$result" =~ "-map 0:4" ]]
    [[ "$result" != *$'\r'* ]]
}

@test "ffprobe_safe: retire les \\r, garde le code retour, nettoie le cache" {
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    printf '#!/bin/bash\nprintf "a,1\\r\\nb,2\\r\\n"\nexit 3\n' > "$stub_dir/ffprobe"
    chmod +x "$stub_dir/ffprobe"
    PATH="$stub_dir:$PATH"

    run ffprobe_safe -v error "/fake/file.mkv"
    [ "$status" -eq 3 ]
    [ "$output" = $'a,1\nb,2' ]

    # Cache écrit par une version antérieure (avec \r)
    export NASCODE_PROBE_CACHE_DIR="$TEST_TEMP_DIR/cache"
    mkdir -p "$NASCODE_PROBE_CACHE_DIR"
    local media="$TEST_TEMP_DIR/media.mkv"
    touch -t 202001010000 "$media"
    local key="-v error $media"
    key="${key//[^a-zA-Z0-9]/_}"
    printf 'x,1\r\n' > "$NASCODE_PROBE_CACHE_DIR/$key"
    run ffprobe_safe -v error "$media"
    [ "$status" -eq 0 ]
    [ "$output" = "x,1" ]
}

@test "SUBTITLES: fichier avec sous-titres FR uniquement conserve FR" {
    # Créer un stub ffprobe qui simule un fichier avec subs FR+EN
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"

    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
# Simuler un fichier avec sous-titres FR (index 2) et EN (index 3)
if [[ "$*" =~ "-select_streams v" ]]; then
    # Vidéo principale uniquement (pas d'attached_pic)
    echo "0,0"
fi
if [[ "$*" =~ "-select_streams s" ]]; then
    echo "2,fre"
    echo "3,eng"
fi
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"

    # Utiliser le stub
    PATH="$stub_dir:$PATH"

    local result
    result=$(_build_stream_mapping "/fake/file.mkv")

    # Doit mapper le sous-titre FR (index 2) mais pas EN (index 3)
    [[ "$result" =~ "-map 0:2" ]]
    [[ ! "$result" =~ "-map 0:3" ]]
    # Doit toujours inclure -c:s copy pour éviter la transcodage PGS→SSA
    [[ "$result" =~ "-c:s copy" ]]
}

@test "SUBTITLES: fichier sans sous-titres FR garde tous les sous-titres (fallback)" {
    # Créer un stub ffprobe qui simule un fichier avec subs EN+ES uniquement
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"

    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
# Simuler un fichier avec sous-titres EN (index 2) et ES (index 3) - pas de FR
if [[ "$*" =~ "-select_streams v" ]]; then
    # Vidéo principale uniquement (pas d'attached_pic)
    echo "0,0"
fi
if [[ "$*" =~ "-select_streams s" ]]; then
    echo "2,eng"
    echo "3,spa"
fi
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"

    # Utiliser le stub
    PATH="$stub_dir:$PATH"

    local result
    result=$(_build_stream_mapping "/fake/file.mkv")

    # Aucun FR trouvé → doit garder tous les sous-titres avec -map 0:s?
    [[ "$result" =~ "-map 0:s?" ]]
    # Doit toujours inclure -c:s copy pour éviter la transcodage PGS→SSA
    [[ "$result" =~ "-c:s copy" ]]
}

@test "SUBTITLES: fichier avec plusieurs pistes FR les garde toutes" {
    # Créer un stub ffprobe qui simule un fichier avec 2 pistes FR
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"

    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
# Simuler un fichier avec 2 sous-titres FR (forced + full)
if [[ "$*" =~ "-select_streams s" ]]; then
    echo "2,fre"
    echo "3,eng"
    echo "4,fra"
fi
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"

    PATH="$stub_dir:$PATH"

    local result
    result=$(_build_stream_mapping "/fake/file.mkv")

    # Doit mapper les deux pistes FR (index 2 et 4)
    [[ "$result" =~ "-map 0:2" ]]
    [[ "$result" =~ "-map 0:4" ]]
    [[ ! "$result" =~ "-map 0:3" ]]
    # Doit toujours inclure -c:s copy pour éviter la transcodage PGS→SSA
    [[ "$result" =~ "-c:s copy" ]]
}

@test "SUBTITLES: _build_stream_mapping inclut toujours -c:s copy (protection PGS Blu-ray)" {
    # Vérification explicite que -c:s copy est présent dans tous les cas,
    # pour éviter la régression "bitmap to bitmap" sur les remux Blu-ray.
    local stub_dir="$TEST_TEMP_DIR/stub_pgs"
    mkdir -p "$stub_dir"

    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
# Simuler un remux Blu-ray : 1 vidéo, 1 audio, 3 sous-titres PGS (pas de FR)
if [[ "$*" =~ "-select_streams v" ]]; then
    echo "0,0"
fi
if [[ "$*" =~ "-select_streams s" ]]; then
    echo "5,eng"
    echo "6,eng"
    echo "7,spa"
fi
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"

    PATH="$stub_dir:$PATH"

    local result
    result=$(_build_stream_mapping "/fake/bluray_remux.mkv")

    # Fallback -map 0:s? car pas de FR
    [[ "$result" =~ "-map 0:s?" ]]
    # -c:s copy obligatoire pour ne pas tenter PGS→SSA
    [[ "$result" =~ "-c:s copy" ]]
}

# Stub ffprobe : pistes "index,codec,langue" lues dans $STUB_SUBS.
_stub_ffprobe_subs() {
    local stub_dir="$TEST_TEMP_DIR/stub_subs"
    mkdir -p "$stub_dir"
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
[[ "$*" == *"-select_streams v"* ]] && echo "0,0"
if [[ "$*" == *"-select_streams s"* ]]; then
    if [[ "$*" == *codec_name* ]]; then
        cut -d, -f1,2 <<< "$STUB_SUBS"
    else
        cut -d, -f1,3 <<< "$STUB_SUBS"
    fi
fi
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    PATH="$stub_dir:$PATH"
}

@test "SUBTITLES: mov_text (MP4) est converti en SRT, le MKV le refuse" {
    _stub_ffprobe_subs
    export STUB_SUBS=$'3,mov_text,fra\n4,mov_text,fra'

    local result
    result=$(_build_stream_mapping "/fake/film.mp4")

    [[ "$result" == *"-map 0:3 -map 0:4 -c:s copy -c:s:0 srt -c:s:1 srt" ]]
}

@test "SUBTITLES: seules les pistes mov_text gardées sont converties, au bon rang de sortie" {
    _stub_ffprobe_subs
    # EN écartée : la piste 4 devient la 1re de la sortie, la 5 (PGS) reste copiée
    export STUB_SUBS=$'3,mov_text,eng\n4,mov_text,fre\n5,hdmv_pgs_subtitle,fre'

    local result
    result=$(_build_stream_mapping "/fake/film.mp4")

    [[ "$result" == *"-map 0:4 -map 0:5 -c:s copy -c:s:0 srt" ]]
}

@test "SUBTITLES: sans piste FR, les mov_text sont converties au rang du fichier" {
    _stub_ffprobe_subs
    export STUB_SUBS=$'3,subrip,eng\n4,mov_text,spa'

    local result
    result=$(_build_stream_mapping "/fake/film.mp4")

    [[ "$result" == *"-map 0:s? -c:s copy -c:s:1 srt" ]]
}

@test "SUBTITLES: aucun mux n'écrit -c:s copy sans passer par _build_subtitle_codec_args" {
    # Un "-c:s copy" en dur dans une commande ffmpeg fait échouer les MP4 à sous-titres.
    run grep -nE '^[[:space:]]*-c:v copy .*-c:s copy' "$LIB_DIR"/*.sh
    [ "$status" -eq 1 ]
}

###########################################################
# SECTION 3: AUDIO CODEC COPY VS CONVERT (DÉCISIONNEL)
###########################################################

@test "AUDIO: _get_audio_conversion_info retourne copy si AUDIO_CODEC=copy" {
    AUDIO_CODEC="copy"
    
    local result
    result=$(_get_audio_conversion_info "/fake/file.mkv")
    
    # should_convert (3ème champ) doit être 0
    local should_convert
    should_convert=$(echo "$result" | cut -d'|' -f3)
    [ "$should_convert" -eq 0 ]
}

@test "AUDIO: audio AAC haut bitrate déclenche downscale si cible AAC (stub)" {
    # Créer un stub ffprobe qui simule un fichier avec audio AAC haut bitrate
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
# Simuler audio AAC à 256kbps (> cible 160k * 1.1 = 176k)
echo "codec_name=aac"
echo "bit_rate=256000"
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    
    PATH="$stub_dir:$PATH"
    AUDIO_CODEC="aac"
    
    local result
    result=$(_get_audio_conversion_info "/fake/aac_audio.mkv")
    
    # Smart codec: même codec AAC mais 256k > 176k → should_convert=1 (downscale)
    local should_convert
    should_convert=$(echo "$result" | cut -d'|' -f3)
    [ "$should_convert" -eq 1 ]
}

@test "AUDIO: audio E-AC3 déclenche conversion vers codec efficace (stub)" {
    # Créer un stub ffprobe qui simule un fichier avec audio E-AC3
    # E-AC3 est un codec INEFFICACE → toujours convertir vers Opus/AAC
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
# Simuler audio E-AC3 à 768kbps
echo "codec_name=eac3"
echo "bit_rate=768000"
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    
    PATH="$stub_dir:$PATH"
    AUDIO_CODEC="opus"  # Cible Opus (efficace)
    
    local result
    result=$(_get_audio_conversion_info "/fake/eac3_audio.mkv")
    
    # should_convert doit être 1 (E-AC3 est inefficace → toujours convertir)
    local should_convert
    should_convert=$(echo "$result" | cut -d'|' -f3)
    [ "$should_convert" -eq 1 ]
}

@test "AUDIO: audio AAC bas bitrate est converti vers Opus si cible=opus (stub)" {
    # Créer un stub ffprobe qui simule un fichier avec audio AAC bas bitrate
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
# Simuler audio AAC à 128kbps
echo "codec_name=aac"
echo "bit_rate=128000"
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    
    PATH="$stub_dir:$PATH"
    AUDIO_CODEC="opus"
    
    local result
    result=$(_get_audio_conversion_info "/fake/aac_low.mkv")
    
    # should_convert doit être 1 car Opus (rang 5) est plus efficace que AAC (rang 4)
    local should_convert
    should_convert=$(echo "$result" | cut -d'|' -f3)
    [ "$should_convert" -eq 1 ]
}

@test "AUDIO: audio AAC bas bitrate reste en copy si cible=aac (stub)" {
    # Créer un stub ffprobe qui simule un fichier avec audio AAC bas bitrate
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
# Simuler audio AAC à 128kbps (< seuil 160 par défaut)
echo "codec_name=aac"
echo "bit_rate=128000"
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    
    PATH="$stub_dir:$PATH"
    AUDIO_CODEC="aac"  # Cible = même codec que source
    
    local result
    result=$(_get_audio_conversion_info "/fake/aac_low.mkv")
    
    # should_convert doit être 0 (même codec, bitrate OK)
    local should_convert
    should_convert=$(echo "$result" | cut -d'|' -f3)
    [ "$should_convert" -eq 0 ]
}

@test "AUDIO: _build_audio_params retourne copy si AUDIO_CODEC=copy" {
    AUDIO_CODEC="copy"
    
    local result
    result=$(_build_audio_params "/fake/file.mkv")
    
    [[ "$result" == "-c:a copy" ]]
}

@test "AUDIO: _build_audio_params retourne aac si conversion vers AAC (stub)" {
    # Créer un stub ffprobe qui simule audio E-AC3 haut bitrate
    local stub_dir="$TEST_TEMP_DIR/stub"
    mkdir -p "$stub_dir"
    
    cat > "$stub_dir/ffprobe" << 'STUB'
#!/bin/bash
echo "codec_name=eac3"
echo "bit_rate=768000"
exit 0
STUB
    chmod +x "$stub_dir/ffprobe"
    
    PATH="$stub_dir:$PATH"
    AUDIO_CODEC="aac"
    AUDIO_BITRATE_KBPS=0
    
    local result
    result=$(_build_audio_params "/fake/high_eac3.mkv")
    
    # Doit contenir aac et le bitrate cible (160k par défaut)
    [[ "$result" =~ "aac" ]]
    [[ "$result" =~ "160k" ]] || [[ "$result" =~ "${AUDIO_BITRATE_AAC_DEFAULT}k" ]]
}

###########################################################
# SECTION 4: DOWNSCALE 4K VERS 1080P
###########################################################

@test "DOWNSCALE: _build_downscale_filter_if_needed génère filtre pour 4K" {
    local result
    result=$(_build_downscale_filter_if_needed 3840 2160)
    
    # Doit contenir un filtre scale
    [[ "$result" =~ "scale=" ]]
    [[ "$result" =~ "lanczos" ]]
}

@test "DOWNSCALE: _build_downscale_filter_if_needed vide pour 1080p" {
    local result
    result=$(_build_downscale_filter_if_needed 1920 1080)
    
    # Pas de filtre nécessaire
    [ -z "$result" ]
}

@test "DOWNSCALE: _compute_output_height_for_bitrate calcule 1080 pour 4K" {
    local result
    result=$(_compute_output_height_for_bitrate 3840 2160)
    
    # 4K downscalé vers 1080p
    [ "$result" -eq 1080 ]
}

@test "DOWNSCALE: suffixe inclut résolution de sortie correcte (4K→1080p)" {
    CONVERSION_MODE="serie"
    SINGLE_PASS_MODE=false
    set_conversion_mode_parameters
    
    local result
    result=$(_build_effective_suffix_for_dims 3840 2160)
    
    # Doit inclure 1080p (pas 2160p)
    [[ "$result" =~ "_1080p" ]]
    [[ ! "$result" =~ "_2160p" ]]
}

@test "DOWNSCALE: suffixe inclut résolution de sortie correcte (720p)" {
    CONVERSION_MODE="serie"
    SINGLE_PASS_MODE=false
    set_conversion_mode_parameters
    
    local result
    result=$(_build_effective_suffix_for_dims 1280 720)
    
    [[ "$result" =~ "_720p" ]]
    [[ ! "$result" =~ "_1449k" ]]
}
