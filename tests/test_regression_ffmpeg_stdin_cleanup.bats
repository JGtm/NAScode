#!/usr/bin/env bats
###########################################################
# RÉGRESSIONS - stdin de ffmpeg et nettoyage après Ctrl+C
#
# Cas réel (saison complète, mode -s) : convert_file héritait de la queue
# (`done < "$QUEUE"`) comme stdin. ffmpeg lisait les chemins comme des touches ;
# un « c » ouvrait son invite « Enter command: » et son fil principal bouclait :
# progression figée, ffmpeg qui ne se termine jamais, insensible à SIGTERM,
# donc orphelin à 100 % CPU après Ctrl+C. Les .in/.out (plusieurs Go) restaient
# dans TMP_DIR.
###########################################################

load 'test_helper'

setup() {
    setup_test_env
    export SCRIPT_DIR="$PROJECT_ROOT"
    export EXECUTION_TIMESTAMP="test_$$"
    export NO_PROGRESS=true
    export PARALLEL_JOBS=1
    export LIMIT_FILES=0
    export QUEUE="$TEST_TEMP_DIR/Queue"
    export OUTPUT_DIR="$TEST_TEMP_DIR/out"
    mkdir -p "$OUTPUT_DIR"
}

teardown() {
    [[ -n "${FAKE_PID:-}" ]] && kill -9 "$FAKE_PID" 2>/dev/null || true
    teardown_test_env
}

###########################################################
# 1. convert_file ne doit pas hériter de la queue comme stdin
###########################################################

@test "régression: convert_file ne lit pas la queue sur stdin (mode simple)" {
    # Des noms contenant des « c » et des « h », comme les vrais épisodes
    printf '%s\0' "/s/Série - 1x01 - caméra.mkv" "/s/Série - 1x02 - continue.mkv" \
        "/s/Série - 1x03 - accident.mkv" > "$QUEUE"

    run bash -c '
        source "$1/lib/ui.sh"; source "$1/lib/config.sh"; source "$1/lib/utils.sh"
        source "$1/lib/processing.sh"
        DONE="$2/done"; LEAK="$2/leak"
        check_off_peak_before_processing() { return 0; }
        notify_event() { :; }
        # Simule ffmpeg : lit stdin comme le clavier
        convert_file() {
            local k
            if IFS= read -r -n 1 -t 1 k; then echo "lu:[$k]" >> "$LEAK"; fi
            echo "$1" >> "$DONE"
        }
        _process_queue_simple
        echo "done=$(wc -l < "$DONE" | tr -d " ")"
        [[ -f "$LEAK" ]] && cat "$LEAK"
        exit 0
    ' _ "$PROJECT_ROOT" "$TEST_TEMP_DIR"
    [ "$status" -eq 0 ]
    [[ "$output" == *"done=3"* ]]
    [[ "$output" != *"lu:"* ]]
}

@test "contrat: chaque convert_file lancé en arrière-plan a stdin sur /dev/null" {
    local bad
    bad=$(grep -nE 'convert_file .*&[[:space:]]*$' "$PROJECT_ROOT/lib/processing.sh" | grep -v '< /dev/null' || true)
    [ -z "$bad" ]
    [ "$(grep -cE 'convert_file .*< /dev/null &' "$PROJECT_ROOT/lib/processing.sh")" -ge 2 ]
}

@test "contrat: tous les appels ffmpeg de lib/ passent -nostdin" {
    # detect.sh n'interroge que les capacités (-filters, -version) au démarrage.
    local bad
    bad=$(grep -rnE '(^|[[:space:](])ffmpeg -' "$PROJECT_ROOT/lib" \
        | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' \
        | grep -v 'lib/detect.sh' \
        | grep -v -- '-nostdin' || true)
    if [[ -n "$bad" ]]; then echo "$bad"; fi
    [ -z "$bad" ]
}

###########################################################
# 2. Arrêt forcé des encodeurs qui ignorent SIGTERM
###########################################################

# Prépare dans FAKE_CMD la commande d'un faux encodeur nommé « nasfakeenc »
# qui attend ~30 s. Lien symbolique vers sleep : macOS tue une copie de
# /bin/sleep (signature invalide) et nomme un script « /bin/bash » ; le lien
# garde son propre nom dans `ps -o comm`. Mais le sleep multi-appel de uutils
# (Ubuntu récent) refuse de tourner sous un autre nom : on prend alors un lien
# vers bash, qui attend sur une FIFO sans lancer de processus enfant.
_prepare_fake_encoder() {
    local fake="$TEST_TEMP_DIR/nasfakeenc"
    ln -s "$(command -v sleep)" "$fake"
    if "$fake" 0 2>/dev/null; then
        FAKE_CMD=("$fake" 30)
        return 0
    fi
    rm -f "$fake"
    ln -s "$(command -v bash)" "$fake"
    mkfifo "$TEST_TEMP_DIR/fake_fifo"
    FAKE_CMD=("$fake" -c 'trap "" TERM; exec 3<>"$1"; read -r -t 30 -u 3 _' _ "$TEST_TEMP_DIR/fake_fifo")
}

@test "cleanup: un encodeur descendant qui ignore SIGTERM est tué (SIGKILL après grâce)" {
    # Faux encodeur au nom unique qui ignore SIGTERM
    _prepare_fake_encoder
    bash -c 'trap "" TERM; exec "$@"' _ "${FAKE_CMD[@]}" &
    FAKE_PID=$!
    sleep 0.3
    kill -0 "$FAKE_PID"

    source "$LIB_DIR/lock.sh"
    _CLEANUP_KILL_NAMES="nasfakeenc"
    local -a found=()
    mapfile -t found < <(_cleanup_descendant_encoders "$$")
    [ "${#found[@]}" -eq 1 ]
    [ "${found[0]}" = "$FAKE_PID" ]

    _cleanup_kill_survivors 2 "${found[@]}"
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$FAKE_PID" 2>/dev/null || break; sleep 0.1; done
    ! kill -0 "$FAKE_PID" 2>/dev/null
}

@test "cleanup: sans ps -o (MSYS), les descendants sont trouvés via /proc" {
    [[ -r /proc/self/stat ]] || skip "pas de /proc (macOS)"
    _prepare_fake_encoder
    bash -c 'trap "" TERM; exec "$@"' _ "${FAKE_CMD[@]}" &
    FAKE_PID=$!
    sleep 0.3

    source "$LIB_DIR/lock.sh"
    # ps de Cygwin/MSYS : -A et -o inconnus, rien sur stdout
    ps() { echo "ps: unknown option -- A" >&2; return 1; }
    _CLEANUP_KILL_NAMES="nasfakeenc"
    local -a found=()
    mapfile -t found < <(_cleanup_descendant_encoders "$$")
    [ "${#found[@]}" -eq 1 ]
    [ "${found[0]}" = "$FAKE_PID" ]
    # Attendre la mort effective : sous Cygwin, un processus tué reste visible
    # un instant et serait relevé par le test suivant.
    kill -9 "$FAKE_PID" 2>/dev/null || true
    local i
    for i in $(seq 1 50); do kill -0 "$FAKE_PID" 2>/dev/null || break; sleep 0.1; done
}

@test "cleanup: un encodeur qui n'est pas un descendant n'est jamais visé" {
    _prepare_fake_encoder
    # Double fork : le faux encodeur est rattaché à PID 1, hors de notre arbre
    ( "${FAKE_CMD[@]}" & echo $! > "$TEST_TEMP_DIR/pid"; echo "$BASHPID" > "$TEST_TEMP_DIR/sub" )
    FAKE_PID=$(cat "$TEST_TEMP_DIR/pid")
    local sub_pid i
    sub_pid=$(cat "$TEST_TEMP_DIR/sub")
    # Sous charge (suite parallèle, surtout Cygwin), le rattachement à PID 1
    # n'est effectif qu'une fois le sous-shell intermédiaire disparu.
    for i in $(seq 1 50); do
        kill -0 "$sub_pid" 2>/dev/null || break
        sleep 0.1
    done
    if [[ -r "/proc/$FAKE_PID/stat" ]]; then
        for i in $(seq 1 50); do
            [[ "$(awk '{ print $4 }' "/proc/$FAKE_PID/stat" 2>/dev/null)" != "$sub_pid" ]] && break
            sleep 0.1
        done
    fi
    kill -0 "$FAKE_PID"

    source "$LIB_DIR/lock.sh"
    _CLEANUP_KILL_NAMES="nasfakeenc"
    run _cleanup_descendant_encoders "$$"
    [[ " ${output//$'\n'/ } " != *" $FAKE_PID "* ]]
}

@test "cleanup: sans encodeur, _cleanup_kill_survivors rend la main tout de suite" {
    source "$LIB_DIR/lock.sh"
    local t0=$SECONDS
    _cleanup_kill_survivors 10
    [ $(( SECONDS - t0 )) -lt 1 ]
}

###########################################################
# 3. Temporaires d'une conversion interrompue
###########################################################

@test "temporaires: _get_temp_filename et _get_temp_workdir enregistrent leurs chemins" {
    run bash -c '
        export TMP_DIR="$2" EXECUTION_TIMESTAMP=reg
        source "$1/lib/ui.sh"; source "$1/lib/utils.sh"; source "$1/lib/conversion_prep.sh"
        a=$(_get_temp_filename "/s/ep.mkv" ".in")
        b=$(_get_temp_workdir "/s/ep.mkv")
        reg=$(_tmp_registry_path)
        grep -qxF "$a" "$reg" && grep -qxF "$b" "$reg" && echo OK
    ' _ "$PROJECT_ROOT" "$TMP_DIR"
    [ "$status" -eq 0 ]
    [ "$output" = "OK" ]
}

@test "temporaires: après interruption, les fichiers du run sont supprimés (et rien hors TMP_DIR)" {
    local outside="$TEST_TEMP_DIR/hors_tmp.mkv"
    echo keep > "$outside"
    run bash -c '
        export TMP_DIR="$2" EXECUTION_TIMESTAMP=intr
        source "$1/lib/ui.sh"; source "$1/lib/utils.sh"; source "$1/lib/conversion_prep.sh"
        source "$1/lib/lock.sh"
        in=$(_get_temp_filename "/s/ep.mkv" ".in"); echo x > "$in"
        log=$(_get_temp_filename "/s/ep.mkv" "_err.log"); echo x > "$log"; echo x > "$log.pass1"
        wd=$(_get_temp_workdir "/s/ep.mkv"); mkdir -p "$wd"; echo x > "$wd/seg"
        _register_temp_path "$3"
        _cleanup_run_temp_files
        ls -A "$TMP_DIR"
    ' _ "$PROJECT_ROOT" "$TMP_DIR" "$outside"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ -f "$outside" ]
}

@test "temporaires: en fin normale, seuls les dossiers de travail vides sont retirés" {
    run bash -c '
        export TMP_DIR="$2" EXECUTION_TIMESTAMP=norm
        source "$1/lib/ui.sh"; source "$1/lib/utils.sh"; source "$1/lib/conversion_prep.sh"
        source "$1/lib/lock.sh"
        out=$(_get_temp_filename "/s/ep.mkv" ".out.mkv"); echo x > "$out"
        wd=$(_get_temp_workdir "/s/ep.mkv"); mkdir -p "$wd"
        _cleanup_run_empty_workdirs
        ls -A "$TMP_DIR"
    ' _ "$PROJECT_ROOT" "$TMP_DIR"
    [ "$status" -eq 0 ]
    [[ "$output" == tmp_*".out.mkv" ]]
}

@test "temporaires: au démarrage, les restes d'un run coupé (reboot) sont supprimés, pas ceux du run en cours" {
    local outside="$TEST_TEMP_DIR/hors_tmp.mkv"
    echo keep > "$outside"
    run bash -c '
        export TMP_DIR="$2" LOG_SESSION="$2/../session_stale.log"
        source "$1/lib/ui.sh"; source "$1/lib/utils.sh"; source "$1/lib/conversion_prep.sh"
        source "$1/lib/lock.sh"
        # Run précédent, coupé net : son registre et ses fichiers restent
        EXECUTION_TIMESTAMP=old
        in=$(_get_temp_filename "/s/ep.mkv" ".in"); echo x > "$in"
        log=$(_get_temp_filename "/s/ep.mkv" "_err.log"); echo x > "$log.pass1"
        wd=$(_get_temp_workdir "/s/ep.mkv"); mkdir -p "$wd"; echo x > "$wd/x265.log"
        _register_temp_path "$3"
        mv "$(_tmp_registry_path)" "$TMP_DIR/.run_tmp_old_999999"
        # Run en cours
        EXECUTION_TIMESTAMP=new
        cur=$(_get_temp_filename "/s/film.mkv" ".in"); echo x > "$cur"
        _cleanup_stale_run_temp_files
        ls -A "$TMP_DIR" | sort
    ' _ "$PROJECT_ROOT" "$TMP_DIR" "$outside"
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | wc -l)" -eq 2 ]
    [[ "$output" == *".run_tmp_new_"* ]]
    [[ "$output" == *"tmp_"*".in"* ]]
    [[ "$output" != *".run_tmp_old_"* ]]
    [[ "$output" != *"work_"* ]]
    [ -f "$outside" ]
    grep -q "CLEANUP_STALE_TEMP" "$TMP_DIR/../session_stale.log"
}

@test "temporaires: aucun reste d'un run précédent → rien n'est supprimé ni loggé" {
    run bash -c '
        export TMP_DIR="$2" LOG_SESSION="$2/../session_none.log" EXECUTION_TIMESTAMP=solo
        source "$1/lib/ui.sh"; source "$1/lib/utils.sh"; source "$1/lib/conversion_prep.sh"
        source "$1/lib/lock.sh"
        cur=$(_get_temp_filename "/s/film.mkv" ".in"); echo x > "$cur"
        _cleanup_stale_run_temp_files
        ls -A "$TMP_DIR" | wc -l
    ' _ "$PROJECT_ROOT" "$TMP_DIR"
    [ "$status" -eq 0 ]
    [ "$output" -eq 2 ]
    [ ! -e "$TMP_DIR/../session_none.log" ]
}

@test "check_lock: verrou obtenu → les restes d'un run coupé sont supprimés" {
    run bash -c '
        export TMP_DIR="$2" EXECUTION_TIMESTAMP=new
        source "$1/lib/ui.sh"; source "$1/lib/utils.sh"; source "$1/lib/conversion_prep.sh"
        source "$1/lib/lock.sh"
        LOCKFILE="$2/../test.lock"
        echo "$TMP_DIR/tmp_reste.in" > "$TMP_DIR/.run_tmp_old_999999"
        echo x > "$TMP_DIR/tmp_reste.in"
        check_lock >/dev/null 2>&1
        ls -A "$TMP_DIR" | wc -l
    ' _ "$PROJECT_ROOT" "$TMP_DIR"
    [ "$status" -eq 0 ]
    [ "$output" -eq 0 ]
}

@test "check_lock: instance déjà en cours → rien n'est supprimé" {
    sleep 30 & local alive=$!
    echo "$alive" > "$TEST_TEMP_DIR/busy.lock"
    echo "$TMP_DIR/tmp_reste.in" > "$TMP_DIR/.run_tmp_old_999999"
    echo x > "$TMP_DIR/tmp_reste.in"
    run bash -c '
        export TMP_DIR="$2" EXECUTION_TIMESTAMP=new
        source "$1/lib/ui.sh"; source "$1/lib/utils.sh"; source "$1/lib/conversion_prep.sh"
        source "$1/lib/lock.sh"
        LOCKFILE="$3"
        check_lock
    ' _ "$PROJECT_ROOT" "$TMP_DIR" "$TEST_TEMP_DIR/busy.lock"
    kill "$alive" 2>/dev/null || true
    [ "$status" -eq 1 ]
    [ -f "$TMP_DIR/tmp_reste.in" ]
    [ -f "$TMP_DIR/.run_tmp_old_999999" ]
}

@test "temporaires: le registre d'un run encore vivant (autre verrou) n'est pas touché" {
    run bash -c '
        export TMP_DIR="$2" EXECUTION_TIMESTAMP=me
        source "$1/lib/ui.sh"; source "$1/lib/utils.sh"; source "$1/lib/conversion_prep.sh"
        source "$1/lib/lock.sh"
        sleep 30 & alive=$!
        echo "$TMP_DIR/tmp_vivant.in" > "$TMP_DIR/.run_tmp_other_${alive}"
        echo x > "$TMP_DIR/tmp_vivant.in"
        _cleanup_stale_run_temp_files
        kill "$alive" 2>/dev/null
        ls -A "$TMP_DIR" | sort | tr "\n" " "
    ' _ "$PROJECT_ROOT" "$TMP_DIR"
    [ "$status" -eq 0 ]
    [[ "$output" == *".run_tmp_other_"* ]]
    [[ "$output" == *"tmp_vivant.in"* ]]
}

@test "temporaires: un reste impossible à supprimer garde son registre et n'est pas compté" {
    run bash -c '
        export TMP_DIR="$2" LOG_SESSION="$2/../session_locked.log" EXECUTION_TIMESTAMP=now
        source "$1/lib/ui.sh"; source "$1/lib/utils.sh"; source "$1/lib/conversion_prep.sh"
        source "$1/lib/lock.sh"
        echo "$TMP_DIR/tmp_bloque.in" > "$TMP_DIR/.run_tmp_old_999999"
        echo x > "$TMP_DIR/tmp_bloque.in"
        rm() { [[ " $* " == *"tmp_bloque.in"* ]] && return 1; command rm "$@"; }
        _cleanup_stale_run_temp_files
        ls -A "$TMP_DIR" | sort | tr "\n" " "
    ' _ "$PROJECT_ROOT" "$TMP_DIR"
    [ "$status" -eq 0 ]
    [[ "$output" == *".run_tmp_old_999999"* ]]
    [[ "$output" == *"tmp_bloque.in"* ]]
    [ ! -e "$TMP_DIR/../session_locked.log" ]
}
