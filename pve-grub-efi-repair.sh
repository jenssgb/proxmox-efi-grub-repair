#!/usr/bin/env bash
set -euo pipefail

# Farben
if command -v tput >/dev/null 2>&1; then
  RED="$(tput setaf 1)"
  GREEN="$(tput setaf 2)"
  YELLOW="$(tput setaf 3)"
  BLUE="$(tput setaf 4)"
  CYAN="$(tput setaf 6)"
  BOLD="$(tput bold)"
  RESET="$(tput sgr0)"
else
  RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; BOLD=""; RESET=""
fi

log_step()  { echo; echo "${BOLD}${BLUE}==> $*${RESET}"; }
log_ok()    { echo "${GREEN}[OK]${RESET}   $*"; }
log_warn()  { echo "${YELLOW}[WARN]${RESET} $*"; }
log_err()   { echo "${RED}[ERR]${RESET}  $*"; }
log_info()  { echo "${CYAN}[INFO]${RESET} $*"; }

# Root-Check
if [[ $EUID -ne 0 ]]; then
  log_err "Dieses Skript muss als root laufen."
  exit 1
fi

log_step "Proxmox EFI/GRUB Reparatur – Auto-Detection mit Bestätigung"

# 1) Blockdevices anzeigen
log_step "Vorab-Übersicht der Blockdevices"
lsblk -f
echo

# 2) Root-Dateisystem ermitteln
ROOT_MNT="/mnt"
ROOTDEV=""
ROOT_TYPE=""

log_step "Versuche Root-Dateisystem zu erkennen (typische Proxmox-Layouts)"

# 2a) LVM (Standard: VG 'pve', LV 'root')
if command -v vgdisplay >/dev/null 2>&1; then
  if vgdisplay pve >/dev/null 2>&1; then
    if lvdisplay /dev/pve/root >/dev/null 2>&1; then
      ROOTDEV="/dev/pve/root"
      ROOT_TYPE="lvm"
      log_ok "LVM-Root gefunden: ${ROOTDEV} (VG pve, LV root)"
    fi
  fi
fi

# 2b) ZFS (typisch: rpool)
if [[ -z "${ROOTDEV}" ]]; then
  if command -v zpool >/dev/null 2>&1; then
    if zpool list rpool >/dev/null 2>&1; then
      ROOTDEV="rpool"
      ROOT_TYPE="zfs"
      log_ok "ZFS-Root-Pool gefunden: ${ROOTDEV}"
    fi
  fi
fi

# 2c) Fallback: ext4/xfs-Partition vorschlagen
if [[ -z "${ROOTDEV}" ]]; then
  log_step "Kein LVM 'pve/root' oder ZFS 'rpool' gefunden – suche große ext4/xfs Partitionen"
  CANDIDATES=$(lsblk -rno NAME,FSTYPE,SIZE,TYPE | awk '/ (ext4|xfs) / && $4=="part" {print $1":"$3}')
  if [[ -n "${CANDIDATES}" ]]; then
    log_info "Mögliche Root-Kandidaten:"
    i=1
    while IFS= read -r line; do
      dev="${line%%:*}"
      size="${line##*:}"
      echo "  [$i] /dev/${dev}  (Größe: ${size})"
      i=$((i+1))
    done <<< "${CANDIDATES}"
    echo
    read -rp "Bitte Nummer der Root-Partition auswählen (oder leer für Abbruch): " choice
    if [[ -z "${choice}" ]]; then
      log_err "Keine Auswahl getroffen. Abbruch."
      exit 1
    fi
    sel=$(echo "${CANDIDATES}" | sed -n "${choice}p" || true)
    if [[ -z "${sel}" ]]; then
      log_err "Ungültige Auswahl. Abbruch."
      exit 1
    fi
    ROOTDEV="/dev/${sel%%:*}"
    ROOT_TYPE="plain"
    log_ok "Verwende Root-Gerät: ${ROOTDEV}"
  else
    log_err "Keine passende Root-Partition automatisch gefunden."
    exit 1
  fi
fi

# 3) Root-Dateisystem mounten
log_step "Mounte Root-Dateisystem nach ${ROOT_MNT}"

mkdir -p "${ROOT_MNT}"

case "${ROOT_TYPE}" in
  lvm)
    log_info "Aktiviere VG pve..."
    vgchange -ay >/dev/null 2>&1 || true
    mount "${ROOTDEV}" "${ROOT_MNT}"
    ;;
  zfs)
    log_info "Importiere ZFS-Pool ${ROOTDEV} nach ${ROOT_MNT}..."
    zpool import -f -R "${ROOT_MNT}" "${ROOTDEV}"
    ;;
  plain)
    mount "${ROOTDEV}" "${ROOT_MNT}"
    ;;
  *)
    log_err "Unbekannter Root-Typ: ${ROOT_TYPE}"
    exit 1
    ;;
esac

log_ok "Root-Dateisystem gemountet:"
df -h "${ROOT_MNT}"

# 4) EFI-Partition erkennen
log_step "Suche EFI-Partition (vfat, ~100–500MB)"

EFI_CANDIDATES=$(lsblk -rno NAME,FSTYPE,SIZE,TYPE | awk '/ vfat / && $4=="part" {print $1":"$3}')

if [[ -z "${EFI_CANDIDATES}" ]]; then
  log_err "Keine vfat-Partition gefunden – EFI-Partition konnte nicht automatisch erkannt werden."
  exit 1
fi

log_info "Mögliche EFI-Partition(en):"
i=1
while IFS= read -r line; do
  dev="${line%%:*}"
  size="${line##*:}"
  echo "  [$i] /dev/${dev} (Größe: ${size})"
  i=$((i+1))
done <<< "${EFI_CANDIDATES}"

echo
read -rp "Bitte Nummer der EFI-Partition auswählen: " echoice
if [[ -z "${echoice}" ]]; then
  log_err "Keine EFI-Auswahl getroffen. Abbruch."
  exit 1
fi

esel=$(echo "${EFI_CANDIDATES}" | sed -n "${echoice}p" || true)
if [[ -z "${esel}" ]]; then
  log_err "Ungültige EFI-Auswahl. Abbruch."
  exit 1
fi

EFI_DEV="/dev/${esel%%:*}"
log_ok "Verwende EFI-Partition: ${EFI_DEV}"

# 5) EFI mounten
log_step "Mounte EFI-Partition nach ${ROOT_MNT}/boot/efi"

mkdir -p "${ROOT_MNT}/boot/efi"
mount "${EFI_DEV}" "${ROOT_MNT}/boot/efi"

log_ok "Inhalt von ${ROOT_MNT}/boot/efi:"
ls -R "${ROOT_MNT}/boot/efi" || log_warn "EFI-Partition scheint leer oder ungewöhnlich zu sein."

# 6) Chroot vorbereiten
log_step "Bereite chroot in das echte Proxmox-System vor"

mount --bind /dev  "${ROOT_MNT}/dev"
mount --bind /proc "${ROOT_MNT}/proc"
mount --bind /sys  "${ROOT_MNT}/sys"

log_ok "Starte chroot in ${ROOT_MNT}"

chroot "${ROOT_MNT}" /bin/bash -c '
set -e
if command -v tput >/dev/null 2>&1; then
  RED="$(tput setaf 1)"; GREEN="$(tput setaf 2)"; YELLOW="$(tput setaf 3)"; BLUE="$(tput setaf 4)"; CYAN="$(tput setaf 6)"; BOLD="$(tput bold)"; RESET="$(tput sgr0)";
else
  RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; BOLD=""; RESET="";
fi
echo
echo "${BOLD}${BLUE}==> [chroot] Repariere GRUB/EFI im echten System${RESET}"

echo "${CYAN}[chroot][INFO]${RESET} pveversion (falls vorhanden):"
if command -v pveversion >/dev/null 2>&1; then
  pveversion || true
else
  echo "  pveversion nicht gefunden (evtl. älterer oder minimaler Install)."
fi

echo "${CYAN}[chroot][INFO]${RESET} Installiere GRUB für UEFI nach /boot/efi ..."

if command -v grub-install >/dev/null 2>&1; then
  grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=proxmox --recheck
  echo "${GREEN}[chroot][OK]${RESET} grub-install erfolgreich."
else
  echo "${RED}[chroot][ERR]${RESET} grub-install ist nicht verfügbar!"
fi

if command -v update-grub >/dev/null 2>&1; then
  update-grub
  echo "${GREEN}[chroot][OK]${RESET} update-grub erfolgreich."
else
  echo "${YELLOW}[chroot][WARN]${RESET} update-grub nicht gefunden."
fi

if command -v efibootmgr >/dev/null 2>&1; then
  echo "${CYAN}[chroot][INFO]${RESET} EFI-Boot-Einträge:"
  efibootmgr -v || true
else
  echo "${YELLOW}[chroot][WARN]${RESET} efibootmgr ist nicht installiert."
fi

echo "${BOLD}${GREEN}==> [chroot] GRUB/EFI-Reparatur abgeschlossen – bitte neu booten.${RESET}"
'

log_step "Chroot beendet. Du kannst jetzt den Host neu starten."
log_info "Denk daran: USB-Stick beim nächsten Boot aus der Boot-Reihenfolge rausnehmen oder abziehen."

log_ok "Fertig. Wenn keine Fehler oben angezeigt wurden, sollte der Host jetzt wieder booten."
EOF
