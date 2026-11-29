#!/usr/bin/env bash
set -euo pipefail

PURGE_SYSTEM=0

for arg in "${@:-}"; do
  case "$arg" in
    --purge-system)
      PURGE_SYSTEM=1
      ;;
    -h|--help)
      echo "Usage: uninstall.sh [--purge-system]"
      echo
      echo "Removes Verbatim/KDictate user files, services, autostart entries, and shortcuts."
      echo "--purge-system also removes the uinput udev/module files created by the installer."
      exit 0
      ;;
  esac
done

if [ "$(id -u)" -eq 0 ]; then
  echo 'Run the uninstaller as the desktop user who installed Verbatim. Leave sudo off the command.' >&2
  exit 1
fi

stage='starting removal'
failure_message=''
shortcut_note=''
system_note=''
step() {
  stage=$1
  printf '%s...\n' "${stage^}"
}
finish_uninstall() {
  local status=$?
  if (( status == 130 || status == 143 )); then
    printf '\nVerbatim removal was interrupted.\n' >&2
  elif (( status != 0 )); then
    printf '\n%s\n' "${failure_message:-Removal stopped while $stage.}" >&2
  fi
  exit "$status"
}
trap finish_uninstall EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

APP_DIRS=(
  "$HOME/.local/share/verbatim"
  "$HOME/.local/share/kdictate-cosmic"
)

BIN_FILES=(
  "$HOME/.local/bin/verbatim"
  "$HOME/.local/bin/kdictate"
  "$HOME/.local/bin/verbatim-wayvr"
  "$HOME/.local/bin/verbatim-session"
)

SERVICE_NAMES=(
  "verbatim.service"
  "kdictate.service"
)

SERVICE_FILES=(
  "$HOME/.config/systemd/user/verbatim.service"
  "$HOME/.config/systemd/user/kdictate.service"
)

AUTOSTART_FILES=(
  "$HOME/.config/autostart/verbatim.desktop"
  "$HOME/.config/autostart/kdictate-cosmic.desktop"
)

SYSTEM_FILES=(
  /etc/udev/rules.d/70-verbatim-input.rules
  /etc/udev/rules.d/80-verbatim-uinput.rules
  /etc/udev/rules.d/80-kdictate-uinput.rules
  /etc/modules-load.d/verbatim-uinput.conf
  /etc/modules-load.d/kdictate-uinput.conf
)

step 'stopping Verbatim'

for bin in "${BIN_FILES[@]}"; do
  if [ -x "$bin" ]; then
    "$bin" quit >/dev/null 2>&1 || true
  fi
done

if command -v systemctl >/dev/null 2>&1; then
  for svc in "${SERVICE_NAMES[@]}"; do
    systemctl --user disable --now "$svc" >/dev/null 2>&1 || true
  done
fi

pkill -f '/kdictate.py daemon' >/dev/null 2>&1 || true
pkill -f '/verbatim.py daemon' >/dev/null 2>&1 || true
pkill -f 'kdictate-cosmic/app/kdictate.py daemon' >/dev/null 2>&1 || true
pkill -f 'verbatim/app/kdictate.py daemon' >/dev/null 2>&1 || true

step 'removing desktop shortcuts and integrations'

for app in "${APP_DIRS[@]}"; do
  if [ -x "$app/venv/bin/python" ] && [ -f "$app/scripts/super_key_guard.py" ]; then
    if ! "$app/venv/bin/python" "$app/scripts/super_key_guard.py" --stop >/dev/null 2>&1; then
      failure_message='Your desktop could not restore its Super-key shortcut. The application files are still available. Run the uninstaller again from your desktop session.'
      exit 1
    fi
  fi
  if [ -x "$app/venv/bin/python" ] && [ -f "$app/scripts/register_desktop_shortcut.py" ]; then
    "$app/venv/bin/python" "$app/scripts/register_desktop_shortcut.py" --remove >/dev/null 2>&1 ||
      shortcut_note='Check your keyboard settings for a remaining Verbatim shortcut.'
  elif [ -x "$app/venv/bin/python" ] && [ -f "$app/scripts/register_cosmic_shortcut.py" ]; then
    "$app/venv/bin/python" "$app/scripts/register_cosmic_shortcut.py" --remove >/dev/null 2>&1 ||
      shortcut_note='Check your keyboard settings for a remaining Verbatim shortcut.'
  fi
done

WAYVR_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/wayvr"
WAYVR_WATCH="$WAYVR_CONFIG/theme/gui/watch.xml"
WAYVR_KEYBOARD="$WAYVR_CONFIG/theme/gui/keyboard.xml"
WAYVR_MIC_ICON="$WAYVR_CONFIG/theme/verbatim-mic.svg"
WAYVR_BACKUP="$WAYVR_CONFIG/verbatim-backups"

mkdir -p "$WAYVR_BACKUP" 2>/dev/null || true

wayvr_cleanup=0
python3 - "$WAYVR_WATCH" "$WAYVR_KEYBOARD" "$WAYVR_BACKUP" 2>/dev/null <<'PY' || wayvr_cleanup=$?
from pathlib import Path
import re
import shutil
import sys
import time

watch = Path(sys.argv[1])
keyboard = Path(sys.argv[2])
backup = Path(sys.argv[3])
stamp = time.strftime("%Y%m%d-%H%M%S")

default_watch_grid = '''          <!-- Four buttons -->
          <div flex_direction="column" gap="8">
            <div gap="8">
              <Button id="btn_keyboard" macro="button_style" _press="::OverlayToggle kbd" tooltip="EDIT_MODE.KEYBOARD" tooltip_side="left">
                <sprite src_builtin="watch/keyboard.svg" width="40" height="40" />
              </Button>
              <Button id="btn_edit_mode" macro="button_style" _press="::EditToggle" tooltip="WATCH.EDIT_MODE" tooltip_side="left">
                <sprite color="~color_text" width="40" height="40" src="watch/edit.svg" />
              </Button>
            </div>
            <div gap="8">
              <Button macro="button_style" _press="::PlayspaceRecenter" tooltip="WATCH.RECENTER" tooltip_side="left">
                <sprite width="40" height="40" color="~color_text" src="watch/recenter.svg" />
              </Button>
              <Button macro="button_style" _press="::PlayspaceFixFloor" tooltip="WATCH.FIX_FLOOR" tooltip_side="left">
                <sprite width="40" height="40" color="~color_text" src="watch/fix-floor.svg" />
              </Button>
            </div>
          </div>'''


def backup_file(path: Path, prefix: str) -> None:
    if not path.exists():
        return
    backup.mkdir(parents=True, exist_ok=True)
    shutil.copy2(path, backup / f"{prefix}.before-verbatim-remove.{stamp}")


def remove_verbatim_blocks(text: str) -> str:
    # Undo only Verbatim's include for dynamically generated Panel buttons.
    # Removing it restores WayVR's Whisper shortcut without replacing the file.
    text = re.sub(
        r'\n<!-- Verbatim Panel Visibility -->[\s\S]*?'
        r'<!-- /Verbatim Panel Visibility -->\n',
        "",
        text,
    )

    # New robust installer block.
    text = re.sub(
        r'\s*<!-- Verbatim Dictation: installed by Verbatim -->[\s\S]*?<!-- /Verbatim Dictation -->\s*',
        "\n",
        text,
        count=0,
    )

    # Older installer block: button followed by its separator.
    text = re.sub(
        r'\s*<Button\b[^>]*id="btn_verbatim_dictation"[\s\S]*?</Button>\s*<VerticalSeparator\s*/>\s*',
        "\n",
        text,
        count=0,
    )

    # Safety cleanup: button without separator.
    text = re.sub(
        r'\s*<Button\b[^>]*id="btn_verbatim_dictation"[\s\S]*?</Button>\s*',
        "\n",
        text,
        count=0,
    )

    # Collapse excessive blank lines created by removal, without reformatting the file.
    text = re.sub(r'\n{3,}', '\n\n', text)
    return text


if watch.exists():
    text = watch.read_text(encoding="utf-8")

    if "btn_verbatim_dictation" in text or "Verbatim Dictation" in text or "Verbatim Panel Visibility" in text:
        backup_file(watch, "watch.xml")

        # Restore the grid only while Verbatim's watch button is still present.
        if "btn_verbatim_dictation" in text:
            text = re.sub(
                r'''          <!-- Four buttons -->\s*
          <div flex_direction="column" gap="8">[\s\S]*?          </div>\s*
        </rectangle>''',
                default_watch_grid + "\n        </rectangle>",
                text,
                count=1,
            )

        # Also remove any future marker-style Verbatim block, if present.
        text = remove_verbatim_blocks(text)
        watch.write_text(text, encoding="utf-8")


if keyboard.exists():
    text = keyboard.read_text(encoding="utf-8")

    if "btn_verbatim_dictation" in text or "Verbatim Dictation" in text or "Verbatim Panel Visibility" in text:
        backup_file(keyboard, "keyboard.xml")

        # Keyboard integration should be removed in place. Do not replace the
        # whole keyboard XML, because users/WayVR may have customized it.
        text = remove_verbatim_blocks(text)

        keyboard.write_text(text, encoding="utf-8")
PY

rm -f "$WAYVR_MIC_ICON"
rm -f "$WAYVR_CONFIG/theme/verbatim-panel-whisper.xml"
rmdir "$WAYVR_CONFIG/theme" "$WAYVR_CONFIG/theme/gui" 2>/dev/null || true

step 'removing application files and startup entries'

for file in "${SERVICE_FILES[@]}"; do
  rm -f "$file"
done

for file in "${AUTOSTART_FILES[@]}"; do
  rm -f "$file"
done

if command -v systemctl >/dev/null 2>&1; then
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  systemctl --user reset-failed >/dev/null 2>&1 || true
fi

for bin in "${BIN_FILES[@]}"; do
  rm -f "$bin"
done

for app in "${APP_DIRS[@]}"; do
  rm -rf "$app"
done

rm -f "$HOME/scan-whisper-dictation.sh"

if [ "$PURGE_SYSTEM" -eq 1 ]; then
  step 'removing system input settings'
  if ! command -v sudo >/dev/null 2>&1; then
    system_note='Removing the system input settings requires sudo. Once it is available, run the uninstaller again with --purge-system.'
  else
    sudo rm -f "${SYSTEM_FILES[@]}"

    sudo udevadm control --reload-rules >/dev/null 2>&1 || true
    sudo udevadm trigger >/dev/null 2>&1 || true
  fi
else
  for file in "${SYSTEM_FILES[@]}"; do
    if [ -e "$file" ]; then
      system_note='To also remove the system input settings, run the uninstaller with --purge-system.'
      break
    fi
  done
fi

printf '\nVerbatim removed.\n'
if [ -n "$shortcut_note" ]; then printf '%s\n' "$shortcut_note"; fi
if (( wayvr_cleanup != 0 )) && { [ -f "$WAYVR_WATCH" ] || [ -f "$WAYVR_KEYBOARD" ]; }; then
  printf '%s\n' 'WayVR layout cleanup was incomplete. Check the permissions on your WayVR configuration and run the uninstaller again.'
fi
if [ -n "$system_note" ]; then printf '%s\n' "$system_note"; fi

