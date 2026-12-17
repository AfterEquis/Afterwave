#!/usr/bin/env bash
# Tests de Afterwave con stubs de pactl/systemctl: no tocan el audio
# real ni el systemd real (HOME y PATH temporales).
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$REPO/tests/stub:/usr/bin:/bin"
export AFTERWAVE_DEVICE_WAIT=0
export AFTERWAVE_SETTLE_SECONDS=0

PASS=0
FAIL=0
ok() { # descripción esperado obtenido
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1)); echo "ok - $1"
    else
        FAIL=$((FAIL + 1)); echo "FALLO - $1: esperado [$2], obtenido [$3]"
    fi
}
contains() { # descripción aguja pajar
    case "$3" in
        *"$2"*) ok "$1" "sí" "sí" ;;
        *) ok "$1" "contiene: $2" "$3" ;;
    esac
}
not_contains() {
    case "$3" in
        *"$2"*) ok "$1" "no contiene: $2" "$3" ;;
        *) ok "$1" "no" "no" ;;
    esac
}

setup() {
    TMP="$(mktemp -d)"
    export HOME="$TMP/home"
    mkdir -p "$HOME"
    export AFTERWAVE_STUB_STATE="$TMP/state.json"
    export AFTERWAVE_STUB_LOG="$TMP/calls.log"
    : > "$AFTERWAVE_STUB_LOG"
    unset STUB_SYSTEMCTL_FAIL STUB_SYSTEMCTL_ACTIVE
    pactl info >/dev/null   # materializa el estado por defecto del stub
    : > "$AFTERWAVE_STUB_LOG"
}
teardown() { rm -rf "$TMP"; }
check() { python3 "$REPO/tests/check.py" "$AFTERWAVE_STUB_STATE" "$1"; }
edit_state() {
    python3 - "$1" <<'PY'
import json, os, sys
path = os.environ["AFTERWAVE_STUB_STATE"]
with open(path) as fh:
    state = json.load(fh)
exec(sys.argv[1])
with open(path, "w") as fh:
    json.dump(state, fh)
PY
}
write_config() { printf '%s\n' "$@" > "$HOME/.combined_headsets.conf"; }
combine() { "$REPO/bin/combine-headsets.sh" "$1" 2>&1; }

echo "== Sintaxis y unitarios =="
for script in "$REPO"/bin/combine-headsets.sh "$REPO"/install.sh \
              "$REPO"/uninstall.sh "$REPO"/tests/run_tests.sh \
              "$REPO"/tests/stub/systemctl; do
    bash -n "$script" && ok "bash -n $(basename "$script")" 0 0 \
        || ok "bash -n $(basename "$script")" 0 1
done
python3 -m py_compile "$REPO/bin/afterwave_lib.py" \
    "$REPO/bin/seleccionar_audio.py" "$REPO/tests/stub/pactl" \
    && ok "py_compile" 0 0 || ok "py_compile" 0 1
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck "$REPO/bin/combine-headsets.sh" "$REPO/install.sh" \
        "$REPO/uninstall.sh" \
        && ok "shellcheck" 0 0 || ok "shellcheck" 0 1
else
    echo "aviso - shellcheck no disponible, se omite"
fi
python3 "$REPO/tests/test_lib.py" >/dev/null 2>&1
ok "tests unitarios python" 0 $?

echo "== Start/stop feliz: solo streams del origen, solo módulos propios =="
setup
write_config "sink=sink_a" "sink=sink_b" "source=src_a" "source=src_b"
out="$(combine start)"; rc=$?
ok "start rc" 0 "$rc"
ok "default sink combinado" "double_headsets_playback" "$(check 'state["default_sink"]')"
ok "default source combinado" "double_headsets_mic_source" "$(check 'state["default_source"]')"
ok "Spotify (estaba en el origen) movido" "double_headsets_playback" "$(check 'sink_of_input(10)')"
ok "Vídeo en HDMI no arrastrado" "sink_hdmi" "$(check 'sink_of_input(11)')"
ok "Discord (mic origen) movido" "double_headsets_mic_source" "$(check 'source_of_output(20)')"
ok "OBS (otro mic) no arrastrado" "src_webcam" "$(check 'source_of_output(21)')"
ok "loopbacks propios no movidos" "['sink_a', 'sink_b', 'double_headsets_mic_bus', 'double_headsets_mic_bus']" \
    "$(check '[sink_of_input(s["index"]) for s in state["sink_inputs"] if "Loopback" in s["properties"]["media.name"]]')"
ok "registro con 7 módulos" 7 "$(wc -l < "$HOME/.combined_headsets.mods" | tr -d ' ')"
contains "registro guarda nombre y argumentos" "module-loopback" "$(cat "$HOME/.combined_headsets.mods")"
out="$(combine stop)"; rc=$?
ok "stop rc" 0 "$rc"
ok "default sink restaurado" "sink_a" "$(check 'state["default_sink"]')"
ok "default source restaurado" "src_a" "$(check 'state["default_source"]')"
ok "Spotify de vuelta" "sink_a" "$(check 'sink_of_input(10)')"
ok "Vídeo HDMI intacto" "sink_hdmi" "$(check 'sink_of_input(11)')"
ok "Discord de vuelta" "src_a" "$(check 'source_of_output(20)')"
ok "módulos ajenos sobreviven" "[90, 91]" "$(check 'module_ids()')"
ok "registro eliminado" "no" "$([ -f "$HOME/.combined_headsets.mods" ] && echo sí || echo no)"
ok "defaults eliminado" "no" "$([ -f "$HOME/.combined_headsets.defaults" ] && echo sí || echo no)"
not_contains "nunca descarga por nombre genérico" "unload-module module-" "$(cat "$AFTERWAVE_STUB_LOG")"
teardown

echo "== Stop sin registro: no descarga nada ajeno =="
setup
out="$(combine stop)"; rc=$?
ok "stop sin nada rc" 0 "$rc"
ok "módulos ajenos intactos" "[90, 91]" "$(check 'module_ids()')"
not_contains "sin unload-module" "unload-module" "$(cat "$AFTERWAVE_STUB_LOG")"
printf 'sink=sink_a\n' > "$HOME/.combined_headsets.defaults"
out="$(combine stop)"; rc=$?
ok "stop con defaults pero sin registro rc=1" 1 "$rc"
contains "avisa de módulos no identificados" "NO se descargan" "$out"
ok "módulos ajenos siguen intactos" "[90, 91]" "$(check 'module_ids()')"
teardown

echo "== Registro de otra sesión: se descarta sin descargar =="
setup
printf '90\tmodule-null-sink\tsink_name=double_headsets_playback\n91\tmodule-loopback\tsource=src_a sink=double_headsets_mic_bus\n' \
    > "$HOME/.combined_headsets.mods"
out="$(combine stop)"; rc=$?
ok "stop rc" 0 "$rc"
contains "avisa del descarte" "descartado sin descargar" "$out"
ok "módulos ajenos intactos" "[90, 91]" "$(check 'module_ids()')"
not_contains "sin unload-module" "unload-module" "$(cat "$AFTERWAVE_STUB_LOG")"
ok "registro descartado eliminado" "no" "$([ -f "$HOME/.combined_headsets.mods" ] && echo sí || echo no)"
teardown

echo "== Registro antiguo (solo IDs): solo con marcador propio =="
setup
edit_state 'state["modules"].append({"index": 95, "name": "module-null-sink", "argument": "sink_name=double_headsets_playback"}); state["sinks"].append({"index": 40, "name": "double_headsets_playback", "properties": {}})'
echo "95 90" > "$HOME/.combined_headsets.mods"
out="$(combine stop)"; rc=$?
ok "stop rc" 0 "$rc"
ok "solo se descarga el propio verificado" "[90, 91]" "$(check 'module_ids()')"
teardown

echo "== Rollback si falla la carga de un módulo =="
setup
write_config "sink=sink_a" "sink=sink_b" "source=src_a"
edit_state 'state["fail_load_contains"] = "sink=sink_b"'
out="$(combine start)"; rc=$?
ok "start rc=1" 1 "$rc"
contains "anuncia rollback" "deshaciendo" "$out"
ok "módulos creados descargados" "[90, 91]" "$(check 'module_ids()')"
ok "default sink intacto" "sink_a" "$(check 'state["default_sink"]')"
ok "sin registro residual" "no" "$([ -f "$HOME/.combined_headsets.mods" ] && echo sí || echo no)"
ok "sin defaults residual" "no" "$([ -f "$HOME/.combined_headsets.defaults" ] && echo sí || echo no)"
teardown

echo "== Rollback si falla establecer el default =="
setup
write_config "sink=sink_a" "source=src_a"
edit_state 'state["fail_set_default_sink"] = True'
out="$(combine start)"; rc=$?
ok "start rc=1" 1 "$rc"
ok "módulos descargados en rollback" "[90, 91]" "$(check 'module_ids()')"
ok "default sink restaurado" "sink_a" "$(check 'state["default_sink"]')"
ok "sin registro residual" "no" "$([ -f "$HOME/.combined_headsets.mods" ] && echo sí || echo no)"
teardown

echo "== Stop honesto si el dispositivo anterior desapareció =="
setup
write_config "sink=sink_a" "source=src_a"
combine start >/dev/null
edit_state 'state["sinks"] = [s for s in state["sinks"] if s["name"] != "sink_a"]'
out="$(combine stop)"; rc=$?
ok "stop rc=1" 1 "$rc"
contains "explica la causa" "ya no existe" "$out"
not_contains "no anuncia éxito" "Combinación desactivada." "$out"
ok "módulos propios descargados igualmente" "[90, 91]" "$(check 'module_ids()')"
ok "defaults conservado para reintentar" "sí" "$([ -f "$HOME/.combined_headsets.defaults" ] && echo sí || echo no)"
teardown

echo "== Config: parseada, no ejecutada; formato antiguo aceptado =="
setup
printf 'sink=$(touch %s/pwn)\n' "$TMP" > "$HOME/.combined_headsets.conf"
out="$(combine start)"; rc=$?
ok "config maliciosa rc=1" 1 "$rc"
ok "no se ejecutó nada" "no" "$([ -f "$TMP/pwn" ] && echo sí || echo no)"
not_contains "no se cargó ningún módulo" "load-module" "$(cat "$AFTERWAVE_STUB_LOG")"
printf 'COMBINED_SINKS=(\n  "sink_a"\n)\nCOMBINED_SOURCES=()\n' > "$HOME/.combined_headsets.conf"
out="$(combine start)"; rc=$?
ok "config antigua rc" 0 "$rc"
ok "default combinado" "double_headsets_playback" "$(check 'state["default_sink"]')"
combine stop >/dev/null
printf '# vacía\n' > "$HOME/.combined_headsets.conf"
out="$(combine start)"; rc=$?
ok "config vacía rc=0 sin hacer nada" 0 "$rc"
rm "$HOME/.combined_headsets.conf"
out="$(combine start)"; rc=$?
ok "sin config rc=1" 1 "$rc"
teardown

echo "== Dispositivo configurado ausente: no toca nada =="
setup
write_config "sink=sink_que_no_existe"
out="$(combine start)"; rc=$?
ok "start rc=1" 1 "$rc"
contains "nombra el ausente" "sink_que_no_existe" "$out"
not_contains "no se cargó ningún módulo" "load-module" "$(cat "$AFTERWAVE_STUB_LOG")"
ok "default intacto" "sink_a" "$(check 'state["default_sink"]')"
teardown

echo "== install.sh: unit entrecomillada, sin fallar sin config =="
setup
mkdir -p "$TMP/dir con espacios"
cp -r "$REPO/bin" "$REPO/install.sh" "$REPO/uninstall.sh" "$TMP/dir con espacios/"
out="$("$TMP/dir con espacios/install.sh" </dev/null 2>&1)"; rc=$?
ok "install rc" 0 "$rc"
unit="$(cat "$HOME/.config/systemd/user/combine-headsets.service")"
contains "ExecStart entrecomillado con espacios" \
    "ExecStart=\"$TMP/dir con espacios/bin/combine-headsets.sh\" start" "$unit"
contains "ConditionPathExists evita fallo sin config" \
    "ConditionPathExists=%h/.combined_headsets.conf" "$unit"
not_contains "sin Requires de PipeWire (PulseAudio nativo ok)" "Requires=" "$unit"
contains "servicio habilitado" "systemctl --user enable" "$(cat "$AFTERWAVE_STUB_LOG")"
# Sin pactl en PATH debe fallar explicando el prerrequisito.
mkdir -p "$TMP/farm"
for cmd in bash dirname mkdir chmod cat python3; do
    ln -s "$(command -v "$cmd")" "$TMP/farm/$cmd"
done
ln -s "$REPO/tests/stub/systemctl" "$TMP/farm/systemctl"
out="$(PATH="$TMP/farm" "$TMP/dir con espacios/install.sh" </dev/null 2>&1)"; rc=$?
ok "install sin pactl rc=1" 1 "$rc"
contains "explica que falta pactl" "pactl" "$out"
teardown

echo "== uninstall.sh: quita servicio, config, registros y módulos =="
setup
write_config "sink=sink_a" "source=src_a"
combine start >/dev/null
mkdir -p "$HOME/.config/systemd/user"
touch "$HOME/.config/systemd/user/combine-headsets.service"
out="$("$REPO/uninstall.sh" --yes 2>&1)"; rc=$?
ok "uninstall rc" 0 "$rc"
ok "config eliminada" "no" "$([ -f "$HOME/.combined_headsets.conf" ] && echo sí || echo no)"
ok "registro eliminado" "no" "$([ -f "$HOME/.combined_headsets.mods" ] && echo sí || echo no)"
ok "defaults eliminado" "no" "$([ -f "$HOME/.combined_headsets.defaults" ] && echo sí || echo no)"
ok "unit eliminada" "no" "$([ -f "$HOME/.config/systemd/user/combine-headsets.service" ] && echo sí || echo no)"
ok "módulos propios fuera, ajenos intactos" "[90, 91]" "$(check 'module_ids()')"
ok "default restaurado" "sink_a" "$(check 'state["default_sink"]')"
contains "servicio deshabilitado" "disable" "$(cat "$AFTERWAVE_STUB_LOG")"
teardown

echo "== uninstall honesto si un módulo no se puede descargar =="
setup
write_config "sink=sink_a"
combine start >/dev/null
own_ids="$(cut -f1 "$HOME/.combined_headsets.mods" | paste -sd, -)"
edit_state "state['fail_unload_ids'] = [$own_ids]"
out="$("$REPO/uninstall.sh" --yes 2>&1)"; rc=$?
ok "uninstall rc=1" 1 "$rc"
ok "registro conservado para reintentar" "sí" "$([ -f "$HOME/.combined_headsets.mods" ] && echo sí || echo no)"
not_contains "no anuncia éxito" "desinstalado:" "$out"
teardown

echo "== Selector: éxito solo tras verificar =="
setup
edit_state 'state["sinks"].append({"index": 60, "name": "double_headsets_playback", "properties": {}})'
out="$(python3 - "$REPO" <<'PY' 2>&1
import os, sys
sys.path.insert(0, os.path.join(sys.argv[1], "bin"))
import seleccionar_audio as sel
ok, msg = sel.apply_selection({"sink_a"}, set())
print("ok" if ok else "fail", msg)
print(open(sel.CONFIG_FILE).read())
PY
)"
contains "apply verificado ok" "ok ¡Combinación" "$out"
contains "config en formato parseable" "sink=sink_a" "$out"
out="$(STUB_SYSTEMCTL_FAIL=restart python3 - "$REPO" <<'PY' 2>&1
import os, sys
sys.path.insert(0, os.path.join(sys.argv[1], "bin"))
import seleccionar_audio as sel
ok, msg = sel.apply_selection({"sink_a"}, set())
print("ok" if ok else "fail", msg)
PY
)"
contains "restart fallido no declara éxito" "fail" "$out"
out="$(STUB_SYSTEMCTL_FAIL=stop python3 - "$REPO" <<'PY' 2>&1
import os, sys
sys.path.insert(0, os.path.join(sys.argv[1], "bin"))
import seleccionar_audio as sel
ok, msg = sel.apply_selection(set(), set())
print("ok" if ok else "fail", msg)
PY
)"
contains "stop fallido no declara éxito" "fail" "$out"
teardown

echo
echo "Resultado: $PASS ok, $FAIL fallos"
[ "$FAIL" -eq 0 ]
