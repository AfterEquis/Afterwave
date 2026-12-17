#!/usr/bin/env python3
"""Lógica compartida de Afterwave: config, registro de módulos y streams.

La usan bin/combine-headsets.sh (vía CLI) y bin/seleccionar_audio.py
(importándola). Principio rector: nunca descargar un módulo ni mover un
stream que no hayamos identificado como nuestro o como afectado por el
cambio de dispositivo por defecto.
"""

import json
import re
import subprocess
import sys

# Nombres de dispositivo PulseAudio/PipeWire: sin espacios ni metacaracteres.
SAFE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")

# Todos los módulos que crea Afterwave llevan este marcador en sus
# argumentos (sink_name/source_name/source/sink), lo que permite
# reconocerlos en `pactl list modules` sin fiarse solo del ID.
OWN_MARKER = "double_headsets"
KNOWN_MODULES = {
    "module-null-sink",
    "module-loopback",
    "module-remap-source",
    "module-combine-sink",
}

# Argumentos que identifican de forma única a cada módulo nuestro.
_IDENTITY_KEYS = ("sink_name", "source_name", "source", "sink", "master")


class AudioError(Exception):
    """Error con la causa real (falta pactl, servidor caído, JSON roto...)."""


def validate_device_name(name):
    return bool(SAFE_NAME_RE.match(name or ""))


# --------------------------------------------------------------------------
# Configuración (~/.combined_headsets.conf)
#
# Formato actual, una línea por dispositivo, parseado (nunca ejecutado):
#   sink=alsa_output....analog-stereo
#   source=alsa_input....analog-stereo
# Se acepta también el formato antiguo de arrays bash
# (COMBINED_SINKS=( "a" "b" )) leyéndolo como texto, sin `source`.
# --------------------------------------------------------------------------

def parse_config(text):
    sinks, sources = [], []
    if "COMBINED_SINKS" in text or "COMBINED_SOURCES" in text:
        for var, dest in (("COMBINED_SINKS", sinks), ("COMBINED_SOURCES", sources)):
            match = re.search(var + r"=\((.*?)\)", text, re.DOTALL)
            if match:
                dest.extend(re.findall(r'"([^"]*)"', match.group(1)))
    else:
        for lineno, raw in enumerate(text.splitlines(), 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            match = re.match(r"^(sink|source)=(\S+)$", line)
            if not match:
                raise ValueError(
                    "línea %d de configuración no reconocida: %r" % (lineno, raw)
                )
            (sinks if match.group(1) == "sink" else sources).append(match.group(2))
    for kind, names in (("sink", sinks), ("source", sources)):
        for name in names:
            if not validate_device_name(name):
                raise ValueError(
                    "nombre de %s no válido en la configuración: %r" % (kind, name)
                )
    # Deduplicar conservando el orden.
    return list(dict.fromkeys(sinks)), list(dict.fromkeys(sources))


def format_config(sinks, sources):
    for name in list(sinks) + list(sources):
        if not validate_device_name(name):
            raise ValueError("nombre de dispositivo no válido: %r" % name)
    lines = [
        "# Generado por seleccionar_audio.py — se parsea, no se ejecuta.",
        "# Una línea por dispositivo: sink=<nombre> / source=<nombre>",
    ]
    lines += ["sink=%s" % name for name in sorted(sinks)]
    lines += ["source=%s" % name for name in sorted(sources)]
    return "\n".join(lines) + "\n"


# --------------------------------------------------------------------------
# Registro de módulos (~/.combined_headsets.mods)
#
# Formato actual, una línea TSV por módulo creado:
#   <id>\t<nombre-del-módulo>\t<argumentos con los que se cargó>
# El formato antiguo (solo IDs separados por espacios) se acepta pero
# esos IDs solo se descargan si el módulo actual lleva nuestro marcador.
# --------------------------------------------------------------------------

def parse_registry(text):
    entries = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            continue
        if "\t" in line:
            parts = line.split("\t", 2)
            mod_id = parts[0].strip()
            name = parts[1].strip() if len(parts) > 1 else ""
            argument = parts[2].strip() if len(parts) > 2 else ""
            entries.append(
                {"id": mod_id, "name": name, "argument": argument, "legacy": False}
            )
        else:
            for token in line.split():
                entries.append(
                    {"id": token, "name": None, "argument": None, "legacy": True}
                )
    return entries


def _identity_tokens(argument):
    tokens = []
    for key in _IDENTITY_KEYS:
        match = re.search(r"(?:^|\s)%s=([^\s\"]+)" % key, argument or "")
        if match:
            tokens.append("%s=%s" % (key, match.group(1)))
    return tokens


def argument_matches(recorded, actual):
    """True si el módulo actual es el que registramos.

    Exige nuestro marcador y que todos los argumentos de identidad
    registrados sigan presentes. Así, un ID reasignado tras reiniciar
    PipeWire/PulseAudio (registro de otra sesión) no coincide y se
    descarta sin descargar nada.
    """
    if not actual or OWN_MARKER not in actual:
        return False
    tokens = _identity_tokens(recorded)
    if not tokens:
        return (recorded or "").strip() == actual.strip()
    return all(token in actual for token in tokens)


def verify_modules(entries, modules):
    """Decide qué hacer con cada entrada del registro.

    Devuelve lista de (acción, entrada, motivo) con acción en
    {'unload', 'missing', 'discard'}:
    - unload:  ID presente y nombre+argumentos coinciden con lo creado.
    - missing: el ID ya no existe (ya descargado o sesión anterior).
    - discard: el ID existe pero ahora es de otro módulo (otra sesión
      o reutilizado): NO se descarga.
    """
    by_id = {}
    for module in modules:
        by_id[str(module.get("index"))] = module
    decisions = []
    for entry in entries:
        mod_id = entry["id"]
        if not mod_id.isdigit():
            decisions.append(("discard", entry, "ID no numérico en el registro"))
            continue
        current = by_id.get(mod_id)
        if current is None:
            decisions.append(("missing", entry, "el módulo ya no existe"))
            continue
        current_name = current.get("name", "")
        current_arg = current.get("argument") or ""
        if entry["legacy"]:
            if current_name in KNOWN_MODULES and OWN_MARKER in current_arg:
                decisions.append(
                    ("unload", entry, "registro antiguo, marcador propio verificado")
                )
            else:
                decisions.append(
                    (
                        "discard",
                        entry,
                        "registro antiguo sin verificar: el ID %s ahora es %s"
                        % (mod_id, current_name),
                    )
                )
            continue
        if current_name != entry["name"]:
            decisions.append(
                (
                    "discard",
                    entry,
                    "el ID %s ahora es %s, no %s (¿otra sesión de audio?)"
                    % (mod_id, current_name, entry["name"]),
                )
            )
        elif not argument_matches(entry["argument"], current_arg):
            decisions.append(
                (
                    "discard",
                    entry,
                    "los argumentos del ID %s no coinciden con los registrados "
                    "(¿otra sesión de audio?)" % mod_id,
                )
            )
        else:
            decisions.append(("unload", entry, "identidad verificada"))
    return decisions


# --------------------------------------------------------------------------
# Streams: mover solo los que están en el dispositivo de origen
# --------------------------------------------------------------------------

def is_own_stream(stream):
    props = stream.get("properties", {}) or {}
    if props.get("node.virtual") == "true":
        return True
    media_name = (props.get("media.name") or "").lower()
    return (
        "loopback" in media_name
        or OWN_MARKER in media_name
        or "combine stream" in media_name
    )


def plan_stream_moves(streams, devices_by_index, field, from_names, to_name):
    """Índices de streams a mover: solo los que están ahora en uno de
    `from_names`, excluyendo los streams propios (loopbacks/virtuales).
    Las apps puestas a propósito en otro dispositivo no se tocan."""
    moves = []
    for stream in streams:
        current = devices_by_index.get(str(stream.get(field)))
        if current is None or current not in from_names or current == to_name:
            continue
        if is_own_stream(stream):
            continue
        index = stream.get("index")
        if index is not None:
            moves.append(index)
    return moves


# --------------------------------------------------------------------------
# pactl con errores honestos
# --------------------------------------------------------------------------

def run_pactl(args):
    try:
        proc = subprocess.run(
            ["pactl"] + args, capture_output=True, text=True
        )
    except FileNotFoundError:
        raise AudioError(
            "no se encontró el comando 'pactl'. Instala el paquete de "
            "compatibilidad PulseAudio de PipeWire (pipewire-pulse / "
            "pulseaudio-utils según tu distribución)."
        )
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip()
        raise AudioError(
            "'pactl %s' falló (código %d)%s. ¿Está PipeWire/PulseAudio en marcha?"
            % (" ".join(args), proc.returncode, (": " + detail) if detail else "")
        )
    return proc.stdout


def pactl_json(args):
    out = run_pactl(["--format=json"] + args)
    if not out.strip():
        return []
    try:
        data = json.loads(out)
    except json.JSONDecodeError as exc:
        raise AudioError(
            "la salida de 'pactl %s' no es JSON válido: %s"
            % (" ".join(args), exc)
        )
    if isinstance(data, dict):
        return [data]
    return data


def list_device_names(kind):
    """kind: 'sink' | 'source'. Devuelve lista de nombres."""
    devices = pactl_json(["list", kind + "s"])
    return [d.get("name", "") for d in devices]


# --------------------------------------------------------------------------
# CLI para combine-headsets.sh
# --------------------------------------------------------------------------

def _cmd_parse_config(path):
    try:
        with open(path) as fh:
            sinks, sources = parse_config(fh.read())
    except (OSError, ValueError) as exc:
        print("Error de configuración: %s" % exc, file=sys.stderr)
        return 2
    for name in sinks:
        print("sink\t%s" % name)
    for name in sources:
        print("source\t%s" % name)
    return 0


def _cmd_verify_modules(path):
    try:
        with open(path) as fh:
            entries = parse_registry(fh.read())
    except OSError as exc:
        print("No se pudo leer el registro de módulos: %s" % exc, file=sys.stderr)
        return 2
    try:
        modules = pactl_json(["list", "modules"])
    except AudioError as exc:
        print(str(exc), file=sys.stderr)
        return 3
    for action, entry, reason in verify_modules(entries, modules):
        print("%s\t%s\t%s" % (action, entry["id"], reason))
    return 0


def _cmd_move_streams(kind, from_csv, to_name):
    field = "sink" if kind == "sink" else "source"
    stream_kind = "sink-inputs" if kind == "sink" else "source-outputs"
    move_cmd = "move-sink-input" if kind == "sink" else "move-source-output"
    from_names = {name for name in from_csv.split(",") if name}
    try:
        devices = pactl_json(["list", kind + "s"])
        streams = pactl_json(["list", stream_kind])
    except AudioError as exc:
        print(str(exc), file=sys.stderr)
        return 3
    by_index = {str(d.get("index")): d.get("name", "") for d in devices}
    moves = plan_stream_moves(streams, by_index, field, from_names, to_name)
    failures = 0
    for index in moves:
        try:
            run_pactl([move_cmd, str(index), to_name])
        except AudioError as exc:
            failures += 1
            print(
                "No se pudo mover la transmisión %s a %s: %s"
                % (index, to_name, exc),
                file=sys.stderr,
            )
    print(len(moves) - failures)
    return 1 if failures else 0


def _cmd_device_exists(kind, name):
    try:
        names = list_device_names(kind)
    except AudioError as exc:
        print(str(exc), file=sys.stderr)
        return 3
    return 0 if name in names else 1


def main(argv):
    if len(argv) >= 3 and argv[1] == "parse-config":
        return _cmd_parse_config(argv[2])
    if len(argv) >= 3 and argv[1] == "verify-modules":
        return _cmd_verify_modules(argv[2])
    if len(argv) >= 5 and argv[1] == "move-streams":
        return _cmd_move_streams(argv[2], argv[3], argv[4])
    if len(argv) >= 4 and argv[1] == "device-exists":
        return _cmd_device_exists(argv[2], argv[3])
    print(
        "Uso: afterwave_lib.py {parse-config FICHERO | verify-modules FICHERO | "
        "move-streams sink|source DESDE_CSV HACIA | device-exists sink|source NOMBRE}",
        file=sys.stderr,
    )
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
