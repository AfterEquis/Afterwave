# AfterWave 🔊🎙️

Un gestor interactivo y visual para combinar múltiples auriculares y micrófonos físicos en Linux usando **PipeWire** (o PulseAudio) y **systemd**.

Este proyecto te permite seleccionar qué dispositivos de salida (auriculares) y qué dispositivos de entrada (micrófonos) quieres usar al mismo tiempo, combinándolos en un único dispositivo virtual de escucha y de habla en tu sistema. Las aplicaciones que estén usando el dispositivo por defecto anterior se mueven al combinado; las que hayas puesto a propósito en otro dispositivo no se tocan.

---

## ✨ Características

- 🔍 **Detección dinámica:** Escanea automáticamente todas las entradas y salidas de audio físicas conectadas (sin configuraciones estáticas).
- 🖥️ **Interfaz interactiva en Terminal:**
  - **Ecualizador Dinámico:** Animación en tiempo real de barras de volumen en los laterales del título basada en ondas sinusoidales matemáticas.
  - **Efecto de Respiración:** El indicador `➜` realiza un movimiento suave simulando un latido lateral.
  - **Líneas divisorias animadas:** Efecto "flujo de luz" en movimiento continuo por los divisores de sección.
  - **Ciclo de Color:** El marco de la cabecera va cambiando de color de forma fluida (Arcoíris).
- ⚙️ **Servicio systemd en segundo plano:** Creado como un servicio de usuario (`systemd --user`) para que tu configuración combinada se active de forma automática al iniciar sesión.
- 🔀 **Redirección en caliente:** Mueve al dispositivo combinado las transmisiones activas (Spotify, Discord, navegadores, juegos, etc.) que estén en el dispositivo por defecto anterior —incluidas las capturas de micrófono—, sin reiniciar las aplicaciones. Las que estén en otro dispositivo a propósito se quedan donde están.
- 🛡️ **Limpieza segura:** Solo descarga los módulos que él mismo creó, verificando ID, nombre y argumentos contra `pactl list modules`. Nunca descarga por nombre genérico, así que los módulos de OBS, EasyEffects u otros scripts quedan intactos. Si el arranque falla a mitad, deshace lo creado.

---

## 🛠️ Requisitos

- **Sistema Operativo:** Linux
- **Servidor de Sonido:** PipeWire (con emulación PulseAudio instalada) o PulseAudio nativo.
- **Utilidad:** `pactl` reciente (con `get-default-sink` y salida JSON; el de PipeWire o PulseAudio ≥ 15), disponible en la mayoría de distribuciones como Fedora, Arch, Ubuntu o Manjaro.
- **Lenguaje:** Python 3 (sin dependencias externas, usa librerías estándar).

---

## 🚀 Instalación y Uso

1. **Clona este repositorio:**
   ```bash
   git clone https://github.com/AfterEquis/afterwave.git
   cd afterwave
   ```

2. **Ejecuta el script de instalación:**
   ```bash
   chmod +x install.sh
   ./install.sh
   ```
   *Esto comprueba los prerrequisitos, genera y habilita el servicio de systemd de tu usuario apuntando a los scripts de esta carpeta, y te ofrece abrir el selector. El servicio solo actúa al iniciar sesión si ya existe configuración, así que no falla en cada login antes de configurar nada.*

3. **Ejecuta el configurador** (si no lo abriste desde el instalador):
   ```bash
   ./bin/seleccionar_audio.py
   ```

---

## 🎮 Controles del Menú

- **Flechas `▲ / ▼`:** Navegar por la lista de dispositivos de entrada y salida.
- **Tecla `Espacio`:** Seleccionar/Deseleccionar (`[X]` o `[ ]`) el dispositivo enfocado.
- **Tecla `Enter`:** Guardar la configuración en tu archivo `~/.combined_headsets.conf` y aplicar la combinación de inmediato.
- **Teclas `Q` o `Esc`:** Salir del configurador sin aplicar cambios.

---

## 🔧 ¿Cómo funciona técnicamente?

El script crea y gestiona de manera dinámica varios módulos en PipeWire mediante la utilidad `pactl`:

### Entrada (Micrófonos)

```text
 [ Micrófono Físico 1 ] ──> (Loopback) ──┐
                                         ▼
 [ Micrófono Físico 2 ] ──> (Loopback) ──┼──> [ Bus de Mezcla Oculto ]
                                         │       (double_headsets_mic_bus)
 [ Micrófono Físico N ] ──> (Loopback) ──┘           │
                                                     ▼
                                              (Remap Source)
                                                     │
                                                     ▼
                                            [ Micrófono Combinado ]
                                            (Hablar-por-Ambos-Cascos)
                                                     │
                                                     ▼
                                            Aplicaciones: Discord, etc.
```

### Salida (Auriculares)

```text
 Reproducción del PC (Spotify, Juegos, etc.)
               │
               ▼
   [ Dispositivo Combinado ]
  (Escuchar-por-Ambos-Cascos)
               │
      ┌────────┴────────┐
      │ (Loopback)      │ (Loopback)
      ▼                 ▼
 [ Auricular 1 ]   [ Auricular 2 ]
```

1. **Salida Combinada:** Crea un dispositivo nulo virtual (`double_headsets_playback`) y carga un bucle de retorno (`module-loopback`) hacia cada uno de los auriculares que hayas seleccionado.
2. **Entrada Combinada:** Crea un bus de mezcla oculto (`double_headsets_mic_bus`), redirige la señal de tus micrófonos seleccionados hacia él, y luego remapea la salida del bus en un micrófono virtual (`double_headsets_mic_source`) visible por tus aplicaciones.

Cada módulo creado se registra al momento en `~/.combined_headsets.mods` con su ID, nombre y argumentos. Al detener, solo se descargan los módulos registrados cuya identidad sigue coincidiendo en `pactl list modules`; un registro de una sesión anterior de PipeWire/PulseAudio (IDs reasignados tras un reinicio) se descarta sin descargar nada. La configuración (`~/.combined_headsets.conf`) se parsea como texto, nunca se ejecuta.

---

## ⚠️ Limitaciones conocidas

- **Si PipeWire/PulseAudio se reinicia en caliente, la combinación se pierde** hasta que el servicio se reinicie (`systemctl --user restart combine-headsets`) o vuelvas a iniciar sesión. Los registros de la sesión anterior se descartan de forma segura, sin descargar módulos ajenos.
- **Los dispositivos configurados deben existir al arrancar.** El arranque espera unos segundos por si un USB/Bluetooth tarda, pero si un dispositivo seleccionado no aparece, no se combina nada y el error lo nombra. Si al detener falta el dispositivo por defecto anterior, se avisa y tendrás que elegir otro manualmente.
- **Solo se mueven las transmisiones del dispositivo por defecto anterior** (y de vuelta, las del combinado). Una aplicación fijada a otro dispositivo no se arrastra; si quieres que entre en la combinación, muévela tú al combinado.
- **Latencia:** los loopbacks piden `latency_msec=1`, optimista para Bluetooth; con auriculares BT puede haber cortes o desincronización entre dispositivos.
- **Si se pierde el registro de módulos** (`~/.combined_headsets.mods`) con la combinación activa, `stop` no descarga nada que no pueda identificar como propio. Tendrás que revisar `pactl list modules | grep double_headsets` y descargar esos IDs a mano.
- La interfaz del selector está en español y no hace scroll: con muchísimos dispositivos la lista puede desbordar el terminal.

## 🩺 Solución de problemas

- **«No se encontró el comando pactl»:** instala la compatibilidad PulseAudio de PipeWire (`pipewire-pulse` / `pulseaudio-utils` según tu distribución) y comprueba que `pactl info` responde.
- **El servicio no hace nada al iniciar sesión:** sin `~/.combined_headsets.conf` se salta a propósito. Ejecuta el selector y aplica una selección. Estado y errores: `systemctl --user status combine-headsets` y `journalctl --user -u combine-headsets`.
- **«Dispositivos configurados no encontrados»:** conecta el dispositivo o vuelve a ejecutar el selector; los seleccionados pero desconectados aparecen marcados como «(desconectado)» para poder quitarlos.
- **Tras detener, la salida por defecto no es la de antes:** el dispositivo anterior no existía en ese momento; el mensaje lo dice y el registro se conserva para reintentar. Elige la salida en tu panel de sonido.
- **Quedan dispositivos `double_headsets_*` tras un reinicio de PipeWire:** reinicia el servicio (`systemctl --user restart combine-headsets`); la limpieza verificada se encarga del resto.

---

## 🧪 Tests

```bash
./tests/run_tests.sh
```

Usan stubs de `pactl` y `systemctl` con HOME temporal: no tocan tu audio ni tu systemd.

---

## 🧹 Desinstalación

Si deseas eliminar el configurador de tu sistema, puedes ejecutar el desinstalador:
```bash
chmod +x uninstall.sh
./uninstall.sh
```
*Esto detiene la combinación (descargando solo los módulos propios verificados y restaurando tus dispositivos por defecto), deshabilita y elimina el servicio, y borra la configuración y los registros de tu directorio de inicio. Si algo no se puede limpiar, lo dice, conserva el registro necesario para reintentar y sale con código de error. Los archivos de este repositorio no se borran; elimínalos tú si quieres.*

---

## 📄 Licencia

Pendiente de decidir: este repositorio aún no declara una licencia, así que por defecto se aplican todos los derechos reservados.
