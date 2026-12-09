# rtw89-powersave-fix

Script de diagnóstico y reparación para Wi-Fi lento, alta latencia y pérdida de paquetes en Linux (tarjetas Realtek `rtw89` como `RTL8852CE` / `RTL8852BE`), causados por fallos en el modo de ahorro de energía (LPS / PCIe ASPM).

## ¿Qué pasa y por qué ocurre?

En Linux, **NetworkManager** y el driver **`rtw89`** del kernel activan por defecto el ahorro de energía Wi-Fi (`Power save: on`, *Low Power State* / LPS y PCIe ASPM L1/L1SS) para reducir consumo eléctrico.

Tras actualizaciones del kernel o de `linux-firmware`, o al interactuar con ciertos routers/repetidores y placas base, la tarjeta puede fallar al despertar del estado de bajo consumo entre paquetes. Cuando esto ocurre:

- El enlace mantiene buena señal (por ejemplo `-21 dBm`), pero el `tx bitrate` se desploma y se acumulan paquetes TX fallidos.
- Aparecen picos de latencia y pérdida de paquetes hacia el router.
- El kernel registra miles de errores en `journalctl -k`:
  - `firmware failed to ack for leaving ps mode`
  - `rtw89: failed to leave lps state`
  - `SER catches error: 0x4000`

### ¿Cómo se soluciona (sin tocar código C del kernel)?

No hace falta modificar ni recompilar el código C del driver `rtw89` en el kernel. El propio módulo del kernel expone parámetros oficiales (`disable_ps_mode`, `disable_aspm_l1`, `disable_aspm_l1ss`) para desactivar estos estados problemáticos de forma persistente mediante `/etc/modprobe.d/rtw89.conf`, junto con `powersave = 2` (desactivado) en NetworkManager. De esta forma, la configuración sobrevive a futuras actualizaciones del kernel.

## Requisitos

- Linux con `bash`, `iw`, `ip`, `ping`, `journalctl`
- `nmcli` (NetworkManager) para persistir `powersave` en la conexión activa
- `curl` (opcional, solo para `--speed`)
- Permisos `sudo` únicamente para `--apply` y `--revert`

## Uso

```bash
chmod +x fix-wifi.sh

# Diagnóstico completo (no requiere sudo)
./fix-wifi.sh --status

# Diagnóstico + prueba rápida de descarga (10 MB) y TTFB con curl
./fix-wifi.sh --status --speed

# Aplicar la reparación (requiere sudo)
./fix-wifi.sh --apply

# Revertir todos los cambios realizados por --apply (requiere sudo)
./fix-wifi.sh --revert
```

## ¿Qué hace `--apply`?

1. Si el driver activo es `rtw89*`, crea un respaldo (si existe) y escribe `/etc/modprobe.d/rtw89.conf` con:
   ```text
   options rtw89_core disable_ps_mode=Y
   options rtw89_pci disable_aspm_l1=Y disable_aspm_l1ss=Y
   ```
2. Desactiva `power_save` en la interfaz mediante `iw dev <interfaz> set power_save off`.
3. Configura `802-11-wireless.powersave 2` en la conexión activa de NetworkManager y la reactiva.
4. Muestra un diagnóstico antes y después; requiere reiniciar el equipo para que `/etc/modprobe.d/rtw89.conf` surta efecto en el kernel.

## Licencia

Distribuido bajo la licencia [MIT](LICENSE).
