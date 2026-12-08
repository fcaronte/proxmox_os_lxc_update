# 🇮🇹 README.md (Italiano) - Versione 3.1.2

# 🚀 Proxmox LXC OS Update Script (Debian & Major Upgrade)

Questo script Bash avanzato semplifica la manutenzione dei container LXC su Proxmox VE. Grazie a un'interfaccia ibrida (GUI interattiva e CLI), gestisce aggiornamenti di sicurezza (**Minor**) e passaggi di versione (**Major Upgrade**) in modo sicuro, anche quando sei collegato tramite una VPN che gira dentro uno degli LXC da aggiornare (Tailscale, WireGuard, reverse proxy).

## ✨ Novità Versione 3.1.x
* **Notifiche Home Assistant (`--ha`):** a fine processo arriva sul telefono un riepilogo breve, con il nome del server nel titolo (`OS Update - pve2`), e il report completo viene salvato nelle notifiche persistenti di HA, senza limiti di lunghezza. La notifica parte **prima** del riavvio degli LXC critici, così non si perde se la VPN cade.
* **Modalità `--auto`:** snapshot e pulizia come `--clean`; se lo snapshot non è supportato dalla LXC (storage o mount point senza snapshot), l'aggiornamento viene eseguito comunque senza snapshot invece di saltare la LXC. Se lo snapshot fallisce per altri motivi (es. storage pieno), la LXC viene saltata.
* **Controllo spazio disco:** prima di APT servono almeno 1 GB liberi (3 GB per un Major Upgrade), altrimenti la LXC viene saltata. Lo spazio viene ricontrollato dopo l'aggiornamento e vengono controllati anche gli storage dell'host e i metadata dei thin pool LVM. Un errore APT per disco pieno viene riconosciuto e segnalato.
* **Riavvio solo se serve:** lo script confronta i pacchetti installati prima e dopo. Se non è cambiato niente (e non c'è `/var/run/reboot-required`) la LXC non viene riavviata. Il report indica quanti pacchetti sono stati aggiornati.
* **Major Upgrade anche sul formato `.sources`:** il codename viene cambiato sia in `/etc/apt/sources.list` sia in `/etc/apt/sources.list.d/debian.sources`, con copia di sicurezza in `/root/apt-backup-<vecchio_codename>/`. Se il vecchio codename non viene trovato, il Major Upgrade si ferma invece di eseguire un normale aggiornamento.
* **Repository di terze parti segnalati:** i repository in `sources.list.d` (es. Docker) non vengono modificati, ma se sono ancora sul vecchio codename il report lo segnala con ⚠️.
* **Pulizia completa:** dopo ogni aggiornamento riuscito viene eseguito `apt-get clean` (svuota la cache dei pacchetti). Con `--clean` o `--auto` vengono rimossi **tutti** gli snapshot `DEB_UPGRADE_SNAP_...` della LXC, anche quelli rimasti da esecuzioni precedenti.
* **Nome della LXC nei messaggi:** ogni voce indica ID e hostname, es. `LXC 101 (dns)`.
* **Correzione lanciatori (3.1.2):** la modalità `BACKGROUND` non usa più `/tmp/script.sh` per rilanciarsi, così non può eseguire per errore lo script scaricato da un altro lanciatore.

## ✨ Funzionalità dalla 3.0.x
* **APT staccato dalla sessione:** l'aggiornamento gira sull'host con `setsid nohup`. Se SSH o la VPN cadono, APT **non viene interrotto a metà** (evita pacchetti `dpkg` rotti). L'output resta visibile in diretta e salvato in `/root/os_update_<ID>.log`.
* **LXC critici per ultimi:** gli LXC che portano la tua connessione (Tailscale, Termix, WireGuard, reverse proxy) vengono aggiornati dopo tutti gli altri.
* **Riavvio differito dei critici:** gli LXC normali si riavviano subito dopo l'aggiornamento. I critici si riavviano **alla fine**, dopo il report, con uno script staccato che prosegue anche se la connessione cade.
* **Ordine garantito in ogni modalità:** anche in `BACKGROUND` viene lanciata una sola esecuzione con tutti gli ID, quindi l'ordine è sempre rispettato.
* **Più ID da CLI:** puoi indicare più container nello stesso comando (`105 107 109`).
* **Versione di partenza automatica:** nel Major Upgrade lo script legge il codename attuale dal container, se non lo indichi tu.

## 🛠️ Prerequisiti
* **Host:** Proxmox VE con utente `root`.
* **Container:** LXC basati su Debian (testato da Debian 12+).
* **Pacchetti:** `whiptail` per la GUI; `curl` e `python3` per le notifiche Home Assistant (tutti presenti di default su Proxmox VE).

## 📥 Installazione consigliata
Per la modalità `BACKGROUND` lo script deve esistere come file locale, perché si rilancia da solo in una sessione staccata. Salvalo così:

```bash
curl -fsSL https://raw.githubusercontent.com/fcaronte/proxmox_os_lxc_update/main/update-os-lxc.sh -o /root/update-os-lxc.sh
chmod +x /root/update-os-lxc.sh
```

Poi lancialo con `/root/update-os-lxc.sh`. Lanciandolo con `bash -c "$(curl ...)"` tutto funziona tranne `BACKGROUND`.

## 🚀 Utilizzo

### 🖥️ Modalità Interattiva (GUI)
Senza argomenti si apre un menu guidato:
```bash
/root/update-os-lxc.sh
```
1.  **Selezione LXC:** scegli i container da aggiornare. `ALL` li seleziona tutti quelli attivi, `BACKGROUND` esegue tutto in una sessione staccata.
2.  **Opzioni:** `auto` (snapshot + pulizia, senza snapshot dove non supportato), `clean` (pulizia snapshot, **attiva** di default), `nosnap` (nessuno snapshot), `ha` (notifiche Home Assistant).
3.  **Tipo Upgrade:** `MINOR` (solo patch) o `MAJOR` (cambio versione).

---

### ⌨️ Modalità Riga di Comando (CLI)

#### 1. Aggiornamento Minor (Patch di sicurezza)
Esegue `apt update`, `upgrade`, `dist-upgrade`, `autoremove` e `clean`.
* **Tutti i container attivi:** `... all`
* **Singolo ID:** `... 100`
* **Più ID:** `... 100 101 102`

#### 2. Aggiornamento Major (Cambio Versione)
Modifica `/etc/apt/sources.list` e `/etc/apt/sources.list.d/debian.sources`, poi aggiorna l'intero sistema.
* **Aggiorna il container 100 a *Trixie*:** `... 100 trixie`
* **Con versione di partenza specifica:** `... 100 trixie bookworm`

Se non indichi la versione di partenza, viene letta da `/etc/os-release` del container.

#### 3. Opzioni Speciali (Flag)
* `--auto`: snapshot + pulizia; se lo snapshot non è supportato aggiorna senza. **Consigliato.**
* `--clean`: rimuove gli snapshot automatici se l'aggiornamento riesce.
* `--no-snap`: salta la creazione dello snapshot (più veloce, meno sicuro).
* `--ha`: invia il report a Home Assistant.

---

## 🔑 Integrazione Home Assistant

Lo script usa lo stesso file di `update-lxc.sh`. Crea `/root/ha_secret.conf`:

```bash
HA_URL="https://tuo-ha.duckdns.org/api/services/notify/mobile_app_tuo_smartphone"
HA_TOKEN="Bearer TUO_TOKEN_LONG_LIVED"
```

* **Sul telefono** arriva un riepilogo breve: prima errori e avvisi, poi gli aggiornamenti, finché c'è posto. Ogni server sostituisce la propria notifica precedente.
* **Nelle notifiche persistenti di HA** (campanella nella barra laterale) c'è il report completo. Il token deve appartenere a un utente amministratore. L'indirizzo di HA viene ricavato da `HA_URL`; se serve puoi impostarlo con `HA_BASE_URL="https://tuo-ha.duckdns.org"`.

Esempio di notifica completa:

```text
⚠️ OS Update - pve2

🖥️ Server: pve2 (192.168.1.20)
🔵 LXC 103 (media): snapshot non supportato, aggiornamento eseguito senza snapshot
✅ LXC 103 (media): 12 pacchetti aggiornati, riavviata
✅ LXC 102 (tailscale): 4 pacchetti aggiornati (riavvio differito)
⚠️ LXC 105 (docker): repository di terze parti ancora su bookworm (docker.list), aggiornali a mano se necessario
🟡 Già aggiornate: 101 (dns), 104 (homarr)
⏸️ Spente (non aggiornate): 110 (test)
💾 Spazio disco:
🟠 Spazio in esaurimento LXC 103 (media): / al 88% (2.3 GB liberi)
🔁 Riavvio differito in corso: 102
```

---

## ⚙️ Configurazione

Tutte le impostazioni si trovano all'inizio dello script:

```bash
# LXC critici
CRITICAL_NAMES="tailscale termix wireguard nginx npmplus"
CRITICAL_LXC_IDS=""        # es. "9007 9009"
SCAN_ROOTS="/root /opt/stacks"
APT_TIMEOUT=3600           # attesa massima per l'APT di un LXC (secondi)

# Spazio disco
DISK_WARN_PCT=85           # avviso oltre questa % di utilizzo
DISK_CRIT_PCT=95           # oltre questa % l'aggiornamento viene saltato
DISK_MIN_FREE_MB=1024      # MB liberi minimi per un aggiornamento normale
MAJOR_MIN_FREE_MB=3072     # MB liberi minimi per un Major Upgrade
HOST_STORAGE_WARN_PCT=85   # avviso storage host e metadata thin pool

# Home Assistant
HA_PUSH_MAX=350            # caratteri massimi della notifica push
HA_PERSISTENT=true         # report completo nelle notifiche persistenti
HA_CLICK_URL=""            # pagina HA aperta toccando la notifica (es. "/lovelace/0")
```

## 🔒 LXC critici

Un LXC è considerato **critico** se almeno una di queste condizioni è vera:
* il suo ID è in `CRITICAL_LXC_IDS`;
* il suo hostname contiene uno dei nomi in `CRITICAL_NAMES`;
* ha uno stack Docker (cartella con `compose.yml` o `docker-compose.yml`) il cui nome contiene uno di quei nomi.

Il confronto è per sottostringa e non distingue maiuscole/minuscole. Evita nomi troppo generici, che catturerebbero anche LXC non critici.

**Come vengono trattati:**
1. Vengono aggiornati dopo tutti gli altri LXC.
2. Il loro riavvio non parte subito: viene messo in coda (solo se qualcosa è stato aggiornato).
3. A fine processo, dopo il report e la notifica HA, uno script staccato li riavvia uno alla volta (log in `/root/reboot_critici.log`).

> ⚠️ Se la sessione cade durante l'APT di un LXC critico, l'aggiornamento finisce comunque ma il riavvio non parte. In quel caso lancia `pct reboot <ID>` a mano.

---

## 💡 Esempi Pratici CLI

**Aggiorna tutti i container con snapshot dove possibile e notifica HA (consigliato):**
```bash
/root/update-os-lxc.sh all --auto --ha
```

**Aggiorna tutti i container (solo patch) con pulizia snapshot finale:**
```bash
/root/update-os-lxc.sh all --clean
```

**Passaggio Major da Bookworm a Trixie per il container 105:**
```bash
/root/update-os-lxc.sh 105 trixie bookworm --auto
```

**Più container, senza snapshot:**
```bash
/root/update-os-lxc.sh 105 107 109 --no-snap
```

## 📄 File di log
| File | Contenuto |
|---|---|
| `/root/os_update_<ID>.log` | Output di APT per ogni LXC |
| `/root/reboot_critici.log` | Esito del riavvio differito |
| `/root/script.tmp` | Log complessivo in modalità `BACKGROUND` |
| `/root/apt-backup-<codename>/` (dentro la LXC) | Copia dei file dei repository prima del Major Upgrade |

Per seguire un aggiornamento in background: `tail -f /root/script.tmp`.

## 🛡️ Nota di sicurezza
Di default lo script crea uno snapshot chiamato `DEB_UPGRADE_SNAP_...`. Se l'aggiornamento fallisce, lo snapshot viene **conservato** e il container **non viene riavviato**, così puoi ripristinarlo dalla UI di Proxmox. Con `--auto`, le LXC che non supportano gli snapshot vengono aggiornate senza rete di sicurezza: il report lo segnala con 🔵.

Gli snapshot di Proxmox non includono i mount point di tipo bind (es. cartelle in `/mnt` condivise dall'host): per quei dati serve un backup separato.

## ⚠️ Limiti noti
* Nel Major Upgrade vengono modificati solo i repository Debian (`sources.list` e `debian.sources`). I repository di terze parti vengono segnalati ma vanno aggiornati a mano.
* Il rilevamento dei critici è basato sui nomi: uno stack con un nome diverso (per esempio `vpn`) va aggiunto a `CRITICAL_NAMES`.

---

# 🇬🇧 README.md (English) - Version 3.1.2

# 🚀 Proxmox LXC OS Update Script (Debian & Major Upgrade)

An advanced Bash script that streamlines LXC container maintenance on Proxmox VE. With a hybrid interface (interactive GUI and CLI), it handles security patches (**Minor**) and distribution upgrades (**Major**) safely, even when you are connected through a VPN running inside one of the LXCs being updated (Tailscale, WireGuard, reverse proxy).

## ✨ New in Version 3.1.x
* **Home Assistant notifications (`--ha`):** at the end a short summary reaches your phone, with the server name in the title (`OS Update - pve2`), and the full report is saved in HA persistent notifications with no length limit. The notification is sent **before** critical LXCs reboot, so it isn't lost if the VPN drops.
* **`--auto` mode:** snapshot and cleanup like `--clean`; if the LXC doesn't support snapshots (storage or mount points without snapshot support), it is updated without one instead of being skipped. If the snapshot fails for any other reason (e.g., full storage), the LXC is skipped.
* **Disk space check:** APT needs at least 1 GB free (3 GB for a Major Upgrade), otherwise the LXC is skipped. Space is checked again after the update, and host storages and LVM thin pool metadata are checked too. APT failures caused by a full disk are detected and reported.
* **Reboot only when needed:** the script compares installed packages before and after. If nothing changed (and there is no `/var/run/reboot-required`), the LXC is not rebooted. The report shows how many packages were updated.
* **Major Upgrade on `.sources` too:** the codename is changed in both `/etc/apt/sources.list` and `/etc/apt/sources.list.d/debian.sources`, with a backup in `/root/apt-backup-<old_codename>/`. If the old codename isn't found, the Major Upgrade stops instead of running a normal update.
* **Third-party repositories flagged:** repositories in `sources.list.d` (e.g., Docker) are not changed, but if they still point to the old codename the report flags them with ⚠️.
* **Full cleanup:** after each successful update `apt-get clean` empties the package cache. With `--clean` or `--auto`, **all** `DEB_UPGRADE_SNAP_...` snapshots of the LXC are removed, including leftovers from previous runs.
* **LXC name in messages:** every entry shows ID and hostname, e.g., `LXC 101 (dns)`.
* **Launcher fix (3.1.2):** `BACKGROUND` mode no longer uses `/tmp/script.sh` to relaunch itself, so it can't accidentally run a script downloaded by another launcher.

## ✨ Features from 3.0.x
* **APT detached from your session:** the update runs on the host with `setsid nohup`. If SSH or the VPN drops, APT is **not interrupted midway** (no half-configured `dpkg`). Output is shown live and saved to `/root/os_update_<ID>.log`.
* **Critical LXCs last:** LXCs that carry your connection (Tailscale, Termix, WireGuard, reverse proxy) are updated after all the others.
* **Deferred reboot for critical LXCs:** normal LXCs reboot right after the update. Critical ones reboot **at the end**, after the report, through a detached script that keeps going even if your connection drops.
* **Order guaranteed in every mode:** even in `BACKGROUND`, a single run handles all IDs, so the order is always respected.
* **Multiple IDs on the CLI:** `105 107 109`.
* **Automatic starting version:** for a Major Upgrade the script reads the current codename from the container if you don't pass it.

## 🛠️ Requirements
* **Host:** Proxmox VE with the `root` user.
* **Containers:** Debian-based LXCs (tested from Debian 12+).
* **Packages:** `whiptail` for the GUI; `curl` and `python3` for Home Assistant notifications (all included in Proxmox VE).

## 📥 Recommended installation
`BACKGROUND` mode needs the script as a local file, because it relaunches itself in a detached session:

```bash
curl -fsSL https://raw.githubusercontent.com/fcaronte/proxmox_os_lxc_update/main/update-os-lxc.sh -o /root/update-os-lxc.sh
chmod +x /root/update-os-lxc.sh
```

Running it through `bash -c "$(curl ...)"` works for everything except `BACKGROUND`.

## 🚀 Usage

### 🖥️ Interactive Mode (GUI)
```bash
/root/update-os-lxc.sh
```
Pick the LXCs (`ALL` selects every running one, `BACKGROUND` runs everything in a detached session), choose the options (`auto`, `clean` (**on** by default), `nosnap`, `ha`), then `MINOR` or `MAJOR`.

### ⌨️ Command Line Mode (CLI)
* **Minor, all running containers:** `... all`
* **Minor, specific IDs:** `... 100 101 102`
* **Major to Trixie:** `... 100 trixie`
* **Major with explicit starting version:** `... 100 trixie bookworm`

Flags:
* `--auto`: snapshot + cleanup; updates without a snapshot where unsupported. **Recommended.**
* `--clean`: remove automatic snapshots if the update succeeds.
* `--no-snap`: skip snapshot creation.
* `--ha`: send the report to Home Assistant.

## 🔑 Home Assistant Integration

The script uses the same file as `update-lxc.sh`. Create `/root/ha_secret.conf`:

```bash
HA_URL="https://your-ha.duckdns.org/api/services/notify/mobile_app_your_phone"
HA_TOKEN="Bearer YOUR_LONG_LIVED_TOKEN"
```

* **On your phone** you get a short summary: errors and warnings first, then updates, as long as they fit. Each server replaces its own previous notification.
* **In HA persistent notifications** (bell icon in the sidebar) you get the full report. The token must belong to an administrator user. The HA address is derived from `HA_URL`; if needed, set `HA_BASE_URL="https://your-ha.duckdns.org"`.

See the Italian section above for a notification example (notification texts are in Italian).

## ⚙️ Configuration

All settings are at the top of the script:

```bash
# Critical LXCs
CRITICAL_NAMES="tailscale termix wireguard nginx npmplus"
CRITICAL_LXC_IDS=""        # e.g. "9007 9009"
SCAN_ROOTS="/root /opt/stacks"
APT_TIMEOUT=3600           # max wait for one LXC's APT run (seconds)

# Disk space
DISK_WARN_PCT=85           # warning above this usage %
DISK_CRIT_PCT=95           # above this % the update is skipped
DISK_MIN_FREE_MB=1024      # minimum free MB for a normal update
MAJOR_MIN_FREE_MB=3072     # minimum free MB for a Major Upgrade
HOST_STORAGE_WARN_PCT=85   # host storage and thin pool metadata warning

# Home Assistant
HA_PUSH_MAX=350            # max length of the push notification
HA_PERSISTENT=true         # full report in persistent notifications
HA_CLICK_URL=""            # HA page opened when tapping the notification
```

## 🔒 Critical LXCs

An LXC is **critical** if its ID is in `CRITICAL_LXC_IDS`, its hostname contains a name from `CRITICAL_NAMES`, or it has a Docker stack folder whose name contains one of those names.

Matching is a case-insensitive substring match, so avoid generic names.

Critical LXCs are updated last, their reboot is queued (only if something was updated), and after the final report and HA notification a detached script reboots them one by one (log in `/root/reboot_critici.log`).

> ⚠️ If your session drops during a critical LXC's APT run, the update still completes but the reboot does not start. Run `pct reboot <ID>` manually.

## 💡 Examples

```bash
/root/update-os-lxc.sh all --auto --ha
/root/update-os-lxc.sh all --clean
/root/update-os-lxc.sh 105 trixie bookworm --auto
/root/update-os-lxc.sh 105 107 109 --no-snap
```

## 📄 Log files
| File | Content |
|---|---|
| `/root/os_update_<ID>.log` | APT output for each LXC |
| `/root/reboot_critici.log` | Deferred reboot result |
| `/root/script.tmp` | Combined log in `BACKGROUND` mode |
| `/root/apt-backup-<codename>/` (inside the LXC) | Repository files backup before a Major Upgrade |

## 🛡️ Safety Note
By default the script creates a snapshot named `DEB_UPGRADE_SNAP_...`. If an update fails, the snapshot is **kept** and the container is **not rebooted**, so you can restore it from the Proxmox UI. With `--auto`, LXCs that don't support snapshots are updated without a safety net: the report flags them with 🔵.

Proxmox snapshots don't include bind mount points (e.g., host folders shared under `/mnt`): back that data up separately.

## ⚠️ Known limitations
* Major Upgrade only changes the Debian repositories (`sources.list` and `debian.sources`). Third-party repositories are flagged but must be updated manually.
* Critical detection is name-based: a stack with a different name (for example `vpn`) must be added to `CRITICAL_NAMES`.
