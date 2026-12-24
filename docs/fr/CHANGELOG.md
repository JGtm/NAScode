# Changelog

## v3.0.3

- **Films MP4 avec sous-titres** : leurs sous-titres texte (`mov_text`) étaient copiés tels quels dans le MKV, qui ne les accepte pas. La conversion échouait en passe 2, après 13 à 18 minutes, à chaque lancement. Ils sont maintenant convertis en SRT, en HEVC comme en AV1 ; les autres sous-titres (PGS des Blu-ray, SRT, ASS) restent copiés. Une mise en forme propre au MP4 (position, couleurs) peut se perdre.
- **`--replace` : remplacement interrompu repris au lancement suivant** : un film était noté « converti » avant que l'original soit remplacé. Après une coupure pendant la copie vers le NAS, il sortait de la queue pour de bon, l'original restait en place et la copie convertie restait sur le disque local. Il n'est maintenant noté « converti » qu'une fois l'original remplacé. Au lancement suivant, la copie locale qui attend dans `Converted/` sert à terminer le remplacement, sans réencoder (ligne `REPLACE_RESUMED` dans le log de session). La reprise n'a lieu que si la source a toujours la taille qu'elle avait à la conversion (marqueur `.replace-pending` à côté de la copie) : une copie d'un ancien lancement sans `--replace`, ou une source changée entre-temps, n'écrase jamais un original. Un remplacement refusé (NAS injoignable, nom déjà pris) est retenté de la même façon.
- **`--replace` : sorties sans gain supprimées** : avec `--replace`, une sortie sans gain suffisant n'est plus rangée dans `Converted_Heavier/`, où elle occupait le disque local pour rien. Elle est supprimée (ligne `HEAVY_OUTPUT_DISCARDED`), l'original est conservé et le journal des tentatives évite de refaire l'essai. Sans `--replace`, rien ne change.
- **Espace disque vérifié selon la taille du film** : le contrôle exigeait 2 Go libres quelle que soit la taille du film, donc la copie d'un film de 20 Go démarrait avec 10 Go libres et remplissait le disque. Il faut maintenant 150 % de la taille du film (sa copie locale et sa sortie) plus la marge de 2 Go, sinon le film est ignoré pour ce lancement, avec un message, et sans prendre une place de `--limit`.
- ✅ **Reprise sans retraitement inutile** : nouveau journal `logs/Attempts.tsv`. Un film déjà converti sans gain suffisant n'est plus retraité au lancement suivant (même après réindexation) tant que la source et les paramètres n'ont pas changé ; changer de réglages ou baisser le seuil le relance, `--retry-heavier` le force. Amorcé une fois depuis `Converted_Heavier/` et les logs de session (sorties lourdes déjà supprimées), le dossier peut ensuite être vidé.
- **Débits relus correctement après conversion** : ffmpeg recopiait dans le fichier converti les statistiques de piste écrites par mkvmerge sur l'original (débit, octets). Un film converti annonçait donc son ancien débit (ex. audio à 384 kbps, réel 164) et était jugé « audio à optimiser ». Ces statistiques sont désormais retirées des pistes réencodées (les autres métadonnées sont conservées), et à la lecture un débit annoncé périmé est ignoré au profit d'une mesure sur 2 minutes du fichier.
- **Reprise : films déjà convertis écartés** : un film converti avec les mêmes paramètres sort de la queue, même si l'index date d'avant sa conversion (il était retraité pour rien, avec une copie lourde dans `Converted_Heavier/`). Un fichier remplacé par un autre (autre taille) est retenté. Le log de session note `FILTERED (Already converted)`.
- **Fichiers ignorés qui revenaient à chaque lancement** : un film écarté sans conversion (déjà optimisé, pas de piste vidéo) était réanalysé et recompté dans « Ignorés » à chaque relance. Il est maintenant noté dans `logs/Attempts.tsv` et sort de la queue tant que sa taille et les paramètres n'ont pas changé. Les films écartés par le journal sont notés `FILTERED (…)` dans le log de session et ne sont plus recomptés dans « Ignorés » : ce compteur ne montre que les décisions du run.
- **Fichiers introuvables qui revenaient à chaque lancement** : un index réutilisé citait encore les films supprimés ou renommés depuis, avec « Fichier introuvable, skip » à chaque relance. Ils sont retirés de l'index au lancement (ligne `FILTERED (File not found, removed from index)` dans le log de session). Si aucun fichier de l'index n'est trouvé (source injoignable), l'index est laissé intact.
- **Vieux en-tête vidéo H.265** : un MKV écrit par un ancien mkvmerge (vers 2015) porte un en-tête H.265 que ffmpeg 8 refuse de recopier (« Could not write header »). En copie vidéo, le film échouait à chaque lancement (ex. 2 Fast 2 Furious). La copie est maintenant relancée une fois avec un en-tête reconstruit depuis la vidéo, et le log de session note `HEVC_HEADER_FIX`. Les autres fichiers ne changent pas.
- **Restes après un redémarrage** : un PC qui redémarre en pleine conversion laissait dans le dossier temporaire la copie du film et ses fichiers de travail (3,3 Go le 05/12). Au lancement suivant, les restes des runs coupés net sont supprimés (ligne `CLEANUP_STALE_TEMP` dans le log de session). Un run encore actif n'est jamais touché.
- **Logs d'encodage qui s'accumulaient** : le log de la passe 1 (`*_err.log.pass1`) et celui d'une passe relancée sans GPU (`*.hwaccel`) restaient dans le dossier temporaire à chaque film. Ils sont supprimés avec le log principal.
- ✅ **Cumul après reprise** : le résumé final ajoute « Cumul depuis le … » (films convertis, tentés sans gain, erreurs non résolues, gain total), présenté comme le résumé du run, quand des runs précédents de la même campagne y contribuent. À la première utilisation, l'historique des runs précédents est repris des logs de session à ses dates d'origine, une fois par dossier source.
- ✅ **Garde-fou du décodage GPU** : si le décodage matériel (`-hwaccel cuda`) lâche en cours de passe (ex. « Failed to transfer data to output frame: -12 » quand un jeu prend la VRAM), la passe est refaite une fois en décodage logiciel au lieu de perdre le film. Les autres erreurs ne changent pas.
- ✅ **Détail ffmpeg d'un échec en pass 1** désormais recopié dans le log de session (il affichait « exists=NO »).
- ✅ **Compteur d'erreurs avec `--replace`** : une sortie gardée dans `Converted_Heavier/` était aussi journalisée en `ERROR REPLACE` et comptée dans les erreurs du résumé ; ce n'est plus une erreur.
- ✅ **`_Heavier` à plat sous Windows** : le chemin de sortie (`C:/…`) et `OUTPUT_DIR` (`/c/…`) n'avaient pas la même forme, donc les films de sous-dossiers atterrissaient à la racine de `Converted_Heavier/`. L'arborescence est maintenant conservée.
- ✅ **Films tronqués** : une copie NAS interrompue était ignorée, `ffmpeg` encodait le début du film et le run affichait un succès. La copie vers le stockage temporaire est désormais vérifiée (code de retour et taille), et chaque sortie est comparée à la source avant publication : une sortie incomplète est rejetée (`ERROR DURATION`).
- ✅ **Sorties tronquées existantes** : au lieu de bloquer le fichier indéfiniment, elles sont renommées en `.corrupt-*` et le film est reconverti.
- ✅ **Contrôle de durée fiable** : la comparaison porte sur la piste vidéo, plus sur le conteneur. Un sous-titre plus long que le film ne bloque plus `--replace`, et la tolérance passe de 1 % à 0,2 % (2 s minimum).
- ✅ **Échec « fps mismatch with 1st pass » sur les films avec jaquettes (Windows)** : le `ffprobe` natif termine ses lignes par `\r`, si bien que les jaquettes (`attached_pic`) n'étaient jamais reconnues. Elles étaient mappées comme pistes vidéo et encodées en x265, ce qui faisait échouer la 2e passe après une 1re passe complète. `ffprobe_safe` retire désormais les `\r`, ce qui fiabilise aussi la détection de langue des sous-titres et le choix de la piste pour le VMAF.
- ✅ **Indexation sans affichage** : l'exploration de la source (environ 1 min 30 pour 700 films sur NAS) se déroulait avant l'ouverture du bloc d'indexation, écran figé. Le bloc s'ouvre désormais tout de suite et compte les fichiers trouvés en direct (`stdbuf -o0` sur `find`), puis la même ligne passe à « Indexation X/Y ». Le cadre est aussi aligné quelle que soit la langue.
- ✅ **Ctrl+C sous Windows : ffmpeg orphelins** : le `ps` de MSYS n'a pas d'option `-o`, la liste des encodeurs à tuer restait donc vide. Or un `ffmpeg` natif a son propre groupe de processus et échappe aussi à l'arrêt de groupe : il continuait seul après Ctrl+C. Les descendants sont désormais relevés via `/proc/<pid>/stat` quand `ps -o` est indisponible.
- ✅ **Tests** : nouveau `test_regression_duration_integrity.bats`, un test du repli `/proc` dans `test_regression_ffmpeg_stdin_cleanup.bats`, deux tests CRLF dans `test_regression_coverage.bats` et trois tests d'affichage de l'exploration dans `test_regression_macos_portability.bats`.

## v3.0.2

- ✅ **Conversion figée / épisodes sautés en mode dossier (`-s`)** : `ffmpeg` héritait de la queue comme entrée et lisait les chemins comme des touches. Un « c » ouvrait son invite `Enter command:` : progression figée, `ffmpeg` qui ne se termine jamais (même encodage fini) et reste orphelin à 100 % CPU après Ctrl+C. Sur des fichiers courts, il avalait silencieusement des entrées de la queue (épisodes sautés, sans erreur). Corrigé : `convert_file` tourne avec stdin sur `/dev/null`, et chaque appel `ffmpeg` passe `-nostdin`.
- ✅ **Ctrl+C** : les encodeurs (`ffmpeg`, `ffprobe`, `SvtAv1EncApp`) qui survivent au SIGTERM de groupe reçoivent SIGKILL après ~2 s, dans le vrai groupe de processus même si nascode est lancé derrière un autre programme. Les fichiers temporaires d'un run interrompu (`.in`/`.out`, plusieurs Go) sont supprimés ; les dossiers `work_*` vides ne s'accumulent plus.
- ✅ **Tests** : nouveau `test_regression_ffmpeg_stdin_cleanup.bats` (héritage de stdin, contrat `-nostdin`, arrêt forcé, temporaires du run).

## v3.0.1

- ✅ **macOS — arrêt silencieux avec `-l N`** : sur une grosse queue, `printf | head` recevait SIGPIPE et `pipefail` tuait le script sans message (exit 141). Corrigé en mode normal et aléatoire (`-r`).
- ✅ **macOS — indexation rapide** : le `find` BSD n'a pas `-printf` ; le `find` GNU de Homebrew (`gfind`, `findutils`) est désormais utilisé s'il est présent, au lieu d'un `stat` par fichier. La source n'est plus explorée qu'une fois (comptage + indexation), soit deux fois moins de temps sur un partage NAS.
- ✅ **macOS sans GNU coreutils** : replis portables pour `stat -c` (index existant avec `-k`, progression de copie), `realpath -m` (dossier de sortie), `date -d` (heure de fin avec awk BSD), `\+` propre à GNU `sed` (normalisation des chemins, Discord) et une regex refusée par awk BSD (aperçu de queue Discord).
- ✅ **Tests** : nouveau `test_regression_macos_portability.bats` (SIGPIPE, détection `find`/`gfind`, repli `stat`, exploration unique, `stat` BSD). `run_tests.sh` lance les fichiers en parallèle (`-j N`, défaut = nb de cœurs, `-j 1` = séquentiel) : ~10 min → ~3 min.

## v3.0

- ✅ **Nouveau mode `gaming`** : variante adaptative calibrée pour le high-motion (replays, captures de jeux), cap à 29.97 fps par défaut.
- ✅ **Nouveau mode `adaptatif-vmaf` (AV1)** : CRF adapté par scène via VMAF (« auto-boost-lite », Bash pur), avec progression façon NAScode, notifications Discord et smart codec audio. Encodeur optionnel via pipe `SVT-AV1-Essential` (non combinable avec `adaptatif-vmaf` en V1).
- ✅ **Option `--replace`** : remplace la source par le fichier converti, uniquement après transfert vérifié, gain réel et durée identique ; jamais sur un extrait. Mentionnée au démarrage.
- ✅ **Option `--keep-metadata`** : conserve les métadonnées, les chapitres et la date de modification de la source.
- ✅ **Indexation accélérée** : taille obtenue directement via `find -printf` (plus de `stat` par fichier), compteur en mémoire et affichage de progression limité. Un dossier illisible (ex. `#recycle` du NAS) ne tue plus le run.
- ✅ **Cache des sondes `ffprobe`** : un fichier n'est sondé qu'une fois par run pour des options identiques (invalidé si le fichier change) ; les capacités `ffmpeg` sont aussi mises en cache.
- ✅ **Robustesse** : transfert atomique `.partial` vérifié avant publication, fenêtre TOCTOU du lock fermée (`flock`), `umask 0077` sur les temporaires, webhook Discord hors de l'argv `curl`, course `wait -n` corrigée.
- ✅ **Correctifs** : VMAF lit le vrai `pooled_metrics.vmaf.mean` ; `--limit-fps` cape réellement l'fps ; précédence CLI > preset de mode > env > `.env.local` ; décision audio smart qui re-sonde les canaux (cohérence skip/encode) ; crash des sous-titres PGS sur remux Blu-ray ; segfault x265 4.x `fastdecode` ; parsing SI/TI ; barre de progression (mintty, PGS, fuseau horaire système).
- ✅ **SVT-AV1** : optimisation perceptuelle du profil série, `film-grain` abaissé (8 → 6) sur le profil film, `enable-overlays` / `film-grain` désactivés en mode adaptatif, `SvtAv1EncApp` zombies tués sur SIGINT/SIGTERM.
- ✅ **UX** : l'analyse de complexité SI/TI affiche une barre de progression ; couleurs ANSI émises seulement vers un terminal (`NO_COLOR` respecté).
- ✅ **Outillage dev** : workflow GitHub Actions (lint + Bats), `run_tests.sh` strict (ne peut plus mentir), constantes centralisées (`lib/constants.sh`), export automatique des fonctions, documentation en anglais langue principale (français dans `docs/fr/`).

## v2.9

- ✅ **Internationalisation (i18n)** : système complet de traduction avec support français et anglais. Nouvelle option `--lang <fr|en>` pour choisir la langue de l'interface.
- ✅ **Module i18n** : nouveau module `lib/i18n.sh` avec fonction `msg()` utilisant l'indirection Bash pour les traductions dynamiques.
- ✅ **Fichiers de locale** : `locale/fr.sh` et `locale/en.sh` contenant ~305 messages traduits (CLI, erreurs, logs, notifications Discord).
- ✅ **Documentation traduite** : 10 fichiers de documentation disponibles en anglais dans `docs/en/` (ARCHITECTURE, CHANGELOG, CONFIG, USAGE, TROUBLESHOOTING, etc.).
- ✅ **README bilingue** : `README.md` complet + section i18n dans le README principal (`README.fr.md`).
- ✅ **Auto-chargement i18n** : `ui.sh` charge automatiquement `i18n.sh` si `msg()` n'est pas définie (compatibilité tests/subshells).
- ✅ **Tests i18n** : nouveau fichier `test_i18n.bats` (13 tests) validant le chargement des locales, le fallback, les placeholders et la cohérence des clés.
- ✅ **Tests audio_decision** : nouveau fichier `test_audio_decision.bats` (55 tests) couvrant la logique smart codec audio.
- ✅ **Tests video_params** : nouveau fichier `test_video_params.bats` (36 tests) couvrant pix_fmt, downscale, bitrate adaptatif.
- ✅ **Tests notify enrichis** : `test_notify.bats` étendu de 8 à 19 tests (notify_format.sh).
- ✅ **Mode --fast** : nouvelle option `run_tests.sh --fast` excluant les tests E2E lents (~11 min vs ~15 min).
- ✅ **Couverture tests** : passage de ~728 à ~830 tests, 3 modules critiques couverts (i18n, audio_decision, video_params).

## v2.8

- ✅ **Gestion HFR (High Frame Rate)** : nouvelles options `--limit-fps` / `--no-limit-fps` pour gérer les vidéos >30 fps. En mode série (défaut), les vidéos HFR sont limitées à 29.97 fps pour optimiser la taille. En mode film/adaptatif, le bitrate est ajusté proportionnellement au framerate.
- ✅ **Affichage option HFR** : l'option LIMIT_FPS apparaît dans les paramètres actifs (terminal) et dans la notification Discord `run_started`.
- ✅ **Skip VMAF intelligent** : le score VMAF est automatiquement ignoré lorsque le framerate est modifié (comparaison invalide).
- ✅ **Tests HFR** : 26 tests unitaires + 2 tests e2e pour la gestion HFR.
- ✅ **Constantes centralisées** : nouveau module `lib/constants.sh` regroupant les "magic numbers" (mode adaptatif, seuils audio, paramètres Discord, seuils HFR). Toutes les constantes sont overridables via variables d'environnement.
- ✅ **Robustesse documentation** : documentation systématique de `set -euo pipefail` dans les 38 modules `lib/`.
- ✅ **Tests renforcés** : nouveaux tests unitaires pour `VIDEO_EQUIV_QUALITY_CAP`, `_clamp_min`, `_clamp_max`, `_min3`.
- ✅ **Factorisation bitrate** : fonction `_translate_bitrate_by_efficiency()` centralisée dans `codec_profiles.sh` (audio + vidéo).
- ✅ **Test helpers** : refactoring de `test_helper.bash` (variables standardisées, skip intelligent, modularité).
- ✅ **Documentation** : CONFIG.md enrichi (section constantes), SMART_CODEC.md mis à jour (rangs audio, traduction bitrate).

## v2.7

- ✅ **Robustesse queue / FIFO** : évite les blocages quand aucun fichier n’est traitable (entrées vides, fichiers introuvables, queue invalide) + sortie explicite si la source est exclue.
- ✅ **Notifications Discord (optionnel)** : messages démarrage/pause(off-peak)/fin, payload plus robuste + mode debug opt-in, docs + tests dédiés.
- ✅ **Mode adaptatif fiabilisé** : les budgets calculés sont réellement appliqués à l'encodage (exports) + cap SVT-AV1 en CRF (`mbr=`) et logs debug SVT opt-in.
- ✅ **Vidéo “smart codec”** : seuil de skip codec-aware + politique “no downgrade” (source AV1 ré-encodée en AV1 si nécessaire) + cap “qualité équivalente” sur sources moins efficaces.
- ✅ **UX/CLI** : meilleure cohérence des messages (skip/erreurs early) et option `--quiet` documentée dans les guides.
- ✅ **Dev tooling** : `make lint` (ShellCheck) + nettoyage des warnings, améliore la maintenabilité.
- ✅ **Tests & docs** : ajouts/renforcements Bats (queue, conversion, notifs) + dépannage et guides alignés.

## v2.6

- ✅ **Audio lossless/premium** : option `--no-lossless` pour forcer la conversion des pistes DTS/DTS-HD, TrueHD, FLAC (désactive le passthrough “premium”)
- ✅ **Audio multicanal** : règles finalisées (downmix 7.1 → 5.1, EAC3 par défaut, Opus multicanal via `-a opus`, AAC multicanal uniquement avec `--force-audio`)
- ✅ **Refactor audio** : séparation claire entre décision (`lib/audio_decision.sh`) et paramètres FFmpeg/layout (`lib/audio_params.sh`)
- ✅ **Refactor “clean code light”** : simplification interne des grosses fonctions (audio/vidéo/VMAF/suffixe) et construction des commandes FFmpeg via tableaux d’arguments (pas de changement UX/CLI attendu)
- ✅ **Tests & docs** : nouveaux tests Bats multicanal + docs alignées (README + docs)

## v2.5

- ✅ **Mode adaptatif** : bitrate adaptatif basé sur une analyse de complexité
- ✅ **Filtre de taille** : option `--min-size` pour filtrer l'index/queue (utile en mode film)
- ✅ **Audio multicanal** : normalisation des layouts (stéréo / 5.1) + logique de préservation selon le mode
- ✅ **Windows / Git Bash** : normalisation chemins/CRLF et meilleure robustesse avec caractères spéciaux
- ✅ **VMAF & UX** : ajustements d'affichage + paramètre de subsampling, amélioration des messages et compteurs
- ✅ **Tests** : refactor et optimisations pour exécution plus rapide et plus robuste
- ✅ **Refactor audio** : extraction de la logique “smart codec” dans `lib/audio_decision.sh` (et `lib/audio_params.sh` recentré sur FFmpeg/layout)

## v2.4

- ✅ **Audio multi-codec** : option `-a/--audio` pour choisir AAC, AC3, Opus ou copy
- ✅ **Logique anti-upscaling** : ne convertit l'audio que si gain réel (>20%)
- ✅ Bitrates optimisés : AAC 160k, AC3 384k, Opus 128k
- ✅ Suffixe audio dans le nom de fichier (`_aac`, `_opus`, etc.)
- ✅ Refactoring audio : nouveau module `audio_params.sh` dédié (paramètres FFmpeg/layout)
- ✅ Aide colorée avec options mises en évidence
- ✅ Affichage codec vidéo dans les paramètres actifs

## v2.3

- ✅ **Support multi-codec vidéo** : option `-c/--codec` pour choisir HEVC ou AV1
- ✅ Nouveau module `codec_profiles.sh` pour configuration modulaire des encodeurs
- ✅ Support libsvtav1 et libaom-av1 pour AV1
- ✅ Suffixe dynamique par codec (`_x265_`, `_av1_`)
- ✅ Skip automatique adapté au codec cible
- ✅ Validation encodeur FFmpeg avant conversion

## v2.2

- ✅ Option `-f/--file` pour convertir un fichier unique (bypass index/queue)
- ✅ Affichage du gain de place total dans le résumé final (avant → après, économie en %)
- ✅ Amélioration fiabilité pipefail et nettoyage fichiers temporaires

## v2.1

- ✅ Mode film optimisé qualité (two-pass 2035 kbps, keyint=240)
- ✅ GOP différencié : 240 frames (film) vs 600 frames (série)
- ✅ Tune fastdecode optionnel (activé série, désactivé film)
- ✅ Tests refactorisés : comportement vs valeurs en dur
- ✅ Affichage tests condensé avec progression temps réel

## v2.0

- ✅ Nouveaux paramètres x265 optimisés pour le mode série
- ✅ Pass 1 rapide (`no-slow-firstpass`) pour gain de temps
- ✅ Préparation conversion audio Opus 128k (désactivé temporairement)
- ✅ Amélioration gestion VMAF (détection fichiers vides)
- ✅ Suffixe dynamique avec indicateur `_tuned`
