#!/bin/bash
###########################################################
# ANALYSE DES MÉTADONNÉES VIDÉO
#
# NOTE: Ce module n'active pas `set -euo pipefail` car :
# 1. Le point d'entrée (nascode) l'active globalement
# 2. ffprobe peut retourner des codes non-zéro pour des
#    fichiers corrompus (comportement géré par le code)
# 3. Les modules sont sourcés, pas exécutés directement
###########################################################

# Durée réelle de la piste vidéo principale, en secondes. Vide si indéterminable.
#
# Ne pas utiliser format=duration pour juger d'une conversion : le conteneur
# prend la piste la plus longue, et un sous-titre qui déborde du film gonfle
# cette valeur de plusieurs minutes.
#
# Ordre : durée du flux (MP4...) ou tag DURATION (MKV, éventuellement suffixé
# par la langue : DURATION-eng) ; à défaut (MKV sans tags), dernier paquet vidéo ;
# en dernier recours, durée du conteneur.
# Usage: get_video_duration_seconds <file>
get_video_duration_seconds() {
    local file="$1"

    local value
    value=$(ffprobe_safe -v error -select_streams V:0 \
        -show_entries stream=duration:stream_tags \
        -of default=noprint_wrappers=1 "$file" 2>/dev/null | awk -F= '
        { sub(/\r$/, ""); key = toupper($1); val = $2 }
        key == "DURATION" && val ~ /^[0-9]+(\.[0-9]+)?$/ { stream = val + 0 }
        key ~ /^TAG:DURATION/ && val ~ /^[0-9]+:[0-9]+:[0-9]+(\.[0-9]+)?$/ && !tag {
            split(val, t, ":"); tag = t[1] * 3600 + t[2] * 60 + t[3]
        }
        END { r = (stream > 0) ? stream : tag; if (r > 0) printf "%.3f\n", r }' || true)
    if [[ -n "$value" ]]; then
        printf '%s\n' "$value"
        return 0
    fi

    local container
    container=$(ffprobe_safe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 "$file" 2>/dev/null | head -n1 | tr -d '\r\n ' || true)
    [[ "$container" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 0

    # Lire seulement la fin du fichier : le seek retombe sur le dernier point
    # d'entrée vidéo, même si le conteneur annonce une durée trop longue.
    local start
    start=$(awk -v d="$container" 'BEGIN { s = d - 120; if (s < 0) s = 0; printf "%.3f", s }')
    value=$(ffprobe_safe -v error -select_streams V:0 -read_intervals "${start}%" \
        -show_entries packet=pts_time -of csv=p=0 "$file" 2>/dev/null | awk -F, '
        { sub(/\r$/, "") }
        $1 ~ /^[0-9]+(\.[0-9]+)?$/ && $1 + 0 > max { max = $1 + 0 }
        END { if (max > 0) printf "%.3f\n", max }' || true)

    printf '%s\n' "${value:-$container}"
}

# Compare la durée vidéo d'un fichier converti à celle de sa référence.
# Écart toléré : max(2 s, 0,2 %), soit 14 s sur un film de 2 h. Une conversion
# saine conserve la durée à quelques millisecondes près.
# Sortie : "<durée_référence>|<durée_sortie>"
# Retour : 0 durées cohérentes | 1 écart | 2 au moins une durée indéterminable
# Usage: compare_video_durations <reference> <output>
compare_video_durations() {
    local dur_ref dur_out
    dur_ref=$(get_video_duration_seconds "$1")
    dur_out=$(get_video_duration_seconds "$2")
    printf '%s|%s\n' "$dur_ref" "$dur_out"

    [[ -n "$dur_ref" && -n "$dur_out" ]] || return 2

    awk -v a="$dur_ref" -v b="$dur_out" 'BEGIN {
        d = a - b; if (d < 0) d = -d
        tol = a * 0.002; if (tol < 2) tol = 2
        exit (d <= tol) ? 0 : 1 }'
}

# Les statistiques Matroska des pistes (BPS, NUMBER_OF_BYTES, …) sont écrites
# par mkvmerge. Un réencodage par ffmpeg les recopie telles quelles : elles
# décrivent alors l'ancien fichier (ex. audio annoncé à 384 kbps, réel 164).
# On les juge périmées quand la somme des NUMBER_OF_BYTES dépasse la taille du
# fichier ; le tag BPS est alors ignoré.
# Usage: media_stats_tags_stale <file>   (retour 0 = périmées)
media_stats_tags_stale() {
    local file="$1" out
    out=$(ffprobe_safe -v error \
        -show_entries format=size:stream_tags=NUMBER_OF_BYTES \
        -of default=noprint_wrappers=1 \
        "$file" 2>/dev/null || true)
    awk -F= '
        /^size=/ { s = $2 }
        /^TAG:NUMBER_OF_BYTES(-[A-Za-z]+)?=/ { b += $2 }
        END { exit (s + 0 > 0 && b + 0 > s + 0) ? 0 : 1 }
    ' <<< "$out"
}

# Options ffmpeg qui retirent ces statistiques des pistes réencodées : la
# sortie garde les autres métadonnées (langue, titre, dates…) sans annoncer
# l'ancien débit. Les pistes copiées gardent les leurs, toujours justes.
# Usage: media_stats_strip_args <v|a> [params_audio]
#   a : rien si params_audio est une copie ("-c:a copy").
MEDIA_STATS_TAG_KEYS="BPS DURATION NUMBER_OF_FRAMES NUMBER_OF_BYTES _STATISTICS_WRITING_APP _STATISTICS_WRITING_DATE_UTC _STATISTICS_TAGS"
media_stats_strip_args() {
    local sel="$1" audio_params="${2:-}" k out=""
    if [[ "$sel" == a ]]; then
        [[ -z "$audio_params" || "$audio_params" == "-c:a copy"* || "$audio_params" == "-an"* ]] && return 0
    fi
    for k in $MEDIA_STATS_TAG_KEYS; do
        out+=" -metadata:s:$sel $k= -metadata:s:$sel $k-eng="
    done
    echo "${out# }"
}

# Débit réel (bits/s) d'une piste, mesuré sur les paquets des 120 premières
# secondes. Sert quand le tag BPS est périmé et que ffprobe n'a pas de débit.
# Usage: media_measure_stream_bitrate <file> <sélecteur ex. a:0>   (vide si échec)
media_measure_stream_bitrate() {
    local file="$1" sel="$2"
    ffprobe_safe -v error -select_streams "$sel" -read_intervals "%+120" \
        -show_entries packet=pts_time,size -of csv=p=0 "$file" 2>/dev/null \
        | awk -F, '
            $1 ~ /^[0-9.]+$/ && $2 ~ /^[0-9]+$/ {
                if (t0 == "" || $1 < t0) t0 = $1
                if ($1 > t1) t1 = $1
                bytes += $2
            }
            END { if (t1 - t0 >= 10) printf "%.0f\n", bytes * 8 / (t1 - t0) }'
}

# Récupère TOUTES les métadonnées nécessaires en un seul appel ffprobe.
# Optimise les performances en évitant les appels multiples.
# Usage: get_full_media_metadata <file>
# Retourne: video_bitrate|video_codec|duration|width|height|pix_fmt|audio_codec|audio_bitrate
get_full_media_metadata() {
    local file="$1"
    
    # Appel unique ffprobe pour format + streams
    # On récupère tout ce qui est potentiellement utile
    local output
    output=$(ffprobe_safe -v error \
        -show_entries format=duration,bit_rate \
        -show_entries stream=index,codec_type,codec_name,bit_rate,width,height,pix_fmt:stream_tags=BPS \
        -of default=noprint_wrappers=0 \
        "$file" 2>/dev/null || true)
    
    # Statistiques recopiées d'un ancien fichier : tag BPS ignoré
    local stale_bps=0
    media_stats_tags_stale "$file" && stale_bps=1

    # Parsing avec awk pour extraire les infos vidéo (premier flux vidéo) et audio (premier flux audio)
    local parsed
    parsed=$(echo "$output" | awk -F= -v stale_bps="$stale_bps" '
    BEGIN {
        v_idx=-1; a_idx=-1;
        # Global results
        res_v_bitrate=0; res_v_codec=""; res_v_width=0; res_v_height=0; res_v_pix_fmt="";
        res_a_codec=""; res_a_bitrate=0;
        
        # Format info
        f_duration=0; f_bitrate=0;
        
        # Current stream info
        curr_idx=-1; curr_type=""; curr_codec=""; curr_bitrate=0; curr_width=0; curr_height=0; curr_pix_fmt=""; curr_bps=0;
    }

    # Function to commit current stream
    function commit_stream() {
        if (curr_idx == -1) return;
        
        if (curr_type == "video" && v_idx == -1) {
            v_idx = curr_idx;
            res_v_codec = curr_codec;
            res_v_bitrate = curr_bitrate;
            if (res_v_bitrate == 0 || res_v_bitrate == "N/A") res_v_bitrate = curr_bps;
            res_v_width = curr_width;
            res_v_height = curr_height;
            res_v_pix_fmt = curr_pix_fmt;
        }
        if (curr_type == "audio" && a_idx == -1) {
            a_idx = curr_idx;
            res_a_codec = curr_codec;
            res_a_bitrate = curr_bitrate;
            if (res_a_bitrate == 0 || res_a_bitrate == "N/A") res_a_bitrate = curr_bps;
        }
    }

    /^\[STREAM\]/ {
        commit_stream();
        curr_idx = -2; # Mark as inside stream but index not yet found
        # Reset current stream vars
        curr_type=""; curr_codec=""; curr_bitrate=0; curr_width=0; curr_height=0; curr_pix_fmt=""; curr_bps=0;
    }

    /^\[\/STREAM\]/ {
        commit_stream();
        curr_idx = -1;
    }

    /^\[FORMAT\]/ {
        commit_stream(); # Safety
        curr_idx = -1;
    }

    /^index=/ {
        curr_idx = $2;
    }

    /^codec_type=/ { curr_type = $2 }
    /^codec_name=/ { curr_codec = $2 }
    /^bit_rate=/ {
        if (curr_idx != -1) curr_bitrate = $2
        else f_bitrate = $2
    }
    /^width=/ { curr_width = $2 }
    /^height=/ { curr_height = $2 }
    /^pix_fmt=/ { curr_pix_fmt = $2 }
    /^TAG:BPS=/ { if (!stale_bps) curr_bps = $2 }
    /^duration=/ { f_duration = $2 }
    
    END {
        commit_stream(); # Commit the last stream
        
        # Final logic
        if (res_v_bitrate == 0 || res_v_bitrate == "N/A") res_v_bitrate = f_bitrate;
        
        # Cleanup
        if (res_v_bitrate == "N/A") res_v_bitrate=0;
        if (res_a_bitrate == "N/A") res_a_bitrate=0;
        if (f_duration == "N/A") f_duration=0;
        
        print res_v_bitrate "|" res_v_codec "|" f_duration "|" res_v_width "|" res_v_height "|" res_v_pix_fmt "|" res_a_codec "|" res_a_bitrate
    }
    ')
    
    # Valider que le champ codec vidéo est présent.
    # Un codec vide indique que ffprobe n'a pas trouvé de stream vidéo valide
    # (fichier corrompu, format non supporté, ou ffprobe silencieusement vide).
    local _check_bitrate _check_codec
    IFS='|' read -r _check_bitrate _check_codec _ <<< "$parsed"
    if [[ -z "$_check_codec" ]]; then
        return 1
    fi

    echo "$parsed"
}

get_video_metadata() {
    local file="$1"
    local metadata_output
    local format_output
    
    # Récupération des métadonnées du stream vidéo
    metadata_output=$(ffprobe_safe -v error \
        -select_streams v:0 \
        -show_entries stream=bit_rate,codec_name:stream_tags=BPS \
        -of default=noprint_wrappers=1 \
        "$file" 2>/dev/null || true)
    
    # Récupération séparée des métadonnées du format (container)
    # Note: -select_streams empêche l'accès aux infos format, donc requête séparée
    format_output=$(ffprobe_safe -v error \
        -show_entries format=bit_rate,duration \
        "$file" 2>/dev/null || true)
    
    # Single-pass awk : 1 fork au lieu de 3 pour le stream.
    local stream_parsed
    stream_parsed=$(awk -F= '
        /^bit_rate=/   { if (br == "") br = $2 }
        /^codec_name=/ { codec = $2 }
        /^TAG:BPS=/    { bps = $2 }
        END { print br "|" codec "|" bps }
    ' <<< "$metadata_output")
    local bitrate_stream codec bitrate_bps
    IFS='|' read -r bitrate_stream codec bitrate_bps <<< "$stream_parsed"

    # Single-pass awk : 1 fork au lieu de 2 pour le format.
    local format_parsed
    format_parsed=$(awk -F= '
        /^bit_rate=/ { br = $2 }
        /^duration=/ { dur = $2 }
        END { print br "|" dur }
    ' <<< "$format_output")
    local bitrate_container duration
    IFS='|' read -r bitrate_container duration <<< "$format_parsed"
    
    # Nettoyage des valeurs
    bitrate_stream=$(clean_number "$bitrate_stream")
    bitrate_bps=$(clean_number "$bitrate_bps")
    [[ -n "$bitrate_bps" ]] && media_stats_tags_stale "$file" && bitrate_bps=""
    bitrate_container=$(clean_number "$bitrate_container")
    
    # Détermination du bitrate prioritaire
    # Priorité : bitrate stream > tag BPS > bitrate container (fallback)
    local bitrate=0
    if [[ -n "$bitrate_stream" && "$bitrate_stream" -gt 0 ]]; then 
        bitrate="$bitrate_stream"
    elif [[ -n "$bitrate_bps" && "$bitrate_bps" -gt 0 ]]; then 
        bitrate="$bitrate_bps"
    elif [[ -n "$bitrate_container" && "$bitrate_container" -gt 0 ]]; then 
        bitrate="$bitrate_container"
    fi
    
    if ! [[ "$bitrate" =~ ^[0-9]+$ ]]; then 
        bitrate=0
    fi
    
    if [[ -z "$duration" ]] || ! [[ "$duration" =~ ^[0-9.]+$ ]]; then 
        duration=1
    fi
    
    # Retour des valeurs séparées par des pipes
    echo "${bitrate}|${codec}|${duration}"
}

###########################################################
# ANALYSE DES PROPRIÉTÉS AUDIO
###########################################################

# Récupère les infos audio du premier flux audio d'un fichier.
# Centralise les appels ffprobe audio pour éviter les duplications.
# Usage: _probe_audio_info <file>
# Retour: codec|bitrate_kbps (bitrate en kbps, 0 si non disponible)
_probe_audio_info() {
    local file="$1"
    
    local audio_info
    audio_info=$(ffprobe_safe -v error \
        -select_streams a:0 \
        -show_entries stream=codec_name,bit_rate:stream_tags=BPS \
        -of default=noprint_wrappers=1 \
        "$file" 2>/dev/null || true)
    
    # Single-pass awk : 1 fork au lieu de 3 par appel.
    local parsed
    parsed=$(awk -F= '
        /^codec_name=/ { if (codec == "") codec = $2 }
        /^bit_rate=/   { if (br == "")    br = $2 }
        /^TAG:BPS=/    { if (bps == "")   bps = $2 }
        END { print codec "|" br "|" bps }
    ' <<< "$audio_info")
    local codec bitrate bitrate_tag bitrate_kbps
    IFS='|' read -r codec bitrate bitrate_tag <<< "$parsed"

    # Utiliser le tag BPS si bitrate direct non disponible (et s'il n'est pas périmé)
    if [[ -z "$bitrate" || "$bitrate" == "N/A" ]]; then
        if [[ -z "$bitrate_tag" ]]; then
            bitrate=""
        elif media_stats_tags_stale "$file"; then
            bitrate=$(media_measure_stream_bitrate "$file" a:0)
        else
            bitrate="$bitrate_tag"
        fi
    fi

    # Convertir en kbps
    if declare -f clean_number &>/dev/null; then
        bitrate=$(clean_number "$bitrate")
    fi
    bitrate_kbps=0
    if [[ -n "$bitrate" && "$bitrate" =~ ^[0-9]+$ ]]; then
        bitrate_kbps=$((bitrate / 1000))
    fi

    echo "${codec}|${bitrate_kbps}"
}

# Récupère le nombre de canaux et le layout audio du premier flux audio.
# Usage: _probe_audio_channels <file>
# Retour: channels|channel_layout (ex: "6|5.1" ou "2|stereo" ou "6|" si layout indéfini)
_probe_audio_channels() {
    local file="$1"
    
    local audio_info
    audio_info=$(ffprobe_safe -v error \
        -select_streams a:0 \
        -show_entries stream=channels,channel_layout \
        -of default=noprint_wrappers=1 \
        "$file" 2>/dev/null || true)
    
    # Single-pass awk : 1 fork au lieu de 2 par appel.
    local parsed
    parsed=$(awk -F= '
        /^channels=/       { if (ch == "")  ch = $2 }
        /^channel_layout=/ { if (lay == "") lay = $2 }
        END { print ch "|" lay }
    ' <<< "$audio_info")
    local channels channel_layout
    IFS='|' read -r channels channel_layout <<< "$parsed"

    # Valeurs par défaut si non disponibles
    [[ -z "$channels" || "$channels" == "N/A" ]] && channels="2"
    [[ "$channel_layout" == "N/A" ]] && channel_layout=""

    echo "${channels}|${channel_layout}"
}

# Récupère les infos audio complètes (codec, bitrate, channels) en un seul appel.
# Usage: _probe_audio_full <file>
# Retour: codec|bitrate_kbps|channels|channel_layout
_probe_audio_full() {
    local file="$1"
    
    local audio_info
    audio_info=$(ffprobe_safe -v error \
        -select_streams a:0 \
        -show_entries stream=codec_name,bit_rate,channels,channel_layout:stream_tags=BPS \
        -of default=noprint_wrappers=1 \
        "$file" 2>/dev/null || true)
    
    # Single-pass awk : 1 fork au lieu de 5 par appel.
    local parsed
    parsed=$(awk -F= '
        /^codec_name=/     { if (codec == "") codec = $2 }
        /^bit_rate=/       { if (br == "")    br = $2 }
        /^TAG:BPS=/        { if (bps == "")   bps = $2 }
        /^channels=/       { if (ch == "")    ch = $2 }
        /^channel_layout=/ { if (lay == "")   lay = $2 }
        END { print codec "|" br "|" bps "|" ch "|" lay }
    ' <<< "$audio_info")
    local codec bitrate bitrate_tag bitrate_kbps channels channel_layout
    IFS='|' read -r codec bitrate bitrate_tag channels channel_layout <<< "$parsed"
    
    # Utiliser le tag BPS si bitrate direct non disponible (et s'il n'est pas périmé)
    if [[ -z "$bitrate" || "$bitrate" == "N/A" ]]; then
        if [[ -z "$bitrate_tag" ]]; then
            bitrate=""
        elif media_stats_tags_stale "$file"; then
            bitrate=$(media_measure_stream_bitrate "$file" a:0)
        else
            bitrate="$bitrate_tag"
        fi
    fi
    
    # Convertir en kbps
    if declare -f clean_number &>/dev/null; then
        bitrate=$(clean_number "$bitrate")
    fi
    bitrate_kbps=0
    if [[ -n "$bitrate" && "$bitrate" =~ ^[0-9]+$ ]]; then
        bitrate_kbps=$((bitrate / 1000))
    fi
    
    # Valeurs par défaut
    [[ -z "$channels" || "$channels" == "N/A" ]] && channels="2"
    [[ "$channel_layout" == "N/A" ]] && channel_layout=""
    
    echo "${codec}|${bitrate_kbps}|${channels}|${channel_layout}"
}

###########################################################
# ANALYSE DES PROPRIÉTÉS VIDÉO (RÉSOLUTION / PIX_FMT)
###########################################################

# Récupère des infos de base sur le flux vidéo (résolution + pixel format).
# Usage: get_video_stream_props <file>
# Retour: width|height|pix_fmt (valeurs vides si non disponibles)
get_video_stream_props() {
    local file="$1"
    local out
    out=$(ffprobe_safe -v error \
        -select_streams v:0 \
        -show_entries stream=width,height,pix_fmt \
        -of default=noprint_wrappers=1 \
        "$file" 2>/dev/null || true)

    # Single-pass awk : 1 fork au lieu de 3 par appel.
    local parsed
    parsed=$(awk -F= '
        /^width=/   { if (w == "")  w = $2 }
        /^height=/  { if (h == "")  h = $2 }
        /^pix_fmt=/ { if (pf == "") pf = $2 }
        END { print w "|" h "|" pf }
    ' <<< "$out")
    local width height pix_fmt
    IFS='|' read -r width height pix_fmt <<< "$parsed"

    echo "${width}|${height}|${pix_fmt}"
}

###########################################################
# DÉTECTION HARDWARE ACCELERATION
###########################################################

# Détecte et définit la variable HWACCEL utilisée pour le décodage matériel.
# Appelée une fois au démarrage pour configurer le décodeur.
detect_hwaccel() {
    # shellcheck disable=SC2034
    HWACCEL=""

    # macOS -> videotoolbox
    if [[ "$(uname -s)" == "Darwin" ]]; then
        # shellcheck disable=SC2034
        HWACCEL="videotoolbox"
    else
        # Linux/autre : CUDA uniquement si nvidia-smi confirme un GPU disponible.
        # Forcer cuda sans vérification provoque un pic RAM+VRAM simultané en mode
        # adaptatif AV1 (SVT-AV1 + enable-overlays) → crash machine.
        if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null; then
            # shellcheck disable=SC2034
            HWACCEL="cuda"
        fi
    fi
}
