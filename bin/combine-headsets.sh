#!/usr/bin/env bash
# Afterwave: combina salidas/micrófonos creando módulos PulseAudio/PipeWire.
#
# Seguridad: solo se descargan módulos cuyo ID, nombre y argumentos
# coinciden con lo que este script creó y registró (verificado contra
# `pactl list modules`). Nunca se descarga por nombre genérico, así que
# los módulos de OBS, EasyEffects u otros scripts quedan intactos.
# Los registros de una sesión anterior de PipeWire/PulseAudio (IDs
# reasignados) se descartan sin descargar nada.

MOD_FILE="$HOME/.combined_headsets.mods"
DEFAULTS_FILE="$HOME/.combined_headsets.defaults"
CONFIG_FILE="$HOME/.combined_headsets.conf"

COMBINED_SINK_NAME="double_headsets_playback"
COMBINED_SINK_DESC="Escuchar-por-Ambos-Cascos"
COMBINED_BUS_NAME="double_headsets_mic_bus"
COMBINED_BUS_DESC="Bus-Oculto-Micros"
COMBINED_SOURCE_NAME="double_headsets_mic_source"
COMBINED_SOURCE_DESC="Hablar-por-Ambos-Cascos"

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")" && pwd)"
LIB="$SCRIPT_DIR/afterwave_lib.py"

# Segundos a esperar a que aparezcan los dispositivos configurados
# (USB/Bluetooth lentos al iniciar sesión). 0 = no esperar.
DEVICE_WAIT="${AFTERWAVE_DEVICE_WAIT:-5}"
# Pausa tras crear los dispositivos antes de mover transmisiones.
SETTLE_SECONDS="${AFTERWAVE_SETTLE_SECONDS:-1.5}"

STARTING=0            # 1 mientras start puede necesitar rollback
DEFAULTS_CHANGED=0    # 1 si ya cambiamos algún default en este start
DEFAULTS_WRITTEN=0    # 1 si escribimos DEFAULTS_FILE en este start
PREV_SINK=""
PREV_SOURCE=""

info() { echo "$*"; }
warn() { echo "Aviso: $*" >&2; }
error() { echo "Error: $*" >&2; }

lib() { python3 "$LIB" "$@"; }

check_prereqs() {
    if ! command -v pactl >/dev/null 2>&1; then
        error "no se encontró 'pactl'. Instala la compatibilidad PulseAudio de PipeWire (pipewire-pulse / pulseaudio-utils según tu distribución)."
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        error "no se encontró 'python3', necesario para Afterwave."
        return 1
    fi
    if [ ! -f "$LIB" ]; then
        error "falta $LIB (¿instalación incompleta?)."
        return 1
    fi
    return 0
}

# device_exists sink|source NOMBRE -> 0 existe, 1 no existe, 3 error pactl
device_exists() {
    lib device-exists "$1" "$2"
}

# Descarga los módulos registrados verificados, en orden inverso.
# Los no verificados (otra sesión / ajenos) se descartan sin tocarlos.
# Si alguna descarga falla, el registro se reescribe solo con esos
# módulos para poder reintentar. Devuelve 0 si no quedó nada propio.
unload_registered_modules() {
    if [ ! -f "$MOD_FILE" ]; then
        return 0
    fi
    local decisions rc
    decisions="$(lib verify-modules "$MOD_FILE")"
    rc=$?
    if [ $rc -ne 0 ]; then
        error "no se pudo verificar el registro de módulos; no se descarga nada."
        return 1
    fi
    if [ -z "$decisions" ]; then
        rm -f "$MOD_FILE"
        return 0
    fi

    local -a actions=() ids=() reasons=()
    local action id reason
    while IFS=$'\t' read -r action id reason; do
        [ -n "$action" ] || continue
        actions+=("$action")
        ids+=("$id")
        reasons+=("$reason")
    done <<< "$decisions"

    local -a failed_lines=()
    local failures=0 i
    for ((i = ${#actions[@]} - 1; i >= 0; i--)); do
        case "${actions[i]}" in
            unload)
                info "Descargando módulo propio ID ${ids[i]} (${reasons[i]})..."
                if pactl unload-module "${ids[i]}" 2>/dev/null; then
                    :
                else
                    error "no se pudo descargar el módulo ID ${ids[i]}."
                    failures=$((failures + 1))
                    local line
                    line="$(awk -F '\t' -v id="${ids[i]}" '$1 == id {print; exit}' "$MOD_FILE")"
                    [ -n "$line" ] || line="${ids[i]}"
                    failed_lines+=("$line")
                fi
                ;;
            missing)
                info "Módulo ID ${ids[i]} ya no existe; nada que descargar."
                ;;
            discard)
                warn "registro descartado sin descargar nada: ${reasons[i]}."
                ;;
        esac
    done

    if [ "$failures" -gt 0 ]; then
        printf '%s\n' "${failed_lines[@]}" > "$MOD_FILE"
        error "quedan $failures módulo(s) propio(s) sin descargar; registro conservado en $MOD_FILE para reintentar."
        return 1
    fi
    rm -f "$MOD_FILE"
    return 0
}

# Lee DEFAULTS_FILE (formato sink=/source= o antiguo "sink source").
read_defaults_file() {
    PREV_SINK=""
    PREV_SOURCE=""
    [ -f "$DEFAULTS_FILE" ] || return 1
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            sink=*) PREV_SINK="${line#sink=}" ;;
            source=*) PREV_SOURCE="${line#source=}" ;;
            ""|"#"*) ;;
            *)
                # Formato antiguo: "sink source" en una línea.
                read -r PREV_SINK PREV_SOURCE <<< "$line"
                ;;
        esac
    done < "$DEFAULTS_FILE"
    return 0
}

# Restaura un default si el dispositivo sigue existiendo y mueve las
# transmisiones que estén en el combinado. Devuelve 0/1.
restore_one_default() {
    local kind="$1" prev="$2" combined="$3"
    [ -n "$prev" ] || return 0
    local label="salida"
    [ "$kind" = "source" ] && label="entrada"

    device_exists "$kind" "$prev"
    local rc=$?
    if [ $rc -eq 3 ]; then
        error "no se pudo comprobar si existe la $label anterior '$prev'."
        return 1
    fi
    if [ $rc -ne 0 ]; then
        error "la $label anterior '$prev' ya no existe (¿desconectada?); no se restaura. Elige otra manualmente."
        return 1
    fi

    info "Restaurando $label por defecto original: $prev"
    if ! pactl "set-default-$kind" "$prev" 2>/dev/null; then
        error "pactl no pudo establecer la $label por defecto '$prev'."
        return 1
    fi
    local current
    current="$(pactl "get-default-$kind" 2>/dev/null)"
    if [ "$current" != "$prev" ]; then
        error "la $label por defecto sigue siendo '$current', no '$prev'."
        return 1
    fi

    local moved
    if ! moved="$(lib move-streams "$kind" "$combined" "$prev")"; then
        error "algunas transmisiones no se pudieron mover de vuelta a '$prev'."
        return 1
    fi
    info "Transmisiones movidas de vuelta a '$prev': $moved"
    return 0
}

# Restaura defaults guardados. Borra el archivo solo si todo fue bien.
restore_defaults() {
    read_defaults_file || return 0
    local failures=0
    restore_one_default sink "$PREV_SINK" "$COMBINED_SINK_NAME" || failures=$((failures + 1))
    restore_one_default source "$PREV_SOURCE" "$COMBINED_SOURCE_NAME" || failures=$((failures + 1))
    if [ "$failures" -eq 0 ]; then
        rm -f "$DEFAULTS_FILE"
        return 0
    fi
    warn "defaults no restaurados del todo; se conserva $DEFAULTS_FILE para reintentar."
    return 1
}

stop_combining() {
    info "=== Desactivando combinación ==="
    if ! check_prereqs; then
        return 1
    fi

    local had_registry=0 had_defaults=0 failures=0
    [ -f "$MOD_FILE" ] && had_registry=1
    [ -f "$DEFAULTS_FILE" ] && had_defaults=1

    if [ "$had_registry" -eq 0 ] && [ "$had_defaults" -eq 0 ]; then
        info "No hay ninguna combinación registrada; no se descarga ni se cambia nada."
        return 0
    fi

    # Primero defaults y transmisiones (el combinado aún existe),
    # después descargar módulos.
    if [ "$had_defaults" -eq 1 ]; then
        restore_defaults || failures=$((failures + 1))
    fi

    if [ "$had_registry" -eq 1 ]; then
        unload_registered_modules || failures=$((failures + 1))
    else
        warn "no hay registro de módulos ($MOD_FILE): si quedan módulos combinados activos no se pueden identificar como propios y NO se descargan. Revísalos con: pactl list modules | grep double_headsets"
        failures=$((failures + 1))
    fi

    if [ "$failures" -ne 0 ]; then
        error "la desactivación terminó con errores (ver mensajes anteriores)."
        return 1
    fi
    info " -> Combinación desactivada."
    return 0
}

# Carga un módulo y lo registra al instante (escritura incremental):
# si algo falla después, el registro ya refleja lo creado.
load_and_register() {
    local name="$1"
    shift
    local id
    id="$(pactl load-module "$name" "$@" 2>/dev/null)"
    local rc=$?
    if [ $rc -ne 0 ] || ! [[ "$id" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    printf '%s\t%s\t%s\n' "$id" "$name" "$*" >> "$MOD_FILE"
    info "   [✓] $name listo (ID: $id)"
    return 0
}

rollback_start() {
    local original_rc="$1"
    trap - EXIT INT TERM
    if [ "$STARTING" -eq 1 ] && [ "$original_rc" -ne 0 ]; then
        error "el arranque falló; deshaciendo lo creado en este intento..."
        if [ "$DEFAULTS_CHANGED" -eq 1 ]; then
            restore_defaults || true
        elif [ "$DEFAULTS_WRITTEN" -eq 1 ]; then
            rm -f "$DEFAULTS_FILE"
        fi
        unload_registered_modules || true
    fi
    exit "$original_rc"
}

wait_for_devices() {
    local deadline=$((SECONDS + DEVICE_WAIT))
    local missing kind name
    while :; do
        missing=""
        for name in "${COMBINED_SINKS[@]}"; do
            device_exists sink "$name" || missing="$missing sink:$name"
        done
        for name in "${COMBINED_SOURCES[@]}"; do
            device_exists source "$name" || missing="$missing source:$name"
        done
        [ -z "$missing" ] && return 0
        if [ "$SECONDS" -ge "$deadline" ]; then
            error "dispositivos configurados no encontrados:$missing"
            error "Conéctalos o vuelve a ejecutar el selector de audio."
            return 1
        fi
        sleep 1
    done
}

start_combining() {
    if ! check_prereqs; then
        return 1
    fi

    # Si quedaba una combinación (o un registro residual), limpiarla
    # primero con verificación de identidad.
    if [ -f "$MOD_FILE" ]; then
        info "Ya existe una combinación activa o un registro residual; desactivándola primero."
        stop_combining
        if [ -f "$MOD_FILE" ]; then
            error "no se pudo limpiar la combinación anterior; no se arranca encima."
            return 1
        fi
        echo ""
    fi

    if [ ! -f "$CONFIG_FILE" ]; then
        error "no existe el archivo de configuración en $CONFIG_FILE."
        error "Ejecuta el selector de audio para configurarlo primero."
        return 1
    fi

    # Config parseada como texto, nunca ejecutada con `source`.
    local parsed
    if ! parsed="$(lib parse-config "$CONFIG_FILE")"; then
        return 1
    fi
    COMBINED_SINKS=()
    COMBINED_SOURCES=()
    local kind name
    while IFS=$'\t' read -r kind name; do
        case "$kind" in
            sink) COMBINED_SINKS+=("$name") ;;
            source) COMBINED_SOURCES+=("$name") ;;
        esac
    done <<< "$parsed"

    if [ "${#COMBINED_SINKS[@]}" -eq 0 ] && [ "${#COMBINED_SOURCES[@]}" -eq 0 ]; then
        info "No hay dispositivos seleccionados en $CONFIG_FILE; nada que combinar."
        return 0
    fi

    if ! wait_for_devices; then
        return 1
    fi

    # Defaults actuales, sin parsear salida localizada de `pactl info`.
    local current_sink="" current_source=""
    if [ "${#COMBINED_SINKS[@]}" -gt 0 ]; then
        current_sink="$(pactl get-default-sink 2>/dev/null)" || current_sink=""
    fi
    if [ "${#COMBINED_SOURCES[@]}" -gt 0 ]; then
        current_source="$(pactl get-default-source 2>/dev/null)" || current_source=""
    fi

    # Guardar solo los defaults que vamos a cambiar, y nunca guardar
    # el propio combinado como "anterior".
    PREV_SINK=""
    PREV_SOURCE=""
    : > "$DEFAULTS_FILE.tmp"
    if [ -n "$current_sink" ] && [ "$current_sink" != "$COMBINED_SINK_NAME" ] \
        && [ "$current_sink" != "$COMBINED_BUS_NAME" ]; then
        PREV_SINK="$current_sink"
        echo "sink=$PREV_SINK" >> "$DEFAULTS_FILE.tmp"
    fi
    if [ -n "$current_source" ] && [ "$current_source" != "$COMBINED_SOURCE_NAME" ]; then
        PREV_SOURCE="$current_source"
        echo "source=$PREV_SOURCE" >> "$DEFAULTS_FILE.tmp"
    fi
    if [ -s "$DEFAULTS_FILE.tmp" ]; then
        mv "$DEFAULTS_FILE.tmp" "$DEFAULTS_FILE"
        DEFAULTS_WRITTEN=1
    else
        rm -f "$DEFAULTS_FILE.tmp"
        warn "el dispositivo por defecto ya era el combinado; no hay default anterior que guardar."
    fi

    info "=== Iniciando combinación de dispositivos ==="
    : > "$MOD_FILE"
    STARTING=1
    trap 'rollback_start $?' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    local sink_created=0 source_created=0 s src

    if [ "${#COMBINED_SINKS[@]}" -gt 0 ]; then
        info "1. Creando dispositivo de escucha combinado..."
        if ! load_and_register module-null-sink \
            "sink_name=$COMBINED_SINK_NAME" \
            "sink_properties=device.description=$COMBINED_SINK_DESC node.virtual=false"; then
            error "no se pudo crear la salida combinada."
            return 1
        fi
        sink_created=1
        for s in "${COMBINED_SINKS[@]}"; do
            info "   Conectando salida virtual a salida física: $s..."
            if ! load_and_register module-loopback \
                "source=${COMBINED_SINK_NAME}.monitor" \
                "sink=$s" \
                "latency_msec=1"; then
                error "no se pudo conectar a la salida: $s."
                return 1
            fi
        done
    fi

    if [ "${#COMBINED_SOURCES[@]}" -gt 0 ]; then
        info "2. Creando bus de mezcla oculto para micrófonos..."
        if ! load_and_register module-null-sink \
            "sink_name=$COMBINED_BUS_NAME" \
            "sink_properties=device.description=$COMBINED_BUS_DESC node.virtual=true"; then
            error "no se pudo crear el bus de mezcla."
            return 1
        fi
        info "3. Creando micrófono virtual remapeado..."
        if ! load_and_register module-remap-source \
            "master=${COMBINED_BUS_NAME}.monitor" \
            "source_name=$COMBINED_SOURCE_NAME" \
            "source_properties=device.description=$COMBINED_SOURCE_DESC node.virtual=false"; then
            error "no se pudo crear el micrófono virtual."
            return 1
        fi
        source_created=1
        for src in "${COMBINED_SOURCES[@]}"; do
            info "   Conectando micrófono físico al bus: $src..."
            if ! load_and_register module-loopback \
                "source=$src" \
                "sink=$COMBINED_BUS_NAME" \
                "latency_msec=1"; then
                error "no se pudo conectar el micrófono: $src."
                return 1
            fi
        done
    fi

    # Defaults combinados, verificados tras establecerlos.
    if [ "$sink_created" -eq 1 ]; then
        info "Estableciendo salida combinada como predeterminada..."
        DEFAULTS_CHANGED=1
        if ! pactl set-default-sink "$COMBINED_SINK_NAME" 2>/dev/null \
            || [ "$(pactl get-default-sink 2>/dev/null)" != "$COMBINED_SINK_NAME" ]; then
            error "no se pudo establecer la salida combinada como predeterminada."
            return 1
        fi
    fi
    if [ "$source_created" -eq 1 ]; then
        info "Estableciendo entrada combinada como predeterminada..."
        DEFAULTS_CHANGED=1
        if ! pactl set-default-source "$COMBINED_SOURCE_NAME" 2>/dev/null \
            || [ "$(pactl get-default-source 2>/dev/null)" != "$COMBINED_SOURCE_NAME" ]; then
            error "no se pudo establecer la entrada combinada como predeterminada."
            return 1
        fi
    fi

    sleep "$SETTLE_SECONDS"

    # Mover solo las transmisiones que estaban en el default anterior;
    # las puestas a propósito en otro dispositivo no se arrastran.
    local warnings=0 moved
    if [ "$sink_created" -eq 1 ] && [ -n "$PREV_SINK" ]; then
        info "Redirigiendo transmisiones de '$PREV_SINK' a la salida combinada..."
        if moved="$(lib move-streams sink "$PREV_SINK" "$COMBINED_SINK_NAME")"; then
            info "Transmisiones movidas: $moved"
        else
            warn "algunas transmisiones no se pudieron mover a la salida combinada."
            warnings=$((warnings + 1))
        fi
    fi
    if [ "$source_created" -eq 1 ] && [ -n "$PREV_SOURCE" ]; then
        info "Redirigiendo capturas de '$PREV_SOURCE' al micrófono combinado..."
        if moved="$(lib move-streams source "$PREV_SOURCE" "$COMBINED_SOURCE_NAME")"; then
            info "Capturas movidas: $moved"
        else
            warn "algunas capturas no se pudieron mover al micrófono combinado."
            warnings=$((warnings + 1))
        fi
    fi

    STARTING=0
    trap - EXIT INT TERM
    info "========================================================================="
    if [ "$warnings" -gt 0 ]; then
        info " Combinación activada con avisos (ver mensajes anteriores)."
    else
        info " ¡COMBINACIÓN DE CASCOS COMPLETADA!"
    fi
    info "========================================================================="
    return 0
}

case "${1:-}" in
    start)
        start_combining
        ;;
    stop)
        stop_combining
        ;;
    *)
        echo "Uso: $0 {start|stop}" >&2
        exit 1
        ;;
esac
