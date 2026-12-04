# printguard-wake

Despierta el M93p (Proxmox) y arranca el LXC de PrintGuard cuando empieza una
impresión. Sin systemd, sin `sudo` y sin bloquear `START_PRINT`.

```
START_PRINT
  └─ _PRINTGUARD_WAKE
       └─ /home/pi/printguard_wake.sh   (vuelve al instante)
            ├─ ¿PrintGuard responde?  → fin
            ├─ ¿host Proxmox responde? → pct start <LXC>
            └─ si no → Wake-on-LAN → esperar → pct start
```

La impresión no espera: el script se separa en segundo plano y deja su registro
junto al propio script (`~/printguard-wake.log` si está instalado en `/home/pi`).

## Requisitos

- **Proxmox** con el LXC de PrintGuard en `onboot: 1`.
- **Docker** dentro del LXC con `restart: unless-stopped`.
- **Wake-on-LAN** activado en la BIOS del M93p y en su NIC.
- Clave SSH desde la Pi al host Proxmox (solo para `pct start`).
- `curl`, `ping`, `ssh`, `python3` en la Pi.

Si el host está siempre encendido, el WOL nunca se usa; el script solo arranca
el LXC si hace falta.

## Instalación

```bash
git clone https://github.com/joseto1298/printguard-wake.git ~/printguard-wake
cd ~/printguard-wake
./install.sh
```

El instalador:

- Pregunta la URL de salud, IP del host, ID del LXC, MAC, broadcast, clave SSH y espera.
- Escribe `~/printguard-wake.env` con permisos `600`.
- Copia `printguard_wake.sh` a `$HOME`.
- Crea la clave SSH si no existe y muestra el `ssh-copy-id`.
- Añade a Klipper el `gcode_shell_command`, la macro `_PRINTGUARD_WAKE` y la llamada al inicio de `START_PRINT`.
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
nano ~/printguard-wake.env
```

```bash
PRINTGUARD_HEALTH=http://192.168.20.202:8000/api/health
PROXMOX_HOST=192.168.20.100
PROXMOX_USER=root
PROXMOX_LXC=202
PROXMOX_MAC=AA:BB:CC:DD:EE:FF
WOL_BROADCAST=192.168.20.255
SSH_KEY=/home/pi/.ssh/printguard_wake
WAIT_SECONDS=180
```

## Clave SSH

La clave se usa **solo para arrancar el LXC**. El instalador la crea si no
existe y pregunta si quieres restringirla; lo recomendable es que sí.

```bash
ssh-keygen -t ed25519 -f ~/.ssh/printguard_wake -N ""
ssh-copy-id -i ~/.ssh/printguard_wake.pub root@192.168.20.100
```

Después, en el host Proxmox, edita `/root/.ssh/authorized_keys` y deja la línea
así:

```text
command="/usr/sbin/pct status 202 | grep -q running || /usr/sbin/pct start 202",restrict ssh-ed25519 AAAA... printguard-wake
```

Y en `~/printguard-wake.env`:

```bash
SSH_FORCED_COMMAND=1
```

Con `1`, el script no envía ningún comando por SSH: el `forced command` del
`authorized_keys` es lo único que puede ejecutar esa clave. No hay shell de root.

Con `SSH_FORCED_COMMAND=0`, la clave puede ejecutar cualquier cosa como root; solo
tiene sentido en una máquina de confianza.

Si prefieres no usar root, crea un usuario en Proxmox con permiso para
`pct start` y ajusta `PROXMOX_USER`.

## Klipper

En `shell_command.cfg`:

```ini
[gcode_shell_command PRINTGUARD_WAKE]
command: /home/pi/printguard_wake.sh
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

Y al principio de `START_PRINT`, antes de `_START_VALIDATE`:

```ini
[gcode_macro START_PRINT]
gcode:
    _PRINTGUARD_WAKE
    {% set actual_diameter = ... %}
```

`gcode_shell_command` vuelve en menos de un segundo porque el script se separa.
No hace falta `sudo` ni una unit de systemd.

Después: `FIRMWARE_RESTART`.

## Pruebas

1. **PrintGuard ya arriba**: ejecuta el script; debe salir en menos de 3 s sin
   hacer nada.
   ```bash
   /home/pi/printguard_wake.sh
   tail -5 ~/printguard-wake.log
   ```
2. **LXC parado**:
   ```bash
   ssh -i ~/.ssh/printguard_wake root@HOST "pct stop 202"
   /home/pi/printguard_wake.sh
   ```
   Debe arrancarlo y esperar a `api/health`.
3. **Host apagado**: apaga el M93p, ejecuta el script y comprueba el WOL.
4. **Impresión real**: lanza una pieza y revisa el log; PrintGuard debe estar
   arriba antes de la primera capa.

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

`install_script: install.sh` vuelve a copiar el script a `$HOME` después de cada
actualización. No edites la copia instalada: cambia el repo y actualiza.

No edites `~/printguard_wake.sh`: los cambios van al repo y se copian a mano.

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
tail -f ~/printguard-wake.log
```

Cada ejecución deja: comprobación inicial, WOL, arranque del LXC y espera final.

## Licencia

MIT. Ver [LICENSE](LICENSE).
