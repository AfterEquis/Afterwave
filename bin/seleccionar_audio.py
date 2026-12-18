#!/usr/bin/env python3
import subprocess
import sys
import os
import tty
import termios
import select

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from afterwave_lib import (  # noqa: E402
    AudioError,
    format_config,
    list_device_names,
    pactl_json,
    parse_config,
)

CONFIG_FILE = os.path.expanduser("~/.combined_headsets.conf")
SERVICE_NAME = "combine-headsets.service"
COMBINED_SINK_NAME = "double_headsets_playback"
COMBINED_SOURCE_NAME = "double_headsets_mic_source"

def run_cmd(cmd):
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True)
    except FileNotFoundError:
        return 127, "", "no se encontró el comando '%s'" % cmd[0]
    return proc.returncode, proc.stdout, proc.stderr

def get_audio_devices():
    """Dispositivos según pactl. Lanza AudioError con la causa real
    (falta pactl, servidor caído...) en vez de devolver listas vacías
    que se diagnosticaban como 'no hay dispositivos'."""
    sinks = pactl_json(['list', 'sinks'])
    sources = pactl_json(['list', 'sources'])
    return sinks, sources

def filter_devices(sinks, sources):
    physical_sinks = []
    for s in sinks:
        name = s.get('name', '')
        props = s.get('properties', {})
        is_virtual = props.get('node.virtual') == 'true' or 'double_headsets' in name or 'mic_doble' in name
        if not is_virtual and not name.endswith('.monitor'):
            desc = props.get('device.description') or s.get('description') or name
            physical_sinks.append({'name': name, 'desc': desc})

    physical_sources = []
    for src in sources:
        name = src.get('name', '')
        props = src.get('properties', {})
        is_virtual = props.get('node.virtual') == 'true' or 'double_headsets' in name or 'mic_doble' in name
        if not is_virtual and not name.endswith('.monitor'):
            desc = props.get('device.description') or src.get('description') or name
            physical_sources.append({'name': name, 'desc': desc})

    return physical_sinks, physical_sources

def read_current_config():
    """Selección guardada (formato nuevo o antiguo). Si la config está
    corrupta se avisa en vez de fingir que no había nada seleccionado."""
    if not os.path.exists(CONFIG_FILE):
        return set(), set()
    with open(CONFIG_FILE, 'r') as f:
        sinks, sources = parse_config(f.read())
    return set(sinks), set(sources)

def apply_selection(selected_sinks, selected_sources):
    """Escribe la config y aplica el cambio verificando el resultado.
    Devuelve (ok, mensaje); nunca declara éxito sin comprobar."""
    try:
        content = format_config(selected_sinks, selected_sources)
    except ValueError as e:
        return False, "Configuración no válida: %s" % e
    try:
        with open(CONFIG_FILE, 'w') as f:
            f.write(content)
    except OSError as e:
        return False, "Error al escribir la configuración en %s: %s" % (CONFIG_FILE, e)

    if not selected_sinks and not selected_sources:
        ret, _, err = run_cmd(['systemctl', '--user', 'stop', SERVICE_NAME])
        if ret != 0:
            return False, ("Configuración guardada sin dispositivos, pero no se "
                           "pudo detener el servicio: %s" % err.strip())
        return True, "Combinación desactivada."

    ret, _, err = run_cmd(['systemctl', '--user', 'restart', SERVICE_NAME])
    if ret != 0:
        hint = ""
        if 'not found' in err.lower() or 'no such' in err.lower():
            hint = " ¿Has ejecutado ./install.sh?"
        return False, ("Configuración guardada, pero el servicio no arrancó: %s%s "
                       "Revisa: journalctl --user -u %s"
                       % (err.strip(), hint, SERVICE_NAME))

    # Verificar: servicio activo y dispositivos combinados presentes.
    ret, out, _ = run_cmd(['systemctl', '--user', 'is-active', SERVICE_NAME])
    if ret != 0 or out.strip() != 'active':
        return False, ("El servicio no quedó activo (estado: %s). "
                       "Revisa: journalctl --user -u %s"
                       % (out.strip() or 'desconocido', SERVICE_NAME))
    try:
        if selected_sinks and COMBINED_SINK_NAME not in list_device_names('sink'):
            return False, ("El servicio arrancó pero la salida combinada no "
                           "aparece en pactl. Revisa: journalctl --user -u %s"
                           % SERVICE_NAME)
        if selected_sources and COMBINED_SOURCE_NAME not in list_device_names('source'):
            return False, ("El servicio arrancó pero el micrófono combinado no "
                           "aparece en pactl. Revisa: journalctl --user -u %s"
                           % SERVICE_NAME)
    except AudioError as e:
        return False, "No se pudo verificar el resultado: %s" % e
    return True, "¡Combinación de dispositivos de audio aplicada!"

def get_key(timeout=0.1):
    fd = sys.stdin.fileno()
    old_settings = termios.tcgetattr(fd)
    try:
        tty.setraw(fd)
        # Esperar hasta 'timeout' segundos a ver si hay datos en stdin
        r, _, _ = select.select([sys.stdin], [], [], timeout)
        if r:
            # Usar os.read para evitar el buffering interno de Python
            b = os.read(fd, 1)
            if b == b'\x1b':
                # Esperar hasta 50ms por la secuencia de la flecha
                r2, _, _ = select.select([sys.stdin], [], [], 0.05)
                if r2:
                    seq = os.read(fd, 2)
                    if seq in (b'[A', b'OA'): return 'up'
                    elif seq in (b'[B', b'OB'): return 'down'
                    elif seq in (b'[C', b'OC'): return 'right'
                    elif seq in (b'[D', b'OD'): return 'left'
                return 'esc'
            elif b == b' ': return 'space'
            elif b in (b'\r', b'\n'): return 'enter'
            elif b in (b'q', b'Q'): return 'quit'
            # ctrl-c
            elif b == b'\x03': return 'quit'
            return b.decode('utf-8', errors='ignore')
        return None
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old_settings)

def get_equalizer_frame(step):
    import math
    chars = [" ", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
    
    # 3 barras a cada lado animadas por ondas sinusoidales
    l1 = chars[int((math.sin(step * 0.4) + 1.0) * 3.5)]
    l2 = chars[int((math.sin(step * 0.6 + 1.2) + 1.0) * 3.5)]
    l3 = chars[int((math.sin(step * 0.8 + 2.4) + 1.0) * 3.5)]
    
    r1 = chars[int((math.sin(step * 0.8 + 2.4) + 1.0) * 3.5)]
    r2 = chars[int((math.sin(step * 0.6 + 1.2) + 1.0) * 3.5)]
    r3 = chars[int((math.sin(step * 0.4) + 1.0) * 3.5)]
    
    return f"{l1}{l2}{l3}", f"{r3}{r2}{r1}"

def render(items, current_idx, selected_sinks, selected_sources, step, eq_frame):
    # Colores ANSI locales
    CYAN = "\033[1;36m"
    GREEN = "\033[1;32m"
    YELLOW = "\033[1;33m"
    BLUE = "\033[1;34m"
    MAGENTA = "\033[1;35m"
    RED = "\033[1;31m"
    DIM = "\033[90m"
    BOLD = "\033[1m"
    RESET = "\033[0m"

    border_colors = [CYAN, BLUE, MAGENTA, RED, YELLOW, GREEN]
    # Cambiar de color cada 2 frames (200ms) para un efecto suave
    b_color = border_colors[(step // 2) % len(border_colors)]

    # Mover al origen (0,0) sin borrar pantalla completa (cero parpadeo)
    sys.stdout.write("\033[H")
    
    eq_left, eq_right = eq_frame
    
    # Generar línea divisoria animada (flujo de luz deslizante)
    div_pattern = "──┈┈──┈┈"
    div_shift = step % len(div_pattern)
    div_line = (div_pattern * 10)[div_shift:div_shift+40]
    animated_divider = f"  {DIM}{div_line}{RESET}"
    
    # end="\033[K\n" limpia la línea de residuos anteriores sin parpadear
    print(f"  {b_color}┌────────────────────────────────────────┐{RESET}", end="\033[K\n")
    print(f"  {b_color}│ {RESET}{CYAN}{eq_left}{RESET}           {BOLD}AfterWave{RESET}            {CYAN}{eq_right}{RESET} {b_color}│{RESET}", end="\033[K\n")
    print(f"  {b_color}└────────────────────────────────────────┘{RESET}", end="\033[K\n")
    print("", end="\033[K\n")

    has_printed_sink_header = False
    has_printed_source_header = False

    for idx, item in enumerate(items):
        if item['type'] == 'divider':
            continue

        if item['type'] == 'sink' and not has_printed_sink_header:
            print(f"  {BOLD}🔊 DISPOSITIVOS DE ESCUCHA (SALIDA){RESET}", end="\033[K\n")
            print(animated_divider, end="\033[K\n")
            has_printed_sink_header = True

        elif item['type'] == 'source' and not has_printed_source_header:
            print("", end="\033[K\n")
            print(f"  {BOLD}🎙️ DISPOSITIVOS DE HABLA (ENTRADA){RESET}", end="\033[K\n")
            print(animated_divider, end="\033[K\n")
            has_printed_source_header = True

        # Determinar si está seleccionado
        is_selected = False
        if item['type'] == 'sink':
            is_selected = item['name'] in selected_sinks
        elif item['type'] == 'source':
            is_selected = item['name'] in selected_sources

        # Casilla de verificación
        chk = f"{GREEN}[X]{RESET}" if is_selected else f"{DIM}[ ]{RESET}"
        
        # Dibujar cursor e item
        if idx == current_idx:
            # El cursor respira lateralmente: " ➜" o "➜ " para dar sensación de pulso
            cursor_frames = [f" {CYAN}➜{RESET}", f"{CYAN}➜{RESET} "]
            indicator = cursor_frames[step % len(cursor_frames)]
            print(f"  {indicator} {chk} {BOLD}{CYAN}{item['desc']}{RESET}", end="\033[K\n")
        else:
            print(f"     {chk} {item['desc']}", end="\033[K\n")

    print("", end="\033[K\n")
    print(animated_divider, end="\033[K\n")
    print(f"  {BOLD}Controles:{RESET}", end="\033[K\n")
    print(f"    {CYAN}▲/▼{RESET} Moverse  |  {CYAN}Espacio{RESET} Seleccionar  |  {GREEN}Enter{RESET} Aplicar  |  {RED}Q/Esc{RESET} Salir", end="\033[K\n")
    print(animated_divider, end="\033[K\n")
    sys.stdout.flush()

def main():
    # Colores locales para mensajes de finalización
    GREEN = "\033[1;32m"
    BLUE = "\033[1;34m"
    RED = "\033[1;31m"
    YELLOW = "\033[1;33m"
    RESET = "\033[0m"

    if not sys.stdin.isatty():
        print(f"{RED}El selector necesita un terminal interactivo.{RESET}")
        return 1

    # Ocultar cursor del terminal para la interfaz
    sys.stdout.write("\033[?25l")
    sys.stdout.flush()

    exit_code = 0
    try:
        try:
            sinks, sources = get_audio_devices()
            selected_sinks, selected_sources = read_current_config()
        except AudioError as e:
            print(f"{RED}Error de audio: {e}{RESET}")
            return 1
        except (OSError, ValueError) as e:
            print(f"{RED}Error leyendo la configuración actual ({CONFIG_FILE}): {e}{RESET}")
            return 1
        physical_sinks, physical_sources = filter_devices(sinks, sources)

        if not physical_sinks and not physical_sources \
                and not selected_sinks and not selected_sources:
            print(f"{RED}No se encontraron dispositivos de audio físicos conectados.{RESET}")
            return 1

        # Construir lista plana de elementos para la interfaz. Los
        # dispositivos seleccionados pero desconectados se muestran
        # marcados para poder deseleccionarlos (antes quedaban
        # seleccionados para siempre, invisibles).
        items = []
        present_sinks = {s['name'] for s in physical_sinks}
        present_sources = {s['name'] for s in physical_sources}
        for s in physical_sinks:
            items.append({
                'type': 'sink',
                'name': s['name'],
                'desc': s['desc']
            })
        for name in sorted(selected_sinks - present_sinks):
            items.append({
                'type': 'sink',
                'name': name,
                'desc': f"{name} (desconectado)"
            })
        if (physical_sinks or selected_sinks) and (physical_sources or selected_sources):
            items.append({
                'type': 'divider'
            })
        for src in physical_sources:
            items.append({
                'type': 'source',
                'name': src['name'],
                'desc': src['desc']
            })
        for name in sorted(selected_sources - present_sources):
            items.append({
                'type': 'source',
                'name': name,
                'desc': f"{name} (desconectado)"
            })

        current_idx = 0
        if items and items[current_idx]['type'] == 'divider':
            current_idx = 1

        # Limpiar pantalla una sola vez al inicio
        sys.stdout.write("\033[H\033[2J")
        sys.stdout.flush()

        step = 0
        # Loop de navegación interactiva
        while True:
            eq_left, eq_right = get_equalizer_frame(step)
            render(items, current_idx, selected_sinks, selected_sources, step, (eq_left, eq_right))
            
            # Non-blocking key read con 100ms de timeout para animar el ecualizador y colores
            key = get_key(0.1)

            if key is None:
                step += 1
                continue

            if key == 'quit' or key == 'esc':
                sys.stdout.write("\033[H\033[2J")
                print(f"{YELLOW}Selección cancelada. No se han aplicado cambios.{RESET}")
                break

            elif key == 'up':
                current_idx = (current_idx - 1) % len(items)
                if items[current_idx]['type'] == 'divider':
                    current_idx = (current_idx - 1) % len(items)

            elif key == 'down':
                current_idx = (current_idx + 1) % len(items)
                if items[current_idx]['type'] == 'divider':
                    current_idx = (current_idx + 1) % len(items)

            elif key == 'space':
                item = items[current_idx]
                if item['type'] == 'sink':
                    if item['name'] in selected_sinks:
                        selected_sinks.remove(item['name'])
                    else:
                        selected_sinks.add(item['name'])
                elif item['type'] == 'source':
                    if item['name'] in selected_sources:
                        selected_sources.remove(item['name'])
                    else:
                        selected_sources.add(item['name'])

            elif key == 'enter':
                sys.stdout.write("\033[H\033[2J")
                print(f"{BLUE}Aplicando configuración...{RESET}")
                ok, message = apply_selection(selected_sinks, selected_sources)
                if ok:
                    print(f"{GREEN}✔ {message}{RESET}")
                else:
                    print(f"{RED}✗ {message}{RESET}")
                    exit_code = 1
                break
            
            # Incrementar el paso de animación con cada tecla pulsada también
            step += 1
    finally:
        # Asegurarse de volver a mostrar el cursor al salir
        sys.stdout.write("\033[?25h")
        sys.stdout.flush()
    return exit_code

if __name__ == "__main__":
    sys.exit(main())
