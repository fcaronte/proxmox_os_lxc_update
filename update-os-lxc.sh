#!/bin/bash

# ======================================================================
# SCRIPT: update-os-lxc.sh
# VERSIONE: 3.1.2 (APT staccato dalla sessione, LXC critici per ultimi,
#                  riavvio dei critici differito a fine processo,
#                  notifiche HA, modalità auto, controllo spazio,
#                  riavvio solo se serve, major upgrade anche su .sources,
#                  pulizia cache apt e di tutti gli snapshot automatici)
# ======================================================================

LOG_FILE="/root/script.tmp"
# Percorso reale di questo script (serve per rilanciarsi in background).
# Non usa più /tmp/script.sh: potrebbe contenere lo script scaricato da un altro lanciatore.
SCRIPT_FISICO="$(readlink -f "$0" 2>/dev/null)"

# --- CONFIGURAZIONE LXC CRITICI ---
# Un LXC è critico se: il suo ID è in CRITICAL_LXC_IDS, oppure il suo hostname
# contiene uno di questi nomi, oppure ha uno stack docker con questo nome.
CRITICAL_NAMES="tailscale termix wireguard nginx npmplus"
CRITICAL_LXC_IDS=""                  # es. "9007 9009"
SCAN_ROOTS="/root /opt/stacks"
APT_TIMEOUT=3600                     # secondi massimi di attesa per l'APT di un LXC
REBOOT_LOG="/root/reboot_critici.log"

# --- SPAZIO DISCO ---
DISK_WARN_PCT=85                     # LXC: sopra questa % -> avviso
DISK_CRIT_PCT=95                     # LXC: sopra questa % -> critico, aggiornamento saltato
DISK_MIN_FREE_MB=1024                # LXC: MB liberi minimi per un aggiornamento normale
MAJOR_MIN_FREE_MB=3072               # LXC: MB liberi minimi per un major upgrade
HOST_STORAGE_WARN_PCT=85             # Host: storage Proxmox e metadata thin pool sopra questa % -> avviso

# --- HOME ASSISTANT ---
HA_PUSH_MAX=350                      # caratteri massimi della notifica push sul telefono
HA_PERSISTENT=true                   # report completo nelle notifiche persistenti di HA
HA_CLICK_URL=""                      # opzionale: pagina HA aperta toccando la notifica

# --- RILEVAMENTO DIMENSIONI ADATTIVE ---
TERM_WIDTH=$(tput cols 2>/dev/null || echo 80)
TERM_HEIGHT=$(tput lines 2>/dev/null || echo 24)

IFACE_WIDTH=$(( TERM_WIDTH * 90 / 100 ))
[ $IFACE_WIDTH -gt 75 ] && IFACE_WIDTH=75
[ $IFACE_WIDTH -lt 45 ] && IFACE_WIDTH=45

IFACE_HEIGHT=$(( TERM_HEIGHT * 80 / 100 ))
[ $IFACE_HEIGHT -lt 16 ] && IFACE_HEIGHT=16

LIST_HEIGHT=$(( IFACE_HEIGHT - 8 ))

# --- COLORI ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# --- DEFAULT ---
SCRIPT_VERSION="3.1.2"
SNAP_PREFIX="DEB_UPGRADE_SNAP"
HOST_NAME=$(hostname -s)
HOST_IP=$(hostname -I | awk '{print $1}')

# Comando APT 100% non interattivo
UPDATE_CMD="export DEBIAN_FRONTEND=noninteractive; apt-get update -y && apt-get upgrade -y -o Dpkg::Options::='--force-confdef' -o Dpkg::Options::='--force-confold' && apt-get dist-upgrade -y -o Dpkg::Options::='--force-confdef' -o Dpkg::Options::='--force-confold' && apt-get autoremove --purge -y && apt-get clean"

# Variabili di stato
SKIP_SNAPSHOT=false
CLEAN_SNAPSHOT=false
SNAP_FALLBACK=false     # true = se lo snapshot non è supportato aggiorna senza
HA_MODE=false
CRIT_LIST=""            # ID degli LXC critici di questa esecuzione
REBOOT_QUEUE=""         # LXC critici da riavviare a fine processo
declare -a REPORT       # voci ✅ ❌ ⚠️ 🔵
declare -a NO_UPDATE    # LXC già aggiornate
declare -a SKIPPED      # LXC spente
declare -a HOST_ALERTS  # avvisi storage host
declare -A LXC_LABEL    # ID -> "LXC 101 (nome)"
declare -A DISK_ALERT   # ID -> avviso spazio

# --- FUNZIONE HELP ---
show_help() {
    echo -e "${CYAN}Utilizzo CLI:${NC} $0 <all|ID_LXC [ID_LXC...]> [nuovo_codename [vecchio_codename]] [opzioni]"
    echo -e "Opzioni:"
    echo -e "  --no-snap      Salta la creazione dello snapshot"
    echo -e "  --clean        Rimuovi lo snapshot se l'aggiornamento riesce"
    echo -e "  --auto         Come --clean; se lo snapshot non è supportato aggiorna senza"
    echo -e "  --ha           Notifiche Home Assistant (/root/ha_secret.conf)"
    echo -e "\nEsempio aggiornamento completo: $0 all --auto --ha"
    echo -e "Esempio Major con pulizia:      $0 100 trixie --clean"
    exit 0
}

# ======================================================================
# FUNZIONI
# ======================================================================

# Carica i segreti di Home Assistant
setup_ha() {
    [ "$HA_MODE" = true ] || return 0
    [ -f "/root/ha_secret.conf" ] && source /root/ha_secret.conf
    HA_BASE_URL="${HA_BASE_URL:-${HA_URL%%/api/*}}"
    if [ -z "$HA_URL" ] || [ -z "$HA_TOKEN" ]; then
        echo -e "${YELLOW}Attenzione: HA_URL/HA_TOKEN mancanti in /root/ha_secret.conf, notifiche disattivate.${NC}"
        HA_MODE=false
    fi
}

fmt_mb() {
    awk -v m="$1" 'BEGIN { if (m >= 1024) printf "%.1f GB", m/1024; else printf "%d MB", m }'
}

# Salva l'etichetta "LXC 101 (nome)"
imposta_label() {
    local ID=$1 NOME
    NOME=$(pct config "$ID" 2>/dev/null | awk '/^hostname:/ {print $2}')
    LXC_LABEL[$ID]="LXC $ID (${NOME:-senza-nome})"
}

# Ritorna 0 se l'LXC è critico (porta la VPN / il proxy da cui ti colleghi)
lxc_critico() {
    local ID=$1 N B P
    for N in $CRITICAL_LXC_IDS; do [ "$N" = "$ID" ] && return 0; done

    local HN
    HN=$(pct config "$ID" 2>/dev/null | awk '/^hostname:/ {print tolower($2)}')
    for N in $CRITICAL_NAMES; do [[ "$HN" == *"$N"* ]] && return 0; done

    # Controllo sugli stack docker (solo se l'LXC è acceso)
    [ "$(pct status "$ID" 2>/dev/null)" = "status: running" ] || return 1
    for P in $(pct exec "$ID" -- bash -c "find $SCAN_ROOTS -mindepth 1 -maxdepth 2 -type f -regex \".*\(docker-compose\|compose\).y\(a\)?ml\" -print0 2>/dev/null | xargs -0 -r -I {} dirname {} | sort -u" 2>/dev/null); do
        B="${P##*/}"; B="${B,,}"
        for N in $CRITICAL_NAMES; do [[ "$B" == *"$N"* ]] && return 0; done
    done
    return 1
}

# Controlla lo spazio su / dentro l'LXC. Aggiorna DISK_ALERT[ID].
# Ritorna 0=ok, 1=avviso, 2=critico (sotto i MB minimi richiesti o oltre DISK_CRIT_PCT)
controlla_spazio_lxc() {
    local ID=$1 MIN_FREE=${2:-$DISK_MIN_FREE_MB}
    local LABEL="${LXC_LABEL[$ID]:-LXC $ID}"
    local OUT PCT FREE

    unset 'DISK_ALERT[$ID]'
    OUT=$(pct exec "$ID" -- df -P / 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5, int($4/1024)}')
    read -r PCT FREE <<< "$OUT"
    [[ "$PCT" =~ ^[0-9]+$ && "$FREE" =~ ^[0-9]+$ ]] || return 0

    local MSG="/ al ${PCT}% ($(fmt_mb "$FREE") liberi)"
    if [ "$PCT" -ge "$DISK_CRIT_PCT" ] || [ "$FREE" -lt "$MIN_FREE" ]; then
        DISK_ALERT[$ID]="🔴 Spazio CRITICO $LABEL: $MSG"
        echo -e "${RED}-> Spazio critico: $MSG (minimo richiesto $(fmt_mb "$MIN_FREE"))${NC}"
        return 2
    elif [ "$PCT" -ge "$DISK_WARN_PCT" ]; then
        DISK_ALERT[$ID]="🟠 Spazio in esaurimento $LABEL: $MSG"
        echo -e "${YELLOW}-> Spazio in esaurimento: $MSG${NC}"
        return 1
    fi
    return 0
}

# Storage dell'host Proxmox e metadata dei thin pool LVM
controlla_storage_host() {
    local NAME TYPE STATUS TOTAL USED AVAIL PCT VG LV DATA META

    while read -r NAME TYPE STATUS TOTAL USED AVAIL PCT; do
        [ "$STATUS" != "active" ] && continue
        PCT=${PCT%\%}; PCT=${PCT%%.*}
        [[ "$PCT" =~ ^[0-9]+$ && "$AVAIL" =~ ^[0-9]+$ ]] || continue
        if [ "$PCT" -ge "$HOST_STORAGE_WARN_PCT" ]; then
            HOST_ALERTS+=("🔴 Storage host '$NAME' ($TYPE) al ${PCT}% ($(fmt_mb $((AVAIL / 1024))) liberi)")
        fi
    done < <(LC_ALL=C timeout 30 pvesm status 2>/dev/null | tail -n +2)

    if command -v lvs &>/dev/null; then
        while read -r VG LV DATA META; do
            META=${META%%.*}
            [[ "$META" =~ ^[0-9]+$ ]] || continue
            [ "$META" -ge "$HOST_STORAGE_WARN_PCT" ] && HOST_ALERTS+=("🔴 Thin pool $VG/$LV: metadata al ${META}%")
        done < <(LC_ALL=C lvs --noheadings -o vg_name,lv_name,data_percent,metadata_percent -S 'segtype=thin-pool' 2>/dev/null)
    fi

    local A
    for A in "${HOST_ALERTS[@]}"; do echo -e "${RED}$A${NC}"; done
}

# Crea lo snapshot. Stampa il nome su stdout.
# Ritorna 0=ok, 1=errore, 2=snapshot non supportato dalla LXC
crea_snapshot() {
    local ID=$1
    local NAME="${SNAP_PREFIX}_$(date +%Y%m%d_%H%M%S)"
    echo -e "${YELLOW}-> Creazione snapshot: $NAME...${NC}" >&2
    local OUT
    if OUT=$(pct snapshot "$ID" "$NAME" --description "Pre-upgrade Debian script" 2>&1); then
        echo "$NAME"; return 0
    fi
    echo -e "${YELLOW}   Proxmox: $(echo "$OUT" | grep -v '^[[:space:]]*$' | tail -n 3 | paste -sd ' ' -)${NC}" >&2
    if echo "$OUT" | grep -qi "snapshot feature is not available"; then
        echo -e "${YELLOW}   Snapshot non supportato su questa LXC.${NC}" >&2
        return 2
    fi
    return 1
}

# Major upgrade: cambia il codename nei repository Debian (sources.list e debian.sources).
# Stampa "MOD <file>" per i file modificati e "THIRD <file>" per i repository di terze parti
# rimasti sul vecchio codename. Ritorna 1 se non ha trovato il vecchio codename.
cambia_codename() {
    local ID=$1 OLD=$2 NEW=$3
    pct exec "$ID" -- bash -s "$OLD" "$NEW" <<'EOS'
OLD="$1"; NEW="$2"; CHANGED=0
for f in /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources; do
    [ -f "$f" ] || continue
    if grep -qw "$OLD" "$f"; then
        mkdir -p "/root/apt-backup-$OLD" && cp "$f" "/root/apt-backup-$OLD/"   # backup fuori da sources.list.d (apt li leggerebbe)
        sed -i "s/\b$OLD\b/$NEW/g" "$f"
        CHANGED=1
        echo "MOD $f"
    fi
done
for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    [ "$f" = "/etc/apt/sources.list.d/debian.sources" ] && continue
    grep -qw "$OLD" "$f" && echo "THIRD $f"
done
[ $CHANGED -eq 1 ]
EOS
}

# Elenco pacchetti installati con versione (per capire se è cambiato qualcosa)
elenco_pacchetti() {
    pct exec "$1" -- dpkg-query -W -f='${Package} ${Version}\n' 2>/dev/null | sort
}

# Esegue APT staccato dalla sessione: continua anche se SSH/VPN cadono.
# Ritorna il codice di uscita di APT (124 = timeout).
esegui_apt() {
    local ID=$1
    local HLOG="/root/os_update_${ID}.log"
    local HSCRIPT
    HSCRIPT=$(mktemp /tmp/os_update.XXXXXX)

    cat > "$HSCRIPT" <<EOF
#!/bin/bash
pct exec $ID -- bash -c "$UPDATE_CMD"
echo "__RC=\$?"
EOF

    : > "$HLOG"
    setsid nohup bash "$HSCRIPT" >"$HLOG" 2>&1 </dev/null &
    disown $! 2>/dev/null

    # Mostra l'output in diretta
    tail -n +1 -f "$HLOG" 2>/dev/null &
    local TAIL_PID=$!
    disown $TAIL_PID 2>/dev/null

    local WAITED=0 RC=""
    while [ $WAITED -lt $APT_TIMEOUT ]; do
        RC=$(grep -o '__RC=[0-9]*' "$HLOG" | tail -n 1 | cut -d= -f2)
        [ -n "$RC" ] && break
        sleep 3
        WAITED=$((WAITED + 3))
    done

    sleep 1
    kill $TAIL_PID 2>/dev/null
    rm -f "$HSCRIPT"

    [ -z "$RC" ] && RC=124
    return "$RC"
}

# Riavvia gli LXC critici in modo staccato, per ultimi
riavvia_critici() {
    [ -z "$REBOOT_QUEUE" ] && return 0

    echo -e "\n${CYAN}----------------------------------------------------------------${NC}"
    echo -e "${YELLOW}-> Riavvio differito degli LXC critici: ${REBOOT_QUEUE}${NC}"
    echo -e "${YELLOW}   La connessione potrebbe cadere: il riavvio prosegue comunque.${NC}"
    echo -e "${YELLOW}   Log: $REBOOT_LOG${NC}"

    local RS
    RS=$(mktemp /tmp/reboot_critici.XXXXXX)
    cat > "$RS" <<EOF
#!/bin/bash
sleep 3
for ID in $REBOOT_QUEUE; do
    echo "\$(date) - riavvio LXC \$ID"
    pct reboot \$ID
    sleep 10
done
echo __DONE__
EOF
    : > "$REBOOT_LOG"
    setsid nohup bash "$RS" >"$REBOOT_LOG" 2>&1 </dev/null &
    disown $! 2>/dev/null

    # Se la sessione resta viva, mostra l'esito
    local T
    for T in $(seq 1 30); do
        sleep 3
        if grep -q "__DONE__" "$REBOOT_LOG" 2>/dev/null; then
            echo -e "${GREEN}Riavvio degli LXC critici completato.${NC}"
            break
        fi
    done
    rm -f "$RS"
}

# --- FUNZIONE CORE DI AGGIORNAMENTO ---
update_lxc() {
    local LXC_ID=$1
    local NEW_CODENAME=$2
    local OLD_CODENAME=$3
    local CURRENT_SNAP=""
    local IS_CRIT=false
    [[ " $CRIT_LIST " == *" $LXC_ID "* ]] && IS_CRIT=true

    imposta_label "$LXC_ID"
    local LABEL="${LXC_LABEL[$LXC_ID]}"

    echo -e "\n${CYAN}----------------------------------------------------------------${NC}"
    if [ "$IS_CRIT" = true ]; then
        echo -e "${GREEN}### Elaborazione $LABEL (CRITICO: riavvio differito) ###${NC}"
    else
        echo -e "${GREEN}### Elaborazione $LABEL... ###${NC}"
    fi

    local STATUS
    STATUS=$(pct status $LXC_ID 2>/dev/null)
    if [[ $? -ne 0 || "$STATUS" != "status: running" ]]; then
        echo -e "${RED}SKIPPATO: LXC ${LXC_ID} non trovato o non attivo.${NC}"
        SKIPPED+=("${LABEL#LXC }")
        return
    fi

    # 0. Controllo spazio (il major upgrade richiede più spazio)
    local MIN_FREE=$DISK_MIN_FREE_MB
    [ -n "$NEW_CODENAME" ] && MIN_FREE=$MAJOR_MIN_FREE_MB
    controlla_spazio_lxc "$LXC_ID" "$MIN_FREE"
    if [ $? -eq 2 ]; then
        REPORT+=("❌ $LABEL: spazio disco insufficiente, aggiornamento saltato")
        return
    fi

    # 1. Gestione Snapshot
    if [ "$SKIP_SNAPSHOT" = false ]; then
        CURRENT_SNAP=$(crea_snapshot "$LXC_ID")
        local SNAP_RC=$?
        if [ $SNAP_RC -eq 2 ] && [ "$SNAP_FALLBACK" = true ]; then
            echo -e "${YELLOW}-> Proseguo senza snapshot (modalità auto).${NC}"
            REPORT+=("🔵 $LABEL: snapshot non supportato, aggiornamento eseguito senza snapshot")
            CURRENT_SNAP=""
        elif [ $SNAP_RC -eq 2 ]; then
            REPORT+=("❌ $LABEL: snapshot non supportato, non aggiornato (usa --auto o --no-snap)")
            return
        elif [ $SNAP_RC -ne 0 ]; then
            echo -e "${RED}ERRORE: Impossibile creare lo snapshot. Interruzione.${NC}"
            REPORT+=("❌ $LABEL: snapshot fallito (storage host pieno?), non aggiornato")
            return
        fi
    fi

    # 2. Gestione Major Upgrade
    local IS_MAJOR=false
    if [ -n "$NEW_CODENAME" ]; then
        # Versione di partenza: argomento CLI, altrimenti rilevata dal container
        if [ -z "$OLD_CODENAME" ]; then
            OLD_CODENAME=$(pct exec "$LXC_ID" -- bash -c '. /etc/os-release && echo "$VERSION_CODENAME"' 2>/dev/null)
        fi
        if [ -z "$OLD_CODENAME" ]; then
            REPORT+=("❌ $LABEL: impossibile rilevare la versione attuale, major upgrade non eseguito")
            return
        elif [ "$OLD_CODENAME" = "$NEW_CODENAME" ]; then
            echo -e "${YELLOW}-> Già su ${NEW_CODENAME}: eseguo solo l'aggiornamento normale.${NC}"
        else
            echo -e "${YELLOW}!!! MAJOR UPGRADE: ${OLD_CODENAME} -> ${NEW_CODENAME} !!!${NC}"
            local CC_OUT
            CC_OUT=$(cambia_codename "$LXC_ID" "$OLD_CODENAME" "$NEW_CODENAME")
            if [ $? -ne 0 ]; then
                echo -e "${RED}ERRORE: '${OLD_CODENAME}' non trovato nei repository Debian.${NC}"
                REPORT+=("❌ $LABEL: '${OLD_CODENAME}' non trovato in sources.list/debian.sources, major upgrade non eseguito")
                return
            fi
            IS_MAJOR=true
            echo "$CC_OUT" | awk '$1=="MOD" {print "   Modificato: " $2}'
            local THIRD
            THIRD=$(echo "$CC_OUT" | awk '$1=="THIRD" {sub(".*/", "", $2); print $2}' | paste -sd ", " -)
            if [ -n "$THIRD" ]; then
                echo -e "${YELLOW}   Repository di terze parti ancora su ${OLD_CODENAME}: ${THIRD}${NC}"
                REPORT+=("⚠️ $LABEL: repository di terze parti ancora su ${OLD_CODENAME} (${THIRD}), aggiornali a mano se necessario")
            fi
        fi
    fi

    # 3. Esecuzione Aggiornamento (APT staccato dalla sessione)
    local PKG_BEFORE PKG_AFTER
    PKG_BEFORE=$(elenco_pacchetti "$LXC_ID")

    echo -e "${YELLOW}-> Esecuzione comandi APT (log: /root/os_update_${LXC_ID}.log)...${NC}"
    esegui_apt "$LXC_ID"
    local RC=$?

    PKG_AFTER=$(elenco_pacchetti "$LXC_ID")
    # Pacchetti aggiornati, installati o rimossi
    local N_CHANGED
    N_CHANGED=$(comm -3 <(echo "$PKG_BEFORE") <(echo "$PKG_AFTER") | awk 'NF {print $1}' | sort -u | wc -l)

    if [[ $RC -eq 0 ]]; then
        echo -e "${GREEN}Aggiornamento completato con successo su ${LABEL} (${N_CHANGED} pacchetti modificati).${NC}"

        # Pulizia snapshot se richiesto: tutti i DEB_UPGRADE_SNAP della LXC,
        # compresi quelli rimasti da esecuzioni precedenti
        if [ "$CLEAN_SNAPSHOT" = true ]; then
            local S OLD_SNAPS
            OLD_SNAPS=$(pct listsnapshot $LXC_ID 2>/dev/null | awk '{print $2}' | grep "^${SNAP_PREFIX}_" || true)
            if [ -n "$OLD_SNAPS" ]; then
                echo -e "${YELLOW}-> Pulizia snapshot temporanei ($(echo "$OLD_SNAPS" | wc -l))...${NC}"
                for S in $OLD_SNAPS; do pct delsnapshot $LXC_ID "$S" &>/dev/null; done
            fi
        fi

        # Riavvio solo se serve
        local NEED_REBOOT=false
        [ "$IS_MAJOR" = true ] && NEED_REBOOT=true
        [ "${N_CHANGED:-0}" -gt 0 ] && NEED_REBOOT=true
        pct exec "$LXC_ID" -- test -f /var/run/reboot-required 2>/dev/null && NEED_REBOOT=true

        local WHAT="${N_CHANGED} pacchetti aggiornati"
        [ "$IS_MAJOR" = true ] && WHAT="passata a ${NEW_CODENAME}, ${N_CHANGED} pacchetti aggiornati"

        if [ "$NEED_REBOOT" = false ]; then
            echo -e "${GREEN}Nessun pacchetto da aggiornare: riavvio non necessario.${NC}"
            NO_UPDATE+=("${LABEL#LXC }")
        elif [ "$IS_CRIT" = true ]; then
            echo -e "${YELLOW}Riavvio di ${LABEL} rimandato a fine processo.${NC}"
            REBOOT_QUEUE+="$LXC_ID "
            REPORT+=("✅ $LABEL: $WHAT (riavvio differito)")
        else
            echo -e "${GREEN}Riavvio LXC in corso...${NC}"
            pct reboot $LXC_ID
            REPORT+=("✅ $LABEL: $WHAT, riavviata")
        fi
    else
        local MOTIVO="codice $RC"
        [ $RC -eq 124 ] && MOTIVO="timeout dopo ${APT_TIMEOUT}s"
        grep -qi "no space left on device" "/root/os_update_${LXC_ID}.log" 2>/dev/null && MOTIVO="spazio disco esaurito"
        echo -e "${RED}ERRORE nell'aggiornamento ($MOTIVO). Snapshot ${CURRENT_SNAP:-nessuno} conservato.${NC}"
        REPORT+=("❌ $LABEL: errore APT ($MOTIVO), snapshot ${CURRENT_SNAP:-nessuno} conservato, nessun riavvio")
    fi

    # Spazio dopo l'aggiornamento: l'avviso riflette lo stato finale
    controlla_spazio_lxc "$LXC_ID" "$DISK_MIN_FREE_MB" >/dev/null
}

# --- NOTIFICHE HOME ASSISTANT ---
ha_post() {
    curl -k -s -X POST -H "Authorization: $HA_TOKEN" -H "Content-Type: application/json" \
         -d "$2" "$1" > /dev/null
}

# Notifica push sul telefono (breve). Il tag fa sostituire la precedente dello stesso server.
invia_ha() {
    local PAYLOAD
    PAYLOAD=$(python3 -c '
import json, sys
title, msg, tag, url = sys.argv[1:5]
data = {"tag": tag}
if url:
    data["url"] = url
    data["clickAction"] = url
print(json.dumps({"title": title, "message": msg, "data": data}))
' "$1" "$2" "$3" "$HA_CLICK_URL")
    ha_post "$HA_URL" "$PAYLOAD"
}

# Report completo nelle notifiche persistenti di HA
invia_ha_persistente() {
    [ "$HA_PERSISTENT" = true ] && [ -n "$HA_BASE_URL" ] || return 0
    local PAYLOAD
    PAYLOAD=$(python3 -c '
import json, sys
title, msg, nid = sys.argv[1:4]
print(json.dumps({"title": title, "message": msg.replace("\n", "  \n"), "notification_id": nid}))
' "$1" "$2" "$3")
    ha_post "$HA_BASE_URL/api/services/persistent_notification/create" "$PAYLOAD"
}

# Riepilogo + righe (in ordine di priorità) finché stanno in HA_PUSH_MAX
componi_push() {
    local FOOTER=""
    [ "$HA_PERSISTENT" = true ] && FOOTER="Report completo nelle notifiche di HA."
    python3 -c '
import sys
summary, maxlen, footer = sys.argv[1], int(sys.argv[2]), sys.argv[3]
lines = [l for l in sys.stdin.read().splitlines() if l.strip()]
budget = maxlen - len(footer) - 30
out, used, shown = [summary], len(summary), 0
for l in lines:
    if used + 1 + len(l) > budget:
        break
    out.append(l); used += 1 + len(l); shown += 1
omitted = len(lines) - shown
if omitted:
    out.append(("... altre %d righe. %s" % (omitted, footer)).strip())
print("\n".join(out))
' "$1" "$HA_PUSH_MAX" "$FOOTER"
}

testo_avvisi_spazio() {
    local ID A
    for ID in $(printf '%s\n' "${!DISK_ALERT[@]}" | sort -n); do echo "${DISK_ALERT[$ID]}"; done
    for A in "${HOST_ALERTS[@]}"; do echo "$A"; done
}

# Report finale (console + Home Assistant)
report_finale() {
    local E N_OK=0 N_ERR=0 N_WARN=0 AVVISI FULL=""
    for E in "${REPORT[@]}"; do
        FULL+="$E"$'\n'
        [[ "$E" == "✅"* ]] && ((N_OK++))
        [[ "$E" == "❌"* ]] && ((N_ERR++))
        [[ "$E" == "⚠️"* ]] && ((N_WARN++))
    done
    local NO_UPD_TXT SKIP_TXT
    NO_UPD_TXT=$(printf '%s\n' "${NO_UPDATE[@]}" | grep -v '^$' | paste -sd ',' - | sed 's/,/, /g')
    SKIP_TXT=$(printf '%s\n' "${SKIPPED[@]}" | grep -v '^$' | paste -sd ',' - | sed 's/,/, /g')
    [ -n "$NO_UPD_TXT" ] && FULL+="🟡 Già aggiornate: $NO_UPD_TXT"$'\n'
    [ -n "$SKIP_TXT" ] && FULL+="⏸️ Spente (non aggiornate): $SKIP_TXT"$'\n'
    AVVISI=$(testo_avvisi_spazio)
    [ -n "$AVVISI" ] && FULL+="💾 Spazio disco:"$'\n'"$AVVISI"$'\n'
    [ -n "$REBOOT_QUEUE" ] && FULL+="🔁 Riavvio differito in corso: $REBOOT_QUEUE"$'\n'

    echo -e "\n${CYAN}--- REPORT FINALE ($HOST_NAME - $HOST_IP) ---${NC}"
    echo -e "${FULL:-Nessun LXC elaborato.}"

    [ "$HA_MODE" = true ] || return 0

    local TITLE="OS Update - $HOST_NAME"
    { [ "$N_ERR" -gt 0 ] || [ "$N_WARN" -gt 0 ] || [ -n "$AVVISI" ]; } && TITLE="⚠️ $TITLE"

    local SUMMARY="🖥️ $HOST_NAME: $N_OK aggiornate"
    [ "$N_ERR" -gt 0 ] && SUMMARY+=" | $N_ERR errori"
    [ "$N_WARN" -gt 0 ] && SUMMARY+=" | $N_WARN avvisi"
    [ -n "$AVVISI" ] && SUMMARY+=" | $(echo "$AVVISI" | grep -c .) avvisi spazio"

    local PUSH
    PUSH=$( {
        for E in "${REPORT[@]}"; do [[ "$E" == "❌"* || "$E" == "⚠️"* ]] && echo "$E"; done
        [ -n "$AVVISI" ] && echo "$AVVISI"
        for E in "${REPORT[@]}"; do [[ "$E" == "✅"* ]] && echo "$E"; done
        for E in "${REPORT[@]}"; do [[ "$E" == "🔵"* ]] && echo "$E"; done
        [ -n "$NO_UPD_TXT" ] && echo "🟡 Già aggiornate: $NO_UPD_TXT"
        [ -n "$SKIP_TXT" ] && echo "⏸️ Spente: $SKIP_TXT"
    } | componi_push "$SUMMARY" )

    invia_ha "$TITLE" "$PUSH" "os_update_${HOST_NAME}"
    invia_ha_persistente "$TITLE" "🖥️ Server: $HOST_NAME ($HOST_IP)"$'\n'"${FULL:-Nessun LXC elaborato.}" "os_update_${HOST_NAME}"
    echo "Notifica Home Assistant inviata."
}

# Ordina gli LXC (critici per ultimi), li aggiorna e riavvia i critici alla fine
processa_lista() {
    local CN=$1 OLD_CN=$2; shift 2
    local NORMAL="" CRIT="" ID

    setup_ha
    echo -e "${CYAN}Debian Update Manager v$SCRIPT_VERSION - Host: $HOST_NAME ($HOST_IP)${NC}"
    [ "$SNAP_FALLBACK" = true ] && [ "$SKIP_SNAPSHOT" = false ] && echo -e "${YELLOW}*** MODALITÀ AUTO: senza snapshot dove non supportato ***${NC}"
    [ "$HA_MODE" = true ] && echo -e "${YELLOW}*** NOTIFICHE HOME ASSISTANT ATTIVE ***${NC}"

    # Storage dell'host
    controlla_storage_host

    for ID in "$@"; do
        if lxc_critico "$ID"; then CRIT+="$ID "; else NORMAL+="$ID "; fi
    done
    CRIT_LIST="$CRIT"

    if [ -n "$CRIT" ]; then
        echo -e "${YELLOW}LXC critici (processati per ultimi, riavvio differito): $CRIT${NC}"
    fi

    for ID in $NORMAL $CRIT; do
        update_lxc "$ID" "$CN" "$OLD_CN"
    done

    # La notifica parte PRIMA del riavvio dei critici (VPN/proxy potrebbero cadere)
    report_finale

    riavvia_critici
}

# ======================================================================
# LOGICA INTERATTIVA (GUI)
# ======================================================================
if [ "$#" -eq 0 ]; then
    if ! command -v whiptail &> /dev/null; then echo "Errore: whiptail non trovato."; exit 1; fi

    # 1. Scelta Container
    LXC_RAW=$(pct list | awk 'NR>1 {print $1 " [" $3 "] off"}')
    LXC_MENU="BACKGROUND [Esegui_in_background] off ALL [Tutti] off $LXC_RAW"
    CHOICES=$(whiptail --title "Debian Update Manager v$SCRIPT_VERSION - $HOST_NAME" \
        --checklist "Seleziona LXC da aggiornare (Spazio per selezionare):" \
        $IFACE_HEIGHT $IFACE_WIDTH $LIST_HEIGHT \
        $LXC_MENU 3>&1 1>&2 2>&3)

    if [ $? -ne 0 ]; then echo -e "\n${YELLOW}Annullato.${NC}"; exit 0; fi
    [ -z "$CHOICES" ] && exit 0
    CHOICES=$(echo "$CHOICES" | tr -d '"')

    IS_PERSISTENT=false
    [[ " $CHOICES " == *" BACKGROUND "* ]] && { IS_PERSISTENT=true; CHOICES=$(echo "$CHOICES" | sed 's/BACKGROUND//g'); }

    [[ " $CHOICES " == *" ALL "* ]] && CHOICES="all"

    # 2. Scelta Opzioni
    SNAP_OPTS=$(whiptail --title "Opzioni" \
        --checklist "Opzioni di sicurezza e notifica:" \
        $IFACE_HEIGHT $IFACE_WIDTH 6 \
        "auto" "Snap + pulizia, senza snap se non supportato" OFF \
        "clean" "Rimuovi snapshot se OK" ON \
        "nosnap" "Salta creazione snapshot" OFF \
        "ha" "Notifiche Home Assistant" OFF 3>&1 1>&2 2>&3)

    if [ $? -ne 0 ]; then echo -e "\n${YELLOW}Annullato.${NC}"; exit 0; fi

    [[ "$SNAP_OPTS" == *"nosnap"* ]] && SKIP_SNAPSHOT=true
    [[ "$SNAP_OPTS" == *"clean"* ]] && CLEAN_SNAPSHOT=true
    [[ "$SNAP_OPTS" == *"auto"* ]] && { CLEAN_SNAPSHOT=true; SNAP_FALLBACK=true; }
    [[ "$SNAP_OPTS" == *"\"ha\""* || " $SNAP_OPTS " == *" ha "* ]] && HA_MODE=true

    # 3. Scelta Tipo Aggiornamento
    UP_TYPE=$(whiptail --title "Tipo di Aggiornamento" \
        --menu "Cosa vuoi fare?" \
        $IFACE_HEIGHT $IFACE_WIDTH 4 \
        "MINOR" "Patch e upgrade attuale" \
        "MAJOR" "Cambio versione (es. bookworm -> trixie)" 3>&1 1>&2 2>&3)

    if [ $? -ne 0 ]; then echo -e "\n${YELLOW}Annullato.${NC}"; exit 0; fi

    NEW_CN=""
    if [ "$UP_TYPE" == "MAJOR" ]; then
        NEW_CN=$(whiptail --inputbox "Codename NUOVO (es. trixie):" 10 $IFACE_WIDTH "" 3>&1 1>&2 2>&3)
        if [ $? -ne 0 ] || [ -z "$NEW_CN" ]; then echo -e "\n${YELLOW}Annullato.${NC}"; exit 0; fi
    fi

    # Flag per il rilancio CLI
    CLI_ARGS=""
    [ "$SKIP_SNAPSHOT" = true ] && CLI_ARGS="$CLI_ARGS --no-snap"
    [ "$CLEAN_SNAPSHOT" = true ] && CLI_ARGS="$CLI_ARGS --clean"
    [ "$SNAP_FALLBACK" = true ] && CLI_ARGS="$CLI_ARGS --auto"
    [ "$HA_MODE" = true ] && CLI_ARGS="$CLI_ARGS --ha"

    CODENAME_PARAM="${NEW_CN:-_minor_}"

    # BACKGROUND: una SOLA esecuzione con tutti gli ID, così l'ordine (critici per ultimi) è sempre rispettato
    if [ "$IS_PERSISTENT" = true ]; then
        if [ ! -f "$SCRIPT_FISICO" ]; then
            echo -e "${RED}Errore: BACKGROUND richiede lo script salvato come file (non lanciato con bash -c).${NC}"
            exit 1
        fi
        > "$LOG_FILE"
        echo -e "🚀 Aggiornamento OS LXC avviato in background alle $(date)\n" >> "$LOG_FILE"

        setsid bash -c '
            LOG="$1"; SCRIPT="$2"; shift 2
            bash "$SCRIPT" "$@" >> "$LOG" 2>&1
            echo -e "\n🏁 Tutti i task completati alle $(date)" >> "$LOG"
        ' _ "$LOG_FILE" "$SCRIPT_FISICO" $CHOICES $CODENAME_PARAM $CLI_ARGS </dev/null >/dev/null 2>&1 &
        disown

        echo -e "${GREEN}🚀 Processo inviato in background con successo!${NC}"
        echo -e "⚠️  Se la connessione Tailscale cade, l'aggiornamento CONTINUERÀ comunque."
        echo -e "--------------------------------------------------------"
        echo -e "📋 Apertura dei log... (Ctrl+C per uscire senza fermare i task)\n"
        sleep 1
        tail -f "$LOG_FILE"
        exit 0
    fi

    # Esecuzione in primo piano
    if [[ "$CHOICES" == "all" ]]; then
        LXC_LIST=$(pct list | awk 'NR>1 && $2=="running" {print $1}')
    else
        LXC_LIST="$CHOICES"
    fi
    processa_lista "$NEW_CN" "" $LXC_LIST
    exit 0
fi

# ======================================================================
# LOGICA CLI
# ======================================================================
TARGET_ALL=false
IDS_CLI=()
CN_CLI=""; OLD_CLI=""
for ARG in "$@"; do
    case "$ARG" in
        all)            TARGET_ALL=true ;;
        --no-snap)      SKIP_SNAPSHOT=true ;;
        --clean)        CLEAN_SNAPSHOT=true ;;
        --auto|auto)    CLEAN_SNAPSHOT=true; SNAP_FALLBACK=true ;;
        --ha|ha)        HA_MODE=true ;;
        -h|--help)      show_help ;;
        _minor_)        ;;
        --*)            echo -e "${YELLOW}Opzione sconosciuta ignorata: $ARG${NC}" ;;
        *)
            if [[ "$ARG" =~ ^[0-9]+$ ]]; then
                IDS_CLI+=("$ARG")
            elif [ -z "$CN_CLI" ]; then
                CN_CLI="$ARG"
            elif [ -z "$OLD_CLI" ]; then
                OLD_CLI="$ARG"
            fi
            ;;
    esac
done

if [ "$TARGET_ALL" = true ]; then
    LXC_LIST=$(pct list | awk 'NR>1 && $2=="running" {print $1}')
    processa_lista "$CN_CLI" "$OLD_CLI" $LXC_LIST
elif [ ${#IDS_CLI[@]} -gt 0 ]; then
    processa_lista "$CN_CLI" "$OLD_CLI" "${IDS_CLI[@]}"
else
    show_help
fi
