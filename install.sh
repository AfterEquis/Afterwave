#!/usr/bin/env bash
# Instalador de Afterwave: genera el servicio systemd de usuario.
# No toca el audio; solo deja el servicio listo. La combinación se
# activa al iniciar sesión únicamente si ya existe configuración
# (ConditionPathExists), así no falla en cada login sin configurar.

set -u

GREEN="\033[1;32m"
BLUE="\033[1;34m"
RED="\033[1;31m"
YELLOW="\033[1;33m"
RESET="\033[0m"

INSTALL_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="$HOME/.combined_headsets.conf"
UNIT_FILE="$HOME/.config/systemd/user/combine-headsets.service"

fail() {
    echo -e "${RED}Error: $*${RESET}" >&2
    exit 1
}

# --- Prerrequisitos -------------------------------------------------------
missing=0
for cmd in pactl python3 systemctl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo -e "${RED}Falta el comando '$cmd'.${RESET}" >&2
        missing=1
    fi
done
if [ "$missing" -ne 0 ]; then
    echo "Afterwave necesita pactl (compatibilidad PulseAudio de PipeWire:" >&2
    echo "pipewire-pulse / pulseaudio-utils según tu distribución), python3" >&2
    echo "y systemd de usuario. Instálalos y vuelve a ejecutar ./install.sh" >&2
    exit 1
fi

# El servidor de audio debe responder ahora o al iniciar sesión.
if ! pactl info >/dev/null 2>&1; then
    echo -e "${YELLOW}Aviso: 'pactl info' no responde; PipeWire/PulseAudio no parece estar en marcha en esta sesión.${RESET}" >&2
    echo "Se instala igualmente el servicio, pero la combinación solo" >&2
    echo "funcionará cuando el servidor de audio esté activo." >&2
fi

echo -e "${BLUE}Instalando servicio de Afterwave...${RESET}"
echo "Ruta de instalación detectada: $INSTALL_DIR"

chmod +x "$INSTALL_DIR/bin/seleccionar_audio.py" \
         "$INSTALL_DIR/bin/combine-headsets.sh" \
         "$INSTALL_DIR/bin/afterwave_lib.py" \
    || fail "no se pudieron dar permisos de ejecución en $INSTALL_DIR/bin"

mkdir -p "$(dirname "$UNIT_FILE")" || fail "no se pudo crear $(dirname "$UNIT_FILE")"

# Ruta entrecomillada para systemd (soporta espacios) y '%' escapado
# para que no se interprete como especificador de systemd.
systemd_quote() {
    local path="$1"
    path="${path//\\/\\\\}"
    path="${path//\"/\\\"}"
    path="${path//%/%%}"
    printf '"%s"' "$path"
}
EXEC_PATH="$(systemd_quote "$INSTALL_DIR/bin/combine-headsets.sh")"

echo "Generando servicio systemd..."
cat > "$UNIT_FILE" <<EOF || fail "no se pudo escribir $UNIT_FILE"
[Unit]
Description=Afterwave Audio Service (Simultaneous Output & Input)
After=pipewire-pulse.service pulseaudio.service wireplumber.service
ConditionPathExists=%h/.combined_headsets.conf

[Service]
Type=oneshot
ExecStart=$EXEC_PATH start
ExecStop=$EXEC_PATH stop
RemainAfterExit=yes

[Install]
WantedBy=default.target
EOF

echo "Habilitando servicio en systemd (usuario)..."
systemctl --user daemon-reload || fail "systemctl --user daemon-reload falló"
systemctl --user enable combine-headsets.service \
    || fail "no se pudo habilitar combine-headsets.service"

echo -e "${GREEN}✔ Servicio instalado y habilitado.${RESET}"
if [ -f "$CONFIG_FILE" ]; then
    echo "Ya existe configuración en $CONFIG_FILE; se aplicará al iniciar sesión."
else
    echo "Aún no hay configuración: el servicio no hará nada hasta que elijas dispositivos."
fi

# Ofrecer configurar ahora (solo en terminal interactivo).
if [ -t 0 ]; then
    printf '¿Abrir ahora el selector de audio? [s/N] '
    read -r answer || answer=""
    case "$answer" in
        s|S|si|sí|y|Y)
            exec "$INSTALL_DIR/bin/seleccionar_audio.py"
            ;;
    esac
fi
echo -e "Puedes abrir el selector cuando quieras con: ${BLUE}$INSTALL_DIR/bin/seleccionar_audio.py${RESET}"
