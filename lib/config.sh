#!/bin/bash
# shellcheck disable=SC2034
###########################################################
# CONFIGURATION GLOBALE
#
# NOTE: Ce module n'active pas `set -euo pipefail` car :
# 1. Le point d'entrée (nascode) l'active globalement
# 2. Les modules sont sourcés, pas exécutés directement
# 3. Certaines initialisations utilisent des valeurs par défaut
#    qui déclencheraient une erreur avec -u (ex: ${VAR:-default})
###########################################################

# ----- Horodatage et chemins de base -----
# Note: SCRIPT_DIR est défini dans le script principal avant le chargement des modules
EXECUTION_TIMESTAMP=$(date +'%Y%m%d_%H%M%S')
readonly EXECUTION_TIMESTAMP
# Chemins runtime. Surchargables pour isoler plusieurs instances/utilisateurs
# sur une machine partagée (ex. `export NASCODE_RUNTIME_DIR="$XDG_RUNTIME_DIR"`,
# ou NASCODE_LOCKFILE/NASCODE_STOP_FLAG pour un contrôle fin). Défaut historique
# inchangé : /tmp (mono-utilisateur).
readonly LOCKFILE="${NASCODE_LOCKFILE:-${NASCODE_RUNTIME_DIR:-/tmp}/conversion_video.lock}"
readonly STOP_FLAG="${NASCODE_STOP_FLAG:-${NASCODE_RUNTIME_DIR:-/tmp}/conversion_stop_flag}"
# SCRIPT_DIR est déjà défini par le script principal

# ----- Variables modifiables par arguments -----
DRYRUN=false
RANDOM_MODE=false
LIMIT_FILES=0
CUSTOM_QUEUE=""
SOURCE="../"
OUTPUT_DIR="$SCRIPT_DIR/Converted"
# Gestion des sorties "lourdes" : si le fichier converti est plus gros que l'original
# ou si le gain est inférieur à un seuil, la sortie est redirigée vers un dossier séparé.
HEAVY_OUTPUT_ENABLED=true
HEAVY_MIN_SAVINGS_PERCENT=10
HEAVY_OUTPUT_DIR_SUFFIX="_Heavier"
# Mode suffixe : ask (défaut, question interactive), on (-S), off (-x), custom:xxx (-S "xxx")
SUFFIX_MODE="ask"
REGENERATE_INDEX=false    # Régénérer l'index via -R/--regenerate-index
PARALLEL_JOBS=1
NO_PROGRESS=false
UI_QUIET=false
CONVERSION_MODE="serie"
VMAF_ENABLED=false  # Évaluation VMAF désactivée par défaut
SINGLE_FILE=""       # Chemin vers un fichier unique à convertir (bypass index/queue)

# Filtre de taille (construction de l'index/queue uniquement)
# 0 = pas de filtre
MIN_SIZE_BYTES=0

# ----- Codec audio -----
# Options : aac (défaut), copy, ac3, opus
# - aac  : AAC 160k, très compatible, bon compromis qualité/taille (défaut)
# - copy : garde l'audio original (pas de réencodage)
# - ac3  : Dolby Digital, compatible TV/receivers
# - opus : Meilleure compression, moins compatible
# Note : la conversion n'a lieu que si on y gagne (anti-upscaling intelligent)
AUDIO_CODEC="aac"
AUDIO_BITRATE_KBPS=0  # 0 = utiliser le défaut selon le codec

# Option --no-lossless : force la conversion des codecs lossless/premium (DTS/DTS-HD/TrueHD/FLAC)
# vers le codec cible (stéréo) ou EAC3 384k (multi-channel)
NO_LOSSLESS=false

# En mode "serie", forcer un rendu stéréo (downmix si source multicanal).
# Objectif : compatibilité maximale et taille maîtrisée.
AUDIO_FORCE_STEREO=false

# Traduction "qualité équivalente" de bitrate audio lors d'un transcodage.
# - Ne s'applique jamais si la décision audio est copy.
# - But : éviter de gonfler l'audio (option 1 : jamais au-dessus du bitrate source).
# Activé par mode dans set_conversion_mode_parameters (adaptatif ON par défaut).
AUDIO_TRANSLATE_EQUIV_QUALITY=false

# Override global (CLI) du mode "qualité équivalente".
# - "" : pas d'override, laisser les valeurs par mode.
# - true : activer (audio + cap vidéo)
# - false : désactiver (audio + cap vidéo)
# IMPORTANT : en mode adaptatif, l'override est ignoré (audio/vidéo restent activés).
EQUIV_QUALITY_OVERRIDE=""

# ----- Codec vidéo -----
# Codec cible pour l'encodage (hevc, av1)
# L'encodeur est choisi automatiquement selon le codec (modifiable dans codec_profiles.sh)
VIDEO_CODEC="hevc"
VIDEO_ENCODER=""     # Vide = auto-détection selon VIDEO_CODEC

# Cap "qualité équivalente" (vidéo) : évite d'augmenter artificiellement le budget bitrate
# au-delà de la source quand le codec source est moins efficace que le codec cible.
# NOTE : ce cap ne s'applique pas en mode adaptatif (bitrate calculé par fichier).
VIDEO_EQUIV_QUALITY_CAP=true

# Mode sample : encoder uniquement un segment de test (30s par défaut)
SAMPLE_MODE=false
SAMPLE_DURATION=30      # Durée du segment en secondes
SAMPLE_MARGIN_START=180 # Marge début (éviter intro/générique) en secondes
SAMPLE_MARGIN_END=900   # Marge fin (éviter générique de fin) en secondes = 15 minutes
SAMPLE_KEYFRAME_POS=""  # Position exacte du keyframe utilisé (décimal, pour VMAF)

# Mode single-pass CRF pour séries (plus rapide, taille variable)
# Activé par défaut pour le mode "serie", désactivé automatiquement pour "film"
SINGLE_PASS_MODE=true
CRF_VALUE=21  # Valeur CRF par défaut (0=lossless, 18=excellent, 23=défaut x265)

# Mode adaptatif : calcul de bitrate adaptatif par fichier selon complexité
# Activé automatiquement quand CONVERSION_MODE="adaptatif"
ADAPTIVE_COMPLEXITY_MODE=false

# Mode de tri pour la construction de la file d'attente (optionnel)
# Options disponibles pour `SORT_MODE` :
#   - size_desc  : Trier par taille décroissante (par défaut, privilégie gros fichiers)
#   - size_asc   : Trier par taille croissante
#   - name_asc   : Trier par nom de fichier (ordre alphabétique ascendant)
#   - name_desc  : Trier par nom de fichier (ordre alphabétique descendant)
SORT_MODE="size_desc"

# Conserver l'index existant sans demander confirmation
KEEP_INDEX=false

# Conserver les métadonnées du fichier source sur le fichier converti
# - Métadonnées ffmpeg (titres, tags, chapitres) via -map_metadata 0 -map_chapters 0
# - Date de modification (mtime) et d'accès (atime) via touch -r après le transfert
# Note : la date de création (btime/crtime) n'est pas modifiable via les outils
# userspace standards sur Linux, donc non préservée.
KEEP_METADATA=false

# Remplacer le fichier source par sa version convertie (--replace).
# Uniquement après transfert vérifié, gain réel et durée identique ;
# sinon l'original est conservé. Incompatible avec --vmaf et --sample.
REPLACE_ORIGINAL=false

# Retenter les films déjà convertis sans gain suffisant (--retry-heavier).
# Par défaut, le journal des tentatives (lib/attempts.sh) les écarte tant que
# la source et les paramètres n'ont pas changé.
RETRY_HEAVIER=false

# ----- Constantes de configuration -----
# Paramètre de nombre de fichiers à sélectionner aléatoirement par défaut
readonly RANDOM_MODE_DEFAULT_LIMIT=10

# Version FFMPEG minimale
readonly FFMPEG_MIN_VERSION=8 

# Suffixe pour les fichiers
readonly DRYRUN_SUFFIX="-dryrun-sample"
SUFFIX_STRING=""  # Suffixe par défaut (sera mis à jour par build_dynamic_suffix selon le codec)

# Exclusions par défaut
# "#recycle" / "@eaDir" : corbeille et miniatures Synology (exclues partout).
EXCLUDES=("./logs" "./*.sh" "./*.txt" "./Converted" "./samples" "./tests" "../ConversionPy" "#recycle" "@eaDir")

# ----- Paramètres système -----
readonly TMP_DIR="${NASCODE_TMP_DIR:-${NASCODE_RUNTIME_DIR:-/tmp}/video_convert}"
readonly MIN_TMP_FREE_MB=2048  # Marge d'espace libre requise en MB dans TMP_DIR
# Espace requis en plus de la marge, en % de la taille du film à traiter :
# sa copie locale (100) + sa sortie (estimée à la moitié).
TMP_FREE_SOURCE_PERCENT=150

# ----- Paramètres de conversion -----
# Le seuil de skip est maintenant dynamique : MAXRATE_KBPS * (1 + SKIP_TOLERANCE_PERCENT%)
# Il s'adapte automatiquement au mode (film/série) et au codec (HEVC/AV1)

# ----- Limitation de résolution (downscale automatique) -----
# Objectif : éviter de compresser du 1440p/2160p avec un bitrate prévu pour du 1080p.
# Règle : si la source dépasse 1080p, on redimensionne pour tenir dans 1920x1080
# en conservant le ratio d'aspect.
readonly DOWNSCALE_MAX_WIDTH=1920
readonly DOWNSCALE_MAX_HEIGHT=1080

# TOLÉRANCE DU BITRATE A SKIP (%)
readonly SKIP_TOLERANCE_PERCENT=10

# CORRECTION IONICE
IO_PRIORITY_CMD=""
if command -v ionice &> /dev/null; then 
    IO_PRIORITY_CMD="ionice -c2 -n4"
fi

# ----- Variables d'encodage (initialisées par set_conversion_mode_parameters) -----
ENCODER_PRESET=""
TARGET_BITRATE_KBPS=0
MAXRATE_KBPS=0
BUFSIZE_KBPS=0
TARGET_BITRATE_FFMPEG=""
MAXRATE_FFMPEG=""
BUFSIZE_FFMPEG=""
X265_VBV_PARAMS=""
HWACCEL=""

# ----- Adaptation du bitrate par résolution (par fichier) -----
# Objectif : garder une taille prévisible en two-pass en ajustant le budget quand la
# sortie est nettement plus petite qu'un 1080p (ex: 720p).
#
# Remarque : ces valeurs s'appliquent uniquement à l'encodage (FFmpeg/x265) et ne
# changent pas le mode global (film/serie) affiché dans le résumé.
readonly ADAPTIVE_BITRATE_BY_RESOLUTION=true

# Profil 720p (déclenché si la hauteur de sortie estimée <= 720 et > 480)
readonly ADAPTIVE_720P_MAX_HEIGHT=720

# Facteur appliqué aux bitrates base (TARGET/MAXRATE/BUFSIZE) quand profil 720p.
# Exemple : 70 => 2070k (1080p) devient ~1449k (720p)
readonly ADAPTIVE_720P_SCALE_PERCENT=70

# Profil 480p/SD (déclenché si la hauteur de sortie estimée <= 480)
# Pour les contenus SD, le bitrate est encore plus réduit car moins de pixels.
readonly ADAPTIVE_480P_MAX_HEIGHT=480

# Facteur appliqué aux bitrates base quand profil 480p.
# Exemple : 50 => 2070k (1080p) devient ~1035k (480p)
# Note : HEVC est très efficace en SD, 50% suffit largement pour une qualité équivalente.
readonly ADAPTIVE_480P_SCALE_PERCENT=50

# ----- Paramètres audio par codec -----
# Bitrates cibles (kbps) pour chaque codec audio
# Ces valeurs sont utilisées si AUDIO_BITRATE_KBPS=0 (auto)
# Hiérarchie qualité/efficacité (du meilleur au moins bon) :
#   Opus > AAC > E-AC3 > AC3 > FLAC (lossless, cas spécial)
readonly AUDIO_BITRATE_OPUS_DEFAULT=128     # Opus : 128k stéréo (plus efficace)
readonly AUDIO_BITRATE_AAC_DEFAULT=160      # AAC : 160k stéréo (polyvalent)
readonly AUDIO_BITRATE_EAC3_DEFAULT=384     # E-AC3 (DD+) : 384k pour séries HD/Atmos
readonly AUDIO_BITRATE_AC3_DEFAULT=640      # AC3 (Dolby) : 640k rétro-compatibilité
readonly AUDIO_BITRATE_FLAC_DEFAULT=0       # FLAC : variable (lossless, pas de limite)

# Bitrates multi-channel (5.1) - plafonds par codec
readonly AUDIO_BITRATE_OPUS_MULTICHANNEL=224    # Opus 5.1 : 224k (excellent)
readonly AUDIO_BITRATE_AAC_MULTICHANNEL=320     # AAC 5.1 : 320k (plafond)
readonly AUDIO_BITRATE_EAC3_MULTICHANNEL=384    # EAC3 5.1 : 384k (codec par défaut multichannel)

# Seuil anti-upscale : ne pas convertir si source < ce seuil (évite réencodage inutile)
readonly AUDIO_ANTI_UPSCALE_THRESHOLD_KBPS=256

# Seuil de conversion : ne convertir l'audio que si le bitrate source dépasse ce seuil
# Cela évite de "gonfler" un audio déjà compressé à bas débit
readonly AUDIO_CONVERSION_THRESHOLD_KBPS=160

# ----- Mode FORCE (bypasse la logique smart codec) -----
# Si activé, force la conversion vers le codec cible même si la source est "meilleure"
FORCE_AUDIO_CODEC=false   # --force-audio : force le codec audio cible
FORCE_VIDEO_CODEC=false   # --force-video : force le réencodage vidéo

###########################################################
# GESTION DES MODES DE CONVERSION
###########################################################

# Bitrates de RÉFÉRENCE (équivalent HEVC)
# Ces valeurs sont ajustées automatiquement selon l'efficacité du codec cible.
# Calcul : 1,1 Go/h en 1080p → 2503 kbps total → ~2400 kbps vidéo
#
# L'efficacité des codecs (définie dans codec_profiles.sh) :
#   H.264 = 100% (référence), HEVC = 70%, AV1 = 50%, VVC = 35%
# Formule : TARGET_KBPS = BASE_TARGET * (efficiency_codec / efficiency_hevc)
#         = BASE_TARGET * (efficiency_codec / 70)

# Paramètres x265 additionnels par mode (optimisations vitesse/qualité)
X265_EXTRA_PARAMS=""
# Pass 1 rapide (no-slow-firstpass) - désactivé par défaut pour qualité max
X265_PASS1_FAST=false

# Profil logique utilisé pour les paramètres encodeur (regroupe adaptatif -> film).
ENCODER_MODE_PROFILE="serie"

# Paramètres encodeur spécifiques au mode (calculés dans set_conversion_mode_parameters)
ENCODER_MODE_PARAMS=""

# Preset de BASE commun aux modes adaptatifs (adaptatif / gaming / adaptatif-vmaf),
# tous bâtis sur le profil SVT-AV1 "adaptatif" : CRF contraint single-pass, GOP
# court, pas de paramètres x265 spéciaux, traduction "qualité équivalente" active.
# Chaque mode applique ensuite ses DELTAS (bitrates de référence, complexity,
# auto-boost, BPP, limitation FPS). Centralise ce qui était copié-collé 3 fois.
_apply_adaptive_base_preset() {
    ENCODER_PRESET="medium"
    # Pas de paramètres x265 spéciaux (le profil "adaptatif" désactive les
    # options coûteuses type enable-overlays/film-grain qui crashent SVT-AV1).
    X265_EXTRA_PARAMS=""
    X265_PASS1_FAST=false
    # CRF contraint single-pass (avec limites VBV). CRF 21 = meilleure qualité
    # que le défaut x265 (23).
    SINGLE_PASS_MODE=true
    CRF_VALUE=21
    # GOP court pour un meilleur seeking.
    FILM_KEYINT=240
    FILM_TUNE_FASTDECODE=false
    ENCODER_MODE_PROFILE="adaptatif"
    AUDIO_FORCE_STEREO=false
    AUDIO_TRANSLATE_EQUIV_QUALITY=true
    VIDEO_EQUIV_QUALITY_CAP=true
}

set_conversion_mode_parameters() {
    # Bitrates de référence HEVC (seront ajustés selon le codec)
    local base_target_kbps base_maxrate_kbps base_bufsize_kbps
    
    case "$CONVERSION_MODE" in
        film)
            # Films : two-pass ABR, qualité maximale
            # Bitrates de référence (HEVC)
            base_target_kbps=2035
            base_maxrate_kbps=3200
            base_bufsize_kbps=4800
            ENCODER_PRESET="medium"
            # Films : pas de paramètres x265 spéciaux (défauts optimaux)
            X265_EXTRA_PARAMS=""
            # Pass 1 complète pour une analyse approfondie (qualité max)
            X265_PASS1_FAST=false
            # Films : forcer two-pass pour qualité maximale
            SINGLE_PASS_MODE=false
            # GOP court pour meilleur seeking (240 frames ~10s @ 24fps)
            FILM_KEYINT=240
            # Pas de tune fastdecode pour qualité max
            FILM_TUNE_FASTDECODE=false
            ENCODER_MODE_PROFILE="film"
            AUDIO_FORCE_STEREO=false
            AUDIO_TRANSLATE_EQUIV_QUALITY=false
            VIDEO_EQUIV_QUALITY_CAP=true
            # Films : pas de limitation FPS par défaut (qualité max)
            [[ -z "${LIMIT_FPS:-}" ]] && LIMIT_FPS=false
            ;;
        adaptatif)
            # Films adaptatifs : bitrate calculé par fichier selon complexité
            # (Constrained CRF + maxrate adaptatif, calculé dans lib/complexity.sh).
            # Valeurs de référence (seront surchargées par fichier).
            base_target_kbps=2500  # Estimation moyenne 1080p@24fps
            base_maxrate_kbps=3500
            base_bufsize_kbps=6250
            _apply_adaptive_base_preset
            # Delta : active le calcul adaptatif par complexité dans video_params.
            ADAPTIVE_COMPLEXITY_MODE=true
            # Pas de limitation FPS (bitrate ajusté automatiquement).
            [[ -z "${LIMIT_FPS:-}" ]] && LIMIT_FPS=false
            ;;
        gaming)
            # Variante de `adaptatif` calibrée pour du contenu high-motion :
            # replays OBS Studio, captures de jeux vidéo, screencasts.
            #
            # ===== Stratégie : cap 29.97 fps + BPP_BASE haut =====
            # Par défaut on cap le FPS de sortie à 29.97 (comme `serie`). Pour
            # des replays gaming, le 60fps natif est rarement essentiel à la
            # lecture (vs au gameplay), et passer à 30fps libère la moitié des
            # bits qui peuvent être réalloués à la qualité par frame.
            #
            # On combine cap 30fps + BPP_BASE=0.20 (vs 0.032 cinéma) pour donner
            # à AV1 suffisamment de bits par frame sur du contenu high-motion :
            #
            # Formule : R = W × H × FPS_OUT × BPP × C
            #   - 1080p30  → ~12 Mbit/s,  ~47 Mo / 30s
            #   - 1440p30  → ~22 Mbit/s,  ~83 Mo / 30s
            #   - 4K30     → ~50 Mbit/s,  ~187 Mo / 30s
            #   - 1080p60  → ~25 Mbit/s (si LIMIT_FPS désactivé)
            #
            # Qualité par frame ~414 kbit (vs 166 en mode adaptatif standard
            # 60fps + BPP 0.080) → ~2.5× plus de bits par frame.
            #
            # Override via env :
            #   `export ADAPTIVE_BPP_BASE_GAMING=0.25` plus de qualité (~58 Mo)
            #   `export ADAPTIVE_BPP_BASE_GAMING=0.16` plus de compression (~37 Mo)
            #   `export LIMIT_FPS=false` préserver le FPS natif (60+)
            #
            # Le garde-fou "max 75% du source" plafonne en bout de chaîne.
            base_target_kbps=12500  # Estimation 1080p30 high-motion qualité
            base_maxrate_kbps=17500
            base_bufsize_kbps=31250
            _apply_adaptive_base_preset
            # Delta : analyse complexity adaptative active.
            ADAPTIVE_COMPLEXITY_MODE=true
            # Delta clé : BPP haut pour ~2.5× plus de bits par frame qu'un encode
            # adaptatif standard. Combiné au cap 30fps → ~12 Mbit/s en 1080p30.
            export ADAPTIVE_BPP_BASE="${ADAPTIVE_BPP_BASE_GAMING:-0.20}"
            # Cap FPS de sortie à 29.97 (comme `serie`). Désactivable via
            # `export LIMIT_FPS=false` pour préserver le 60fps natif.
            [[ -z "${LIMIT_FPS:-}" ]] && LIMIT_FPS=true
            ;;
        adaptatif-vmaf)
            # Phase C de la roadmap AV1 (docs/AV1_OPTIMIZATION_PLAN.md §C) :
            # mode dérivé de `adaptatif` qui active le pipeline auto-boost-lite
            # (segmentation + VMAF par segment + ajustement CRF par segment).
            # Hérite des params perceptuels du profil `adaptatif` SVT-AV1.
            #
            # ATTENTION V1 : l'audio est muxé en COPY uniquement (pas de
            # réencodage Opus/AAC). Pour un transcodage audio "smart" type
            # NAScode standard, le branchement audio reste à enrichir.
            base_target_kbps=2500
            base_maxrate_kbps=3500
            base_bufsize_kbps=6250
            _apply_adaptive_base_preset
            # Delta : NE PAS activer ADAPTIVE_COMPLEXITY_MODE — auto-boost fait sa
            # propre analyse par segment via VMAF (évite la double analyse).
            ADAPTIVE_COMPLEXITY_MODE=false
            # Delta : route vers _execute_auto_boost_conversion.
            AUTO_BOOST_ENABLED=true
            [[ -z "${LIMIT_FPS:-}" ]] && LIMIT_FPS=false
            ;;
        serie)
            # Séries : bitrate optimisé pour ~1 Go/h (two-pass) ou CRF 21 (single-pass)
            # Bitrates de référence (HEVC)
            base_target_kbps=2070
            base_maxrate_kbps=2520
            base_bufsize_kbps=$(( (base_maxrate_kbps * 3) / 2 ))
            ENCODER_PRESET="medium"
            # Séries : optimisations vitesse/qualité adaptées au contenu série
            # - amp=0, rect=0 : désactive AMP/RECT (gain vitesse ~10%, perte qualité négligeable)
            # - sao=0 : désactive Sample Adaptive Offset (gain ~5%, perte minime sur séries)
            # - strong-intra-smoothing=0 : préserve les détails fins et edges nettes
            # - limit-refs=3 : limite les références motion (bon compromis)
            # - subme=2 : précision sub-pixel réduite (gain vitesse significatif)
            X265_EXTRA_PARAMS="amp=0:rect=0:sao=0:strong-intra-smoothing=0:limit-refs=3:subme=2"
            # Pass 1 rapide : analyse moins approfondie mais gain temps ~15%
            X265_PASS1_FAST=true
            # En mode single-pass, on utilise CRF au lieu du bitrate cible
            # CRF : 0=lossless, 18=quasi-transparent, 23=défaut x265, 28+=basse qualité
            if [[ "${SINGLE_PASS_MODE:-false}" == true ]]; then
                CRF_VALUE=21
            fi
            # GOP modéré : 360 frames ~15s @ 24fps. On a raccourci depuis 600 pour
            # limiter la dérive de qualité sur les longues scènes sombres / nocturnes
            # (plus de keyframes = moins d'erreur accumulée en P/B-frames). Coût taille
            # ~+3-8% en AV1, accepté car les séries restent largement sous le budget.
            FILM_KEYINT=360
            # NOTE: FILM_TUNE_FASTDECODE désactivé car -tune fastdecode active dhdr10-info
            # dans x265 4.x (Windows), ce qui provoque un segfault si aucun fichier de
            # tone-map n'est fourni (x265 bug : https://bitbucket.org/multicoreware/x265_git/issues).
            FILM_TUNE_FASTDECODE=false
            ENCODER_MODE_PROFILE="serie"
            AUDIO_FORCE_STEREO=true
            AUDIO_TRANSLATE_EQUIV_QUALITY=false
            VIDEO_EQUIV_QUALITY_CAP=true
            # Séries : limiter le FPS à 29.97 par défaut (optimisation taille)
            [[ -z "${LIMIT_FPS:-}" ]] && LIMIT_FPS=true
            ;;
        *)
            print_error "$(msg MSG_CFG_UNKNOWN_MODE "$CONVERSION_MODE")"
            echo "  $(msg MSG_CFG_AVAILABLE_MODES)"
            exit 1
            ;;
    esac

    # Two-pass (-2) est incompatible avec les modes adaptatifs : ils encodent en
    # CRF contraint single-pass avec un bitrate calculé par fichier/segment.
    # Si l'utilisateur a explicitement passé -2, on le SIGNALE au lieu de
    # l'ignorer en silence, et on conserve le single-pass imposé par le design.
    # (film/serie respectent -2 : leurs presets sont compatibles two-pass.)
    if [[ "${SINGLE_PASS_MODE_SET_BY_CLI:-}" == true ]] \
        && [[ "${ENCODER_MODE_PROFILE:-}" == "adaptatif" ]] \
        && [[ "${SINGLE_PASS_MODE:-}" == true ]]; then
        print_warning "$(msg MSG_CFG_TWOPASS_IGNORED_ADAPTIVE "$CONVERSION_MODE")"
    fi

    # Override CLI du mode "qualité équivalente" (audio + cap vidéo).
    #
    # EXCEPTION adaptatif : l'override est ignoré car ces modes calculent un
    # bitrate adaptatif PAR FICHIER/segment. La traduction "qualité équivalente"
    # est intrinsèque et n'a pas de sens à désactiver. On teste le PROFIL
    # encodeur (pas le nom de mode) pour couvrir adaptatif + gaming +
    # adaptatif-vmaf, tous bâtis sur le profil "adaptatif".
    if [[ "${ENCODER_MODE_PROFILE:-}" != "adaptatif" ]]; then
        if [[ "${EQUIV_QUALITY_OVERRIDE:-}" == true ]]; then
            AUDIO_TRANSLATE_EQUIV_QUALITY=true
            VIDEO_EQUIV_QUALITY_CAP=true
        elif [[ "${EQUIV_QUALITY_OVERRIDE:-}" == false ]]; then
            AUDIO_TRANSLATE_EQUIV_QUALITY=false
            VIDEO_EQUIV_QUALITY_CAP=false
        fi
    fi
    
    # Appliquer le facteur d'efficacité du codec cible
    # Les bitrates de référence sont pour HEVC (efficacité=70)
    # Formule : bitrate_codec = bitrate_hevc * (efficacité_codec / 70)
    local codec_efficiency
    codec_efficiency=$(get_codec_efficiency "${VIDEO_CODEC:-hevc}")
    
    # Calculer les bitrates ajustés
    # Exemples : HEVC → *70/70=*1, AV1 → *50/70≈*0.71, VVC → *35/70=*0.5
    TARGET_BITRATE_KBPS=$(( base_target_kbps * codec_efficiency / 70 ))
    MAXRATE_KBPS=$(( base_maxrate_kbps * codec_efficiency / 70 ))
    BUFSIZE_KBPS=$(( base_bufsize_kbps * codec_efficiency / 70 ))
    
    # Valeurs dérivées utilisées par ffmpeg/x265
    TARGET_BITRATE_FFMPEG="${TARGET_BITRATE_KBPS}k"
    MAXRATE_FFMPEG="${MAXRATE_KBPS}k"
    BUFSIZE_FFMPEG="${BUFSIZE_KBPS}k"
    X265_VBV_PARAMS="vbv-maxrate=${MAXRATE_KBPS}:vbv-bufsize=${BUFSIZE_KBPS}"
    
    # Initialiser l'encodeur selon le codec (si pas déjà spécifié)
    if [[ -z "$VIDEO_ENCODER" ]]; then
        VIDEO_ENCODER=$(get_codec_encoder "$VIDEO_CODEC")
    fi

    # Paramètres encodeur dépendants du mode (centralisés ici)
    if declare -f get_encoder_mode_params &>/dev/null; then
        ENCODER_MODE_PARAMS=$(get_encoder_mode_params "$VIDEO_ENCODER" "${ENCODER_MODE_PROFILE:-${CONVERSION_MODE:-serie}}")
    else
        ENCODER_MODE_PARAMS=""
    fi
    
    # Valider que le codec/encodeur est disponible dans FFmpeg
    if ! validate_codec_config; then
        print_error "$(msg MSG_CFG_ENCODER_INVALID "$VIDEO_ENCODER")"
        exit 1
    fi
    
    # Construire le suffixe dynamique basé sur les paramètres
    build_dynamic_suffix
}

###########################################################
# GÉNÉRATION DU SUFFIXE DYNAMIQUE
###########################################################

# Construit un suffixe de fichier (preview) selon les paramètres de conversion.
# IMPORTANT : le suffixe final est calculé par fichier dans lib/video_params.sh.
# SUFFIX_STRING sert ici surtout de "preview" et d'interrupteur (vide = suffixe désactivé).
#
# Format effectif (Option A): _<codec>_<height>p[_<AUDIO>][_sample]
# Exemple: _x265_1080p_AAC
build_dynamic_suffix() {
    # Ne pas écraser si l'utilisateur a forcé --no-suffix
    if [[ "$SUFFIX_MODE" == "off" ]]; then
        SUFFIX_STRING=""
        return
    fi
    
    # Suffixe basé sur le codec (x265, av1, etc.)
    local codec_suffix
    codec_suffix=$(get_codec_suffix "$VIDEO_CODEC")
    
    local suffix="_${codec_suffix}_1080p"
    
    # Indicateur du codec audio (si différent de copy)
    case "${AUDIO_CODEC:-copy}" in
        copy|unknown|"") : ;;
        *) suffix="${suffix}_${AUDIO_CODEC^^}" ;;
    esac
    
    # Indicateur mode sample (segment de test)
    if [[ "$SAMPLE_MODE" == true ]]; then
        suffix="${suffix}_sample"
    fi
    
    SUFFIX_STRING="$suffix"
}

# Regex pré-compilée des exclusions (construite au démarrage pour optimiser is_excluded)
_build_excludes_regex() {
    local regex=""
    local ex ex_norm escaped pat

    for ex in "${EXCLUDES[@]}"; do
        # Normalisation: slashes + suppression de ./ et du / final
        ex_norm="${ex//\\//}"
        ex_norm="${ex_norm#./}"
        ex_norm="${ex_norm%/}"
        [[ -z "$ex_norm" ]] && continue

        # Échapper les caractères spéciaux regex (en gardant * pour le glob)
        escaped=$(printf '%s' "$ex_norm" | sed 's/[][\/.^$+?(){}|]/\\&/g')
        # Conversion glob: * => .*
        escaped="${escaped//\*/.*}"

        # Si le pattern ressemble à un nom de dossier simple (sans / ni *)
        # on le fait matcher comme segment de chemin (ex: /tests/ partout).
        if [[ "$ex_norm" != *"/"* ]] && [[ "$ex_norm" != *"*"* ]]; then
            pat="(^|/)${escaped}(/|$)"
        else
            # Sinon on matche sur le chemin complet (substring)
            pat="$escaped"
        fi

        if [[ -n "$regex" ]]; then
            regex="${regex}|${pat}"
        else
            regex="$pat"
        fi
    done

    echo "$regex"
}
EXCLUDES_REGEX="$(_build_excludes_regex)"
