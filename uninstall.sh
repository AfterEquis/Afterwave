#!/usr/bin/env bash
# Desinstalador de Afterwave: detiene la combinación (descargando solo
# los módulos propios verificados y restaurando los defaults),
# deshabilita el servicio y elimina unit, configuración y registros.
# No borra los archivos de este repositorio.
#
# Uso: ./uninstall.sh [--yes]   (--yes no pide confirmación)

set -u

GREEN="\033[1;32m"
RED="\033[1;31m"
YELLOW="\033[1;33m"
RESET="\033[0m"

INSTALL_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="$HOME/.combined_headsets.conf"
MOD_FILE="$HOME/.combined_headsets.mods"
DEFAULTS_FILE="$HOME/.combined_headsets.defaults"
UNIT_FILE="$HOME/.config/systemd/user/combine-headsets.service"

ASSUME_YES=0
case "${1:-}" in
    --yes|-y) ASSUME_YES=1 ;;
    "") ;;
    *)
        echo "Uso: $0 [--yes]" >&2
        exit 1
        ;;
esac

echo -e "${RED}Desinstalando Afterwave...${RESET}"
echo "Se detendrá la combinación, se deshabilitará el servicio y se"
echo "eliminarán la configuración y los registros de $HOME."
echo "Los archivos del repositorio ($INSTALL_DIR) no se tocan."

if [ "$ASSUME_YES" -ne 1 ] && [ -t 0 ]; then
    printf '¿Continuar? [s/N] '
    read -r answer || answer=""
    case "$answer" in
        s|S|si|sí|y|Y) ;;
        *)
            echo "Cancelado; no se ha cambiado nada."
            exit 0
            ;;
    esac
fi

failures=0

# 1. Detener la combinación: descarga solo módulos propios verificados
#    y restaura los dispositivos por defecto. Se hace directamente
#    (no solo vía systemd) para limpiar también si el servicio no
#    estaba activo pero quedaban módulos/registros.
if [ -f "$MOD_FILE" ] || [ -f "$DEFAULTS_FILE" ]; then
    echo "Deteniendo la combinación y restaurando dispositivos por defecto..."
    if ! "$INSTALL_DIR/bin/combine-headsets.sh" stop; then
        echo -e "${YELLOW}Aviso: la parada terminó con errores (ver mensajes anteriores).${RESET}" >&2
        failures=$((failures + 1))
    fi
fi

# 2. Deshabilitar y detener el servicio (si existe).
if command -v systemctl >/dev/null 2>&1; then
    echo "Deshabilitando servicio de systemd..."
    if ! systemctl --user disable --now combine-headsets.service 2>/dev/null; then
        # Puede que nunca se instalara; solo es error si la unit existe.
        if [ -f "$UNIT_FILE" ]; then
            echo -e "${YELLOW}Aviso: no se pudo deshabilitar el servicio.${RESET}" >&2
            failures=$((failures + 1))
        fi
    fi
else
    echo -e "${YELLOW}Aviso: no hay systemctl; se omite la parte de systemd.${RESET}" >&2
fi

# 3. Eliminar la unit y recargar systemd.
rm -f "$UNIT_FILE"
if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload 2>/dev/null || {
        echo -e "${YELLOW}Aviso: systemctl --user daemon-reload falló.${RESET}" >&2
        failures=$((failures + 1))
    }
fi

# 4. Eliminar configuración y registros. Si la parada no pudo
#    descargar algún módulo propio, el registro se conserva para
#    poder reintentar: borrarlo dejaría módulos huérfanos sin rastro.
rm -f "$CONFIG_FILE"
if [ -f "$MOD_FILE" ]; then
    echo -e "${YELLOW}Se conserva $MOD_FILE: aún describe módulos propios sin descargar.${RESET}" >&2
    echo "Cuando el audio funcione, ejecuta: $INSTALL_DIR/bin/combine-headsets.sh stop" >&2
    failures=$((failures + 1))
fi
if [ -f "$DEFAULTS_FILE" ]; then
    echo -e "${YELLOW}Se conserva $DEFAULTS_FILE: los defaults no se pudieron restaurar del todo.${RESET}" >&2
    failures=$((failures + 1))
fi

if [ "$failures" -ne 0 ]; then
    echo -e "${RED}Desinstalación incompleta: revisa los avisos anteriores.${RESET}" >&2
    exit 1
fi
echo -e "${GREEN}✔ Afterwave desinstalado: servicio, configuración, registros y módulos propios eliminados.${RESET}"
echo "Los archivos del repositorio siguen en $INSTALL_DIR; bórralos tú si quieres."
