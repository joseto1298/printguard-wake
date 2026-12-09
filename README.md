# printguard-wake

Despierta el M93p (Proxmox) y arranca el LXC de PrintGuard cuando empieza una
Klipper, y lo **apaga** cuando la impresora se apaga. Sin systemd, sin `sudo` y
sin retrasar el arranque.

```
Klipper arranca (sistema_inicio_total)          Klipper va a apagarse (M81)
  └─ _PRINTGUARD_WAKE                             └─ _PRINTGUARD_STOP
       └─ printguard_wake.sh  (vuelve al instante)     └─ printguard_stop.sh --wait (espera)
            ├─ ¿PrintGuard responde?  → fin               ├─ ¿está imprimiendo? → fin
            ├─ ¿host Proxmox responde? → pct start        └─ pct shutdown <LXC> y espera el health
            └─ si no → Wake-on-LAN → esperar → pct start
```

La impresión no espera: el wake se separa en segundo plano. El stop, en cambio,
se ejecuta **síncrono** (`--wait`) porque M81 apaga `klipper.service` y con él
todo su *cgroup*; un hijo separado moriría antes de que el LXC termine de
apagarse. El apagado de la impresora se retrasa lo que tarde PrintGuard (unos
20 s; tope 90 s). Cada script deja su registro junto a sí mismo
(`~/printguard-wake/printguard-wake.log` y `printguard-stop.log`).

## Requisitos

- **Proxmox** con el LXC de PrintGuard en `onboot: 1` (y, si el LXC está en HA,
  los comandos `pct start/shutdown` se reenvían solos al stack HA).
- **Docker** dentro del LXC con `restart: unless-stopped`.
- **Wake-on-LAN** activado en la BIOS del M93p y en su NIC.
- Dos claves SSH desde la Pi al host Proxmox: una solo para `pct status/start` y
  otra solo para `pct shutdown`.
- `curl`, `ping`, `ssh`, `python3` en la Pi.

Si el host está siempre encendido, el WOL nunca se usa; el script solo arranca
el LXC si hace falta.

El script es para **bash**, sin `sudo`:

```bash
~/printguard-wake/printguard_wake.sh          # correcto
sh ~/printguard-wake/printguard_wake.sh       # funciona: se reejecuta con bash
sudo ~/printguard-wake/printguard_wake.sh     # error: deja ficheros de root en $HOME
```

No lo lances con `sudo`: la clave y el log son del usuario `pi`, y root dejaría
`printguard-wake.log` sin permiso de escritura para el usuario.

## Instalación

```bash
git clone https://github.com/joseto1298/printguard-wake.git ~/printguard-wake
cd ~/printguard-wake
./install.sh
```

El instalador:

- Pregunta la URL de salud, IP del host, ID del LXC, MAC, broadcast, clave SSH y espera.
- Escribe `~/printguard-wake/printguard-wake.env` con permisos `600`.
- Deja `printguard_wake.sh` en el repo, sin copiarlo a `$HOME`.
- Crea la clave SSH si no existe y muestra el `ssh-copy-id`.
- Añade a Klipper el `gcode_shell_command`, la macro `_PRINTGUARD_WAKE` y la llamada en `sistema_inicio_total`.
- Añade el bloque `[update_manager printguard-wake]` a `moonraker.conf`.
- Hace copia previa de cada archivo en `~/config_backups/printguard-wake-install-<fecha>/`.

Opciones:

```bash
./install.sh --no-klipper    # no toca las macros
./install.sh --no-moonraker  # no toca moonraker.conf
```

Si no hay terminal interactiva, copia el `.env.example` y tendrás que editarlo a mano.
No toca systemd, `sudo` ni sudoers.

Edita:

```bash
nano ~/printguard-wake/printguard-wake.env
```

```bash
PRINTGUARD_HEALTH=http://192.168.20.202:8000/api/health
PROXMOX_HOST=192.168.20.200
PROXMOX_USER=root
PROXMOX_LXC=102
PROXMOX_MAC=AA:BB:CC:DD:EE:FF
WOL_BROADCAST=192.168.20.255
SSH_KEY=/home/pi/.ssh/printguard_wake
WAIT_SECONDS=180
```

## Clave SSH

La clave se usa **solo para arrancar el LXC**. El instalador la crea si no
existe y pregunta si quieres restringirla; lo recomendable es que sí.

> Para apagarlo hace falta una **segunda** clave (`printguard_sleep`), con su
> propia línea restringida. Está en la sección [Apagar PrintGuard](#apagar-printguard).

> **El ID no es la IP.** `192.168.20.202` es la dirección del LXC; su VMID se
> obtiene con `pct list` en el host. Los ejemplos usan `102`: cámbialo por el
> tuyo. Si el ID no existe, `pct` responde
> `Configuration file 'nodes/lenovo-proxmox/lxc/102.conf' does not exist`.

### 1. Crear la clave

```bash
ssh-keygen -t ed25519 -f ~/.ssh/printguard_wake -N "" -C "printguard-wake"
```

Quedan dos archivos:

```
~/.ssh/printguard_wake       privada   (nunca se comparte)
~/.ssh/printguard_wake.pub   pública   (esta se exporta)
```

### 2. Exportar la línea restringida

Sustituye `102` si tu VMID es otro:

```bash
PUB=$(cat ~/.ssh/printguard_wake.pub)
cat > ~/printguard_wake_authorized_key.txt <<EOF
command="/usr/sbin/pct status 102 | grep -q running || /usr/sbin/pct start 102",restrict ${PUB}
EOF
```

El archivo contiene exactamente:

```text
command="/usr/sbin/pct status 102 | grep -q running || /usr/sbin/pct start 102",restrict ssh-ed25519 AAAA... printguard-wake
```

### 3. Llevarla al host Proxmox

```bash
scp ~/printguard_wake_authorized_key.txt root@192.168.20.200:/tmp/
```

En Proxmox:

```bash
mkdir -p /root/.ssh
chmod 700 /root/.ssh
cat /tmp/printguard_wake_authorized_key.txt >> /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
rm /tmp/printguard_wake_authorized_key.txt
```

Si ya hay otras claves, esto **añade** una línea y no toca las demás.

!!! danger "Solo cuenta la primera línea que coincide"
    OpenSSH usa la **primera** entrada de `authorized_keys` cuya clave coincida y
    descarta el resto. Si instalas el script dos veces con VMID distintos, la
    línea vieja sigue ganando y el `pct` apunta al contenedor equivocado.
    Antes de añadir la nueva, borra las anteriores de esta clave:

    ```bash
    grep -v 'printguard-wake$' /root/.ssh/authorized_keys > /tmp/ak \
      && cat /tmp/ak > /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
    ```

### 4. Verificar

```bash
ssh -i ~/.ssh/printguard_wake -o BatchMode=yes root@192.168.20.200
```

Debe ejecutar solo el `pct status/start` y salir. Si abre una shell, la
restricción no se aplicó.

### 5. Configurar el script

En `~/printguard-wake/printguard-wake.env`:

```bash
SSH_KEY=/home/pi/.ssh/printguard_wake
SSH_FORCED_COMMAND=1
```

Con `1`, el script no envía ningún comando por SSH: el `forced command` del
`authorized_keys` es lo único que puede ejecutar esa clave. No hay shell de root.

Con `SSH_FORCED_COMMAND=0`, la clave puede ejecutar cualquier cosa como root; solo
tiene sentido en una máquina de confianza.

### 6. Copia de la clave privada

```bash
install -m 600 ~/.ssh/printguard_wake /media/usb/printguard_wake
```

Nunca la subas a GitHub ni la dejes dentro del repo.

Si prefieres no usar root, crea un usuario en Proxmox con permiso para
`pct start` y ajusta `PROXMOX_USER`.

## Klipper

En `shell_command.cfg`:

```ini
[gcode_shell_command PRINTGUARD_WAKE]
command: /home/pi/printguard-wake/printguard_wake.sh
timeout: 5
verbose: False
```

En `Macros/other_functions.cfg`:

```ini
[gcode_macro _PRINTGUARD_WAKE]
description: "Despierta el M93p y PrintGuard si no están activos"
gcode:
    RUN_SHELL_COMMAND CMD=PRINTGUARD_WAKE
```

Y en `[delayed_gcode sistema_inicio_total]`, al principio de su `gcode:`:

```ini
[delayed_gcode sistema_inicio_total]
initial_duration: 2.0
gcode:
    _PRINTGUARD_WAKE
    RUN_SHELL_COMMAND CMD=SPOOLKLIPPER_RESTART
    ...
```

Así se despierta al arrancar Klipper, no en cada impresión.

`gcode_shell_command` vuelve en menos de un segundo porque el script se separa.
No hace falta `sudo` ni una unit de systemd.

Después: `FIRMWARE_RESTART`.

## Apagar PrintGuard

`printguard_stop.sh` es el reverso: cuando Klipper va a cortar la
alimentación, pide `pct shutdown <LXC>` (Proxmox lo reenvía al stack HA si el CT
está gestionado) y espera a que PrintGuard deje de responder. Escribe en
`printguard-stop.log` y comparte el mismo *lock* que el wake, así que encender y
apagar seguido no se pisan.

Klipper lo llama con `--wait` para que el script termine **antes** de `M81`:

```ini
# shell_command.cfg
[gcode_shell_command PRINTGUARD_STOP]
command: /home/pi/printguard-wake/printguard_stop.sh --wait
timeout: 150
verbose: False

# Macros/other_functions.cfg
[gcode_macro _PRINTGUARD_STOP]
description: "Apaga el CT de PrintGuard antes de cortar la alimentación"
gcode:
    RUN_SHELL_COMMAND CMD=PRINTGUARD_STOP

# Macros/power_management.cfg, en [delayed_gcode poweroff_safe_check]
    {% else %}
        _PRINTGUARD_STOP
        M81
    {% endif %}
```

El `--wait` no es opcional: el proceso nace dentro del *cgroup* de
`klipper.service`, y `M81` detiene ese servicio. Con el modo antiguo (separado
con `nohup`) el script moría al apagarse Klipper y el CT seguía encendido. Sin
argumentos sigue separándose, para lanzarlo a mano.

El `timeout` de 150 s cubre el `STOP_WAIT_SECONDS` de 90 s más el SSH. Si el
script no puede con su tarea (config o clave ausentes, PrintGuard aún responde),
lo anota en el log y **sale con 0**: el apagado de la impresora nunca se queda
bloqueado por PrintGuard.

Se engancha ahí a propósito: es la rama que ya ha comprobado que no hay
impresión en curso, que no hay error y que el hotend está por debajo de 50 °C.
Así el CT no se apaga si luego la impresora sigue encendida.

!!! warning "El botón APAGAR de Mainsail no ejecuta G-code"
    Ese botón llama a Moonraker directamente, así que PrintGuard sigue
    encendido. Para que se apague también, corta con `M81` (`POWER_OFF_SAFE`) o
    lanza `_PRINTGUARD_STOP` a mano.

### Segunda clave SSH

El stop usa su propia clave, `~/.ssh/printguard_sleep`, restringida a apagar y
nada más. En `/root/.ssh/authorized_keys` del Proxmox:

```
command="/usr/sbin/pct shutdown 102 --timeout 30",restrict ssh-ed25519 AAAA... printguard-stop
```

La clave del wake se queda como está (`pct status/start`): una no puede hacer el
trabajo de la otra. El script comprueba antes el estado de la impresora con
Moonraker y **no apaga PrintGuard si `print_stats` está en `printing` o
`paused`**; `FORCE=1` salta esa protección para pruebas.

## Pruebas

1. **PrintGuard ya arriba**: ejecuta el script; debe salir en menos de 3 s sin
   hacer nada.
   ```bash
   /home/pi/printguard-wake/printguard_wake.sh
   tail -5 ~/printguard-wake/printguard-wake.log
   ```
2. **LXC parado**:
   ```bash
   ssh -i ~/.ssh/printguard_wake root@HOST "pct stop 102"
   /home/pi/printguard-wake/printguard_wake.sh
   ```
   Debe arrancarlo y esperar a `api/health`.
3. **Host apagado**: apaga el M93p, ejecuta el script y comprueba el WOL.
4. **Impresión real**: lanza una pieza y revisa el log; PrintGuard debe estar
   arriba antes de la primera capa.
5. **Apagado** (sin imprimir):
   ```bash
   /home/pi/printguard-wake/printguard_stop.sh
   tail -5 ~/printguard-wake/printguard-stop.log
   curl -s -o /dev/null -w '%{http_code}\n' http://192.168.20.202:8000/api/health
   ```
   Debe pedir el shutdown y terminar con `PrintGuard is down`; el health deja de
   responder.
6. **Protección**: con una impresión en marcha, ejecuta el stop; debe salir con
   `printer is printing; not stopping PrintGuard` y no tocar el CT.
7. **Ciclo completo**: apaga la impresora (deja que `POWER_OFF_SAFE` corte),
   comprueba que el CT se apaga y enciéndela: `sistema_inicio_total` debe
   despertarlo otra vez.

## Actualizaciones con Moonraker

El repo incluye `moonraker-update-manager.cfg`. Para que Mainsail lo gestione:

1. Sube el repo a GitHub.
2. Clónalo en la Pi e instala:

   ```bash
   git clone https://github.com/joseto1298/printguard-wake.git ~/printguard-wake
   cd ~/printguard-wake
   ./install.sh
   ```

3. Copia el bloque de `moonraker-update-manager.cfg` en
   `~/printer_data/config/moonraker.conf`.
4. Reinicia Moonraker. Ojo: con `off_when_shutdown: True` el reinicio apaga la
   impresora.
5. En **Mainsail → Actualizaciones** aparecerá `printguard-wake`.

El script que se ejecuta es el del repo: `git pull` lo actualiza sin copiarlo a
`$HOME`.

No edites a mano la copia del repo: haz los cambios en el repositorio y actualiza.

## CT gestionado por HA

Si el LXC está bajo **High Availability** de Proxmox, `pct start` no arranca en
el acto: responde `Requesting HA start for CT <ID>` y el gestor HA lo levanta en
segundo plano. El script lo soporta porque después espera a `api/health`.

- `pct status` puede seguir diciendo `stopped` unos segundos; no es un fallo.
- Si HA tiene el recurso en error o deshabilitado, el CT no arranca y el script
  termina con `PrintGuard did not answer within 180s`.
- Para comprobarlo en el host: `ha-manager status` y `pct status <ID>`.

### `Bad substitution` y `[[: not found`

Lo estás ejecutando con `sh` (dash) en lugar de bash. Desde la versión del
2026-12-05 el script se reejecuta solo con bash, pero en copias antiguas hay que
llamarlo con `bash`:

```bash
bash ~/printguard-wake/printguard_wake.sh
```

### `printguard-wake: run it as the printer user`

El script se lanzó con `sudo`. Ejecútalo como `pi`; no necesita root y con root
el log y la clave quedan con dueño equivocado.

## Problemas

### `Configuration file 'nodes/<nodo>/lxc/202.conf' does not exist`

Caso real (2026-12-05). El log del script lo deja claro:

```text
2026-12-05 14:25:45 PrintGuard is down; target host 192.168.20.200
Configuration file 'nodes/lenovo-proxmox/lxc/202.conf' does not exist
2026-12-05 14:25:47 WARN: forced command failed for LXC 102
```

`202` es la **IP** de PrintGuard, no el VMID. En `/root/.ssh/authorized_keys`
había quedado una línea antigua con `pct start 202` para la misma clave; al ser
la primera coincidencia, OpenSSH ejecutaba esa y nunca llegaba a la de `102`.

Arreglo en el host Proxmox, dejando una sola línea por clave:

```bash
cp /root/.ssh/authorized_keys /root/.ssh/authorized_keys.bak-$(date +%F)
grep -n 'printguard-wake' /root/.ssh/authorized_keys   # ver duplicados
# quitar las líneas con 202 y los duplicados; dejar solo:
# command="/usr/sbin/pct status 102 | grep -q running || /usr/sbin/pct start 102",restrict ssh-ed25519 AAAA... printguard-wake
```

### `WARN: forced command failed for LXC <ID>`

El `forced command` devolvió error: VMID inexistente, `pct` sin permisos o clave
duplicada en `authorized_keys`. Ejecuta la línea a mano en el host para ver el
error real:

```bash
/usr/sbin/pct status 102 | grep -q running || /usr/sbin/pct start 102
```

## Limitaciones

- **Tiempo de arranque**: M93p + LXC + Docker puede tardar 1–2 minutos. La
  impresión ya habrá empezado y la detección entra tarde.
- **WOL**: no cruza VLANs ni subredes sin ayuda del router. Usa la dirección de
  broadcast de la propia subred.
- **Si PrintGuard no arranca**, la impresora sigue; solo se pierde la vigilancia.
- **Sin systemd** no hay reintento tras un fallo del script; se reintenta en la
  siguiente impresión.

## Registro

```bash
tail -f ~/printguard-wake/printguard-wake.log
```

Cada ejecución deja: comprobación inicial, WOL, arranque del LXC y espera final.

## Licencia

MIT. Ver [LICENSE](LICENSE).
