#!/bin/bash
###########################################################
# MAPPAGE DES FLUX (stream mapping)
# 
# Fonctions pures pour la sélection des flux vidéo,
# audio et sous-titres.
#
# NOTE: Ce module n'active pas `set -euo pipefail` car :
# 1. Le point d'entrée (nascode) l'active globalement
# 2. Les recherches de flux peuvent ne rien trouver
#    (retour vide = comportement attendu)
# 3. Les modules sont sourcés, pas exécutés directement
###########################################################

###########################################################
# SÉLECTION SOUS-TITRES FR
###########################################################

# Cherche un flux de sous-titres français dans le fichier.
# Usage: find_french_subtitle_stream <input_file>
# Retourne: index du flux (ex: "0:s:0") ou chaîne vide si non trouvé
find_french_subtitle_stream() {
    local input_file="$1"
    
    # Liste tous les flux de sous-titres avec leurs tags language
    local streams_info
    streams_info=$(ffprobe_safe -v error \
        -select_streams s \
        -show_entries stream=index:stream_tags=language \
        -of csv=p=0 \
        "$input_file" 2>/dev/null)
    
    local stream_index=0
    while IFS=',' read -r index language; do
        # Normaliser la langue en minuscules
        language=$(echo "$language" | tr '[:upper:]' '[:lower:]')
        
        # Chercher les variantes françaises
        if [[ "$language" == "fre" || "$language" == "fra" || "$language" == "french" ]]; then
            echo "0:s:$stream_index"
            return 0
        fi
        ((stream_index++))
    done <<< "$streams_info"
    
    echo ""
}

# Cherche un flux de sous-titres anglais dans le fichier.
# Usage: find_english_subtitle_stream <input_file>
# Retourne: index du flux (ex: "0:s:0") ou chaîne vide si non trouvé
find_english_subtitle_stream() {
    local input_file="$1"
    
    # Liste tous les flux de sous-titres avec leurs tags language
    local streams_info
    streams_info=$(ffprobe_safe -v error \
        -select_streams s \
        -show_entries stream=index:stream_tags=language \
        -of csv=p=0 \
        "$input_file" 2>/dev/null)
    
    local stream_index=0
    while IFS=',' read -r index language; do
        # Normaliser la langue en minuscules
        language=$(echo "$language" | tr '[:upper:]' '[:lower:]')
        
        # Chercher les variantes anglaises
        if [[ "$language" == "eng" || "$language" == "en" || "$language" == "english" ]]; then
            echo "0:s:$stream_index"
            return 0
        fi
        ((stream_index++))
    done <<< "$streams_info"
    
    echo ""
}

###########################################################
# CONSTRUCTION MAPPING SOUS-TITRES
###########################################################

# Construit les paramètres de mapping des sous-titres selon les préférences.
# Usage: build_subtitle_mapping <input_file> [strategy]
# Strategy: "fr_only" | "fr_en" | "all" | "none"
# Retourne: paramètres ffmpeg (ex: "-map 0:s:0 -c:s copy")
build_subtitle_mapping() {
    local input_file="$1"
    local strategy="${2:-fr_en}"
    
    case "$strategy" in
        "none")
            echo "-sn"
            return 0
            ;;
        "all")
            echo "-map 0:s? -c:s copy"
            return 0
            ;;
        "fr_only")
            local fr_stream
            fr_stream=$(find_french_subtitle_stream "$input_file")
            if [[ -n "$fr_stream" ]]; then
                echo "-map $fr_stream -c:s copy"
            else
                echo "-sn"
            fi
            return 0
            ;;
        "fr_en"|*)
            # Stratégie par défaut: FR prioritaire, sinon EN, sinon rien
            local fr_stream en_stream
            fr_stream=$(find_french_subtitle_stream "$input_file")
            
            if [[ -n "$fr_stream" ]]; then
                echo "-map $fr_stream -c:s copy"
                return 0
            fi
            
            en_stream=$(find_english_subtitle_stream "$input_file")
            if [[ -n "$en_stream" ]]; then
                echo "-map $en_stream -c:s copy"
                return 0
            fi
            
            # Aucun sous-titre FR ou EN trouvé
            echo "-sn"
            return 0
            ;;
    esac
}

###########################################################
# ANALYSE DES SOUS-TITRES
###########################################################

# Liste tous les sous-titres avec leurs langues et types.
# Usage: list_subtitle_streams <input_file>
# Retourne: liste au format "index|language|codec|title" par ligne
list_subtitle_streams() {
    local input_file="$1"
    
    ffprobe_safe -v error \
        -select_streams s \
        -show_entries stream=index,codec_name:stream_tags=language,title \
        -of csv=p=0 \
        "$input_file" 2>/dev/null | \
    while IFS=',' read -r index codec language title; do
        echo "${index}|${language:-und}|${codec}|${title:-}"
    done
}

# Compte le nombre de flux de sous-titres.
# Usage: count_subtitle_streams <input_file>
# Retourne: nombre de flux
count_subtitle_streams() {
    local input_file="$1"
    
    local count
    count=$(ffprobe_safe -v error \
        -select_streams s \
        -show_entries stream=index \
        -of csv=p=0 \
        "$input_file" 2>/dev/null | wc -l)
    
    echo "$count"
}

###########################################################
# MAPPING COMPLET (VIDÉO/AUDIO/SOUS-TITRES)
###########################################################

# Codec de sortie des sous-titres : copie, sauf le texte MP4 (mov_text).
# Le MKV refuse mov_text ("Subtitle codec mov_text is not supported") : ces
# pistes sont converties en SRT, les autres restent copiées.
# Usage: _build_subtitle_codec_args <input_file> [index_source...]
# Les index sont ceux des pistes mappées ; sans index, toutes les pistes.
# Retourne: paramètres ffmpeg (ex: "-c:s copy -c:s:0 srt")
_build_subtitle_codec_args() {
    local input_file="$1"
    shift
    local wanted=" $* "

    local streams
    streams=$(ffprobe_safe -v error -select_streams s \
        -show_entries stream=index,codec_name \
        -of csv=p=0 "$input_file" 2>/dev/null || true)

    # -c:s:N désigne la N-ième piste de sous-titres de la sortie.
    local codec_args="-c:s copy" out_pos=0 idx codec
    while IFS=',' read -r idx codec; do
        [[ "$idx" =~ ^[0-9]+$ ]] || continue
        if [[ $# -gt 0 && "$wanted" != *" $idx "* ]]; then
            continue
        fi
        if [[ "$codec" == "mov_text" ]]; then
            codec_args="$codec_args -c:s:$out_pos srt"
        fi
        out_pos=$((out_pos + 1))
    done <<< "$streams"

    echo "$codec_args"
}

# Construit les paramètres de mapping des streams pour ffmpeg.
# - Mappe tous les flux vidéo et audio
# - Filtre les sous-titres pour ne garder que le français (fre/fra)
# - Fallback: si aucun sous-titre FR trouvé, garde tous les sous-titres
# Retourne une chaîne de paramètres -map pour ffmpeg.
_build_stream_mapping() {
    local input_file="$1"

    local mapping=""

    # 1. Video mapping: exclude attached_pic (cover art)
    local video_streams
    video_streams=$(ffprobe_safe -v error -select_streams v \
        -show_entries stream=index:stream_disposition=attached_pic \
        -of csv=p=0 "$input_file" 2>/dev/null)

    if [[ -n "$video_streams" ]]; then
        while IFS=',' read -r idx attached; do
            if [[ "$attached" != "1" ]]; then
                mapping="$mapping -map 0:$idx"
            fi
        done <<< "$video_streams"
    else
        # Fallback: map all video streams if probe fails
        mapping="-map 0:v"
    fi

    # 2. Audio mapping (keep all)
    mapping="$mapping -map 0:a?"

    # Récupérer les index des sous-titres français
    local fr_subs
    fr_subs=$(ffprobe_safe -v error -select_streams s \
        -show_entries stream=index:stream_tags=language \
        -of csv=p=0 "$input_file" 2>/dev/null | \
        awk -F',' '$2 ~ /^(fre|fra|french)$/{print $1}' || true)

    local -a mapped_subs=()
    if [[ -n "$fr_subs" ]]; then
        while IFS= read -r idx; do
            if [[ -n "$idx" ]] && [[ "$idx" =~ ^[0-9]+$ ]]; then
                mapping="$mapping -map 0:$idx"
                mapped_subs+=("$idx")
            fi
        done <<< "$fr_subs"
    else
        mapping="$mapping -map 0:s?"
    fi

    # Toujours copier les sous-titres sans réencodage (sauf mov_text, refusé par le MKV).
    # Sans -c:s copy, FFmpeg tente de transcoder les sous-titres PGS (bitmap Blu-ray)
    # en SSA (texte), ce qui est impossible et provoque une erreur fatale.
    mapping="$mapping $(_build_subtitle_codec_args "$input_file" ${mapped_subs[@]+"${mapped_subs[@]}"})"

    echo "$mapping"
}
