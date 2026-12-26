# Pescador Yserver en GitHub Actions (sin rex)

Corre aunque rex esté dormida o apagada. Desde el 2026-12-26 cada
corrida que arranca pesca ~5 h 40 min: ciclos de AD-1 → AD-2 → AD-3
cada ~10 min dentro de la misma corrida. (Antes era un intento por
corrida con cron cada 10 min, pero GitHub botaba casi todos los
schedules: 16 corridas en ~3.5 días.)

## Archivos

- `fish-once.sh` — el pescador (ciclos de 3 AD con reintentos). Lo corre el workflow.
- `.github/workflows/fish.yml` — el workflow. Cron cada 10 min para
  que siempre haya una corrida en cola; cada corrida pesca ~5 h 40 min.

## Activar (una sola vez)

1. Crea un repo **público** en GitHub (p. ej. `yserver-fisher`) y sube estos
   dos archivos tal cual. Público porque ahí los minutos de Actions son
   gratis e ilimitados; en privado, cada 10 min se pasa de los 2000
   min/mes gratis (ahí habría que poner `*/15 * * * *` en el cron).
2. En el repo: Settings → Secrets and variables → Actions → New secret.
   Crea estos 5 secretos (los 4 primeros se copian de `~/.oci/config`
   de rex y de la llave privada de la API key; NADA de esto se pega
   en ningún chat):
   - `OCI_TENANCY` — el `tenancy=` de `~/.oci/config`
   - `OCI_USER` — el `user=` de `~/.oci/config`
   - `OCI_FINGERPRINT` — el `fingerprint=` de `~/.oci/config`
   - `OCI_PRIVATE_KEY` — el contenido COMPLETO del archivo `.pem` de
     la API key (empieza con `-----BEGIN PRIVATE KEY-----`), con sus
     saltos de línea tal cual
   - `Yserver_SSH_PUB` — el contenido de `~/yserver-ssh/yserver.pub`
     de rex (una sola línea que empieza con `ssh-ed25519`). Es la llave
     PÚBLICA: con ella el Yserver creado acepta la privada que ya está
     en rex. Si se crea con otra llave, en rex no se podría entrar.
3. En Actions → Yserver fisher → Run workflow, corre una vez a mano
   para probar. Queda pescando en ciclos; el resumen de la corrida
   dice si pescó o cuántos intentos hizo sin capacidad.
4. **Para el pescador de rex antes de activar este.** Dos pescadores
   con la misma cuenta = Too Many Requests. En rex: `pkill -f yserver-retry.sh`
   (o cierra su terminal/tmux) y verifica que no sigue: `pgrep -af yserver-retry`.

## Cómo saber si pescó

En Actions, el resumen de la corrida que pesque dirá `🎣 ¡CREADA!
Yserver en AD-... — IP publica: ...` (visible sin abrir el log).
Esa IP es la del server. Entra desde rex con la
llave de siempre: `ssh -i ~/yserver-ssh/yserver ubuntu@<IP>`.

## Volver a rex

Si quieres volver: pausa o borra el workflow (Actions → Yserver fisher →
⋯ → Disable workflow) y relanza el de rex. Nunca los dos a la vez.
