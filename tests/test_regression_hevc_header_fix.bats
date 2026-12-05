#!/usr/bin/env bats
###########################################################
# TESTS RÉGRESSION - En-tête HEVC ancien en copie vidéo
# 2 Fast 2 Furious (2026-12-05) : MKV écrit par mkvmerge 7.3 (2015), en-tête
# hvcC « version 0 ». ffmpeg 8 refuse de le recopier dans un MKV :
# "Could not write header (incorrect codec parameters ?)". En mode passthrough,
# la copie est relancée une fois avec -bsf:v hevc_mp4toannexb.
###########################################################

load 'test_helper'

setup() {
    setup_test_env
    load_base_modules
    source "$LIB_DIR/transcode_video.sh"
    source "$LIB_DIR/ffmpeg_pipeline.sh"
    export LOG_SESSION="$TEST_TEMP_DIR/session.log"
    # Sous Linux, config.sh préfixe ffmpeg par « ionice », qui lance le vrai
    # binaire et contourne la fonction ffmpeg factice des tests.
    IO_PRIORITY_CMD=""
    : > "$LOG_SESSION"
    export NO_PROGRESS=true
    export FFMPEG_CALLS="$TEST_TEMP_DIR/calls"
    : > "$FFMPEG_CALLS"
    export IN="$TEST_TEMP_DIR/in.mkv" OUT="$TEST_TEMP_DIR/out.mkv" LOG="$TEST_TEMP_DIR/tmp_x_1_err.log"
    touch "$IN"
}

teardown() {
    teardown_test_env
}

# Environnement factice pour exercer la boucle sans vrai fichier
_stub_passthrough_env() {
    _build_audio_params() { echo "-c:a copy"; }
    _build_stream_mapping() { echo "-map 0"; }
    _compute_total_frames() { echo 0; }
    ffprobe_safe() { echo "${FAKE_CODEC:-hevc}"; }
}

_passthrough() {
    _execute_ffmpeg_pipeline passthrough "$IN" "$OUT" "$LOG" 10 "Film" 2>/dev/null
}

@test "détection: erreur d'en-tête sur source HEVC reconnue, le reste non" {
    _stub_passthrough_env
    echo "[out#0/matroska @ 0x1] Could not write header (incorrect codec parameters ?): Invalid data found when processing input" > "$LOG"
    _passthrough_needs_hevc_header_fix "$LOG" "$IN"

    FAKE_CODEC=h264 run _passthrough_needs_hevc_header_fix "$LOG" "$IN"
    [ "$status" -ne 0 ]

    echo "[af#0:1 @ 0x1] Invalid data found when processing input" > "$LOG"
    run _passthrough_needs_hevc_header_fix "$LOG" "$IN"
    [ "$status" -ne 0 ]

    run _passthrough_needs_hevc_header_fix "$TEST_TEMP_DIR/absent.log" "$IN"
    [ "$status" -ne 0 ]
}

@test "relance: la copie est refaite une fois avec l'en-tête réparé et réussit" {
    _stub_passthrough_env
    ffmpeg() {
        printf '%s\n' "$*" >> "$FFMPEG_CALLS"
        if [[ " $* " != *" -bsf:v hevc_mp4toannexb "* ]]; then
            echo "[out#0/matroska @ 0x1] Could not write header (incorrect codec parameters ?): Invalid data found when processing input" >&2
            return 183
        fi
        echo "progress=end"
        return 0
    }
    run _passthrough
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$FFMPEG_CALLS")" -eq 2 ]
    [[ "$(sed -n 2p "$FFMPEG_CALLS")" == *"-c:v copy -bsf:v hevc_mp4toannexb -c:a copy"* ]]
    grep -q "WARNING: HEVC_HEADER_FIX | Film" "$LOG_SESSION"
}

@test "succès du premier coup: une seule commande, sans réparation d'en-tête" {
    _stub_passthrough_env
    ffmpeg() {
        printf '%s\n' "$*" >> "$FFMPEG_CALLS"
        echo "Could not write header (message parasite dans un log réussi)" >&2
        echo "progress=end"
        return 0
    }
    run _passthrough
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$FFMPEG_CALLS")" -eq 1 ]
    [[ "$(cat "$FFMPEG_CALLS")" != *"-bsf:v"* ]]
    ! grep -q "HEVC_HEADER_FIX" "$LOG_SESSION"
}

@test "relance: pas de nouvel essai pour une autre erreur" {
    _stub_passthrough_env
    ffmpeg() {
        printf '%s\n' "$*" >> "$FFMPEG_CALLS"
        echo "Invalid data found when processing input" >&2
        return 1
    }
    run _passthrough
    [ "$status" -ne 0 ]
    [ "$(wc -l < "$FFMPEG_CALLS")" -eq 1 ]
    ! grep -q "HEVC_HEADER_FIX" "$LOG_SESSION"
}

@test "relance: pas de nouvel essai si la vidéo n'est pas en HEVC" {
    _stub_passthrough_env
    export FAKE_CODEC=h264
    ffmpeg() {
        printf '%s\n' "$*" >> "$FFMPEG_CALLS"
        echo "Could not write header (incorrect codec parameters ?)" >&2
        return 183
    }
    run _passthrough
    [ "$status" -ne 0 ]
    [ "$(wc -l < "$FFMPEG_CALLS")" -eq 1 ]
}

@test "relance: une seule, même si la copie réparée échoue aussi" {
    _stub_passthrough_env
    ffmpeg() {
        printf '%s\n' "$*" >> "$FFMPEG_CALLS"
        echo "Could not write header (incorrect codec parameters ?)" >&2
        return 183
    }
    run _passthrough
    [ "$status" -ne 0 ]
    [ "$(wc -l < "$FFMPEG_CALLS")" -eq 2 ]
}

@test "réel: un MKV HEVC à en-tête version 0 passe en copie grâce à la relance" {
    command -v ffmpeg >/dev/null || skip "ffmpeg absent"
    ffmpeg -hide_banner -encoders 2>/dev/null | grep -q libx265 || skip "libx265 absent"
    local py; py=$(command -v python3 || command -v python || true)
    [[ -n "$py" ]] || skip "python absent"
    local ok="$TEST_TEMP_DIR/ok.mkv"
    ffmpeg -nostdin -hide_banner -loglevel error -y -f lavfi -i testsrc=size=128x72:rate=10 \
        -f lavfi -i sine=d=1 -t 1 -pix_fmt yuv420p -c:v libx265 -x265-params log-level=none \
        -c:a ac3 "$ok"
    # Passer le premier octet de l'en-tête hvcC (CodecPrivate, ID EBML 0x63A2) à 0
    "$py" -I -c '
import sys
d = bytearray(open(sys.argv[1], "rb").read())
i = d.find(bytes([0x63, 0xA2]))
size_len = 2 if d[i + 2] & 0x40 else 1
assert d[i + 2 + size_len] == 1, "hvcC version attendue : 1"
d[i + 2 + size_len] = 0
open(sys.argv[2], "wb").write(d)' "$ok" "$IN"

    # Sans relance, la copie échoue bien comme sur 2 Fast 2 Furious
    run ffmpeg -nostdin -hide_banner -loglevel error -y -i "$IN" -map 0 -c copy "$TEST_TEMP_DIR/brut.mkv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Could not write header"* ]]

    unset FFMPEG_CALLS
    _compute_total_frames() { echo 0; }
    run _passthrough
    [ "$status" -eq 0 ]
    grep -q "HEVC_HEADER_FIX" "$LOG_SESSION"
    ffmpeg -v error -i "$OUT" -f null -
}
