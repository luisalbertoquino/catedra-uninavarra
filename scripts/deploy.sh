#!/usr/bin/env bash
# Actualiza el servidor con la última versión de GitHub.
# Uso (desde la carpeta del proyecto):  bash scripts/deploy.sh
# Variables opcionales: PHP_BIN (por defecto "php"), WEB_USER (por defecto "www-data", usuario con el que corre lsphp en el servidor),
#                       SKIP_BACKUP=1 para no copiar la base de datos, KEEP_BACKUPS (por defecto 10)
set -euo pipefail

PHP_BIN="${PHP_BIN:-php}"
WEB_USER="${WEB_USER:-www-data}"
WEB_GROUP="${WEB_GROUP:-www-data}"
KEEP_BACKUPS="${KEEP_BACKUPS:-10}"
cd "$(dirname "$0")/.."

trap 'echo "✖ El despliegue falló. El sitio sigue en mantenimiento: revisa el error de arriba y, cuando esté resuelto, vuelve a ejecutar este script (o \"$PHP_BIN artisan up\")." >&2' ERR

echo "→ Verificando PHP"
if ! $PHP_BIN -r 'exit(version_compare(PHP_VERSION, "8.3.0", ">=") ? 0 : 1);'; then
    echo "✖ Se necesita PHP 8.3 o superior (hay $($PHP_BIN -r 'echo PHP_VERSION;')). No se cambió nada." >&2
    trap - ERR
    exit 1
fi

echo "→ Modo mantenimiento"
$PHP_BIN artisan down --retry=30 || true

if [ "${SKIP_BACKUP:-0}" != "1" ]; then
    echo "→ Copia de seguridad de la base de datos"
    DUMP_BIN="$(command -v mariadb-dump || command -v mysqldump || true)"
    if [ -z "$DUMP_BIN" ]; then
        echo "✖ No se encontró mysqldump. Instálalo o ejecuta con SKIP_BACKUP=1 si ya tienes una copia." >&2
        exit 1
    fi
    mkdir -p storage/backups
    chmod 700 storage/backups
    CNF="$(mktemp)"
    chmod 600 "$CNF"
    # Lee la conexión desde la configuración de Laravel (así no se escribe la clave en la línea de comandos)
    DB_NAME="$($PHP_BIN -r '
        require "vendor/autoload.php";
        $app = require "bootstrap/app.php";
        $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
        $c = config("database.connections.".config("database.default"));
        file_put_contents($argv[1], "[client]\nhost=\"{$c["host"]}\"\nport=\"{$c["port"]}\"\nuser=\"{$c["username"]}\"\npassword=\"{$c["password"]}\"\n");
        echo $c["database"];' "$CNF")"
    BACKUP="storage/backups/${DB_NAME}-$(date +%Y%m%d-%H%M%S).sql.gz"
    "$DUMP_BIN" --defaults-extra-file="$CNF" --single-transaction --routines --triggers "$DB_NAME" | gzip > "$BACKUP"
    rm -f "$CNF"
    chmod 600 "$BACKUP"
    echo "  Copia guardada en $BACKUP"
    # Conserva solo las últimas copias
    ls -1t storage/backups/*.sql.gz 2>/dev/null | tail -n +"$((KEEP_BACKUPS + 1))" | xargs -r rm -f
fi

echo "→ Descargando cambios"
git pull --ff-only

echo "→ Dependencias PHP"
composer install --no-dev --no-interaction --prefer-dist --optimize-autoloader

echo "→ Migraciones"
$PHP_BIN artisan migrate --force

echo "→ Compilando estilos y scripts"
npm ci --no-audit --no-fund
npm run build

echo "→ Cachés de producción"
$PHP_BIN artisan storage:link 2>/dev/null || true
$PHP_BIN artisan optimize:clear
$PHP_BIN artisan config:cache
$PHP_BIN artisan route:cache
$PHP_BIN artisan view:cache

echo "→ Permisos ($WEB_USER:$WEB_GROUP)"
chown -R "$WEB_USER:$WEB_GROUP" storage bootstrap/cache
chmod -R ug+rwX storage bootstrap/cache

$PHP_BIN artisan up
trap - ERR
echo "✔ Despliegue terminado"
