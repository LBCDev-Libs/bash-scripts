#!/usr/bin/env bash
set -euo pipefail

cd -- "${BASH_SOURCE[0]%/*}/.."
fixtures="$PWD/tests/fixtures"
APP_PATH="$fixtures/laravel"
failures=0
test_config=$(mktemp "$PWD/tests/security-check.XXXXXX")
trap 'rm -f -- "$test_config"' EXIT

# Ejecuta secciones completas del script, sin su descubrimiento de Nginx
# ni las comprobaciones que consultan usuarios o permisos del sistema.
section() {
    local line inside=false
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" != "$3" ]] || break
        if [[ "$inside" == true ]]; then
            printf '%s\n' "$line"
        elif [[ "$line" == "$2" ]]; then
            inside=true
        fi
    done < "$1"
}

# Simula un grupo distinto en storage/ y otro propietario en .env. codigo_de es el dueño del código.
codigo_de=deploy
stat() {
    case "$2:$3" in
        "%U:$APP_PATH/.env") printf '%s\n' www-data ;;
        "%U:$APP_PATH"|"%U:$APP_PATH/"*) printf '%s\n' "$codigo_de" ;;
        "%G:$APP_PATH/storage") printf '%s\n' otro-grupo ;;
        "%G:$APP_PATH"|"%G:$APP_PATH/"*) printf '%s\n' www-data ;;
        *) return 1 ;;
    esac
}

check() {
    local description="$1" expected="$2" output="$3"
    if [[ "$output" == *"$expected"* ]]; then
        printf 'OK    %s\n' "$description"
    else
        printf 'FALLO %s (se esperaba: %s)\n' "$description" "$expected"
        failures=$((failures + 1))
    fi
}

for script in laravel/security-check.sh scripts/security/check_web_security_laravel.sh; do
    printf '\n%s\n' "$script"
    setup=$(section "$script" '# --- COLORES ---' '# --- PROCESAMIENTO DE ARGUMENTOS ---')
    # Omite la búsqueda de vhosts y empieza en la rama que analiza el elegido.
    nginx=$(section "$script" 'if [[ -n "$NGINX_CONFIG" ]]; then' '# --- RESUMEN ---')
    ownership=$(section "$script" '# --- VERIFICAR PROPIETARIOS ---' '# --- VERIFICAR PERMISOS DE ESCRITURA ---')

    for site in no-block with-block; do
        output=$(
            PATH=/usr/bin
            eval "$setup"
            SITE_NAME="$site"
            NGINX_CONFIG="$fixtures/$site.conf"
            eval "if [[ -n \"\$NGINX_CONFIG\" ]]; then $nginx"
        )
        if [[ "$site" == no-block ]]; then
            check 'vhost sin bloqueo y con access_log' 'NO se encontró bloqueo de extensiones peligrosas' "$output"
        else
            check 'vhost con bloqueo' '✅ ✓ Bloqueo de extensiones peligrosas' "$output"
        fi
    done

    while IFS='|' read -r description blocked config; do
        printf '%s\n' "$config" > "$test_config"
        output=$(
            PATH=/usr/bin
            eval "$setup"
            SITE_NAME="$description"
            NGINX_CONFIG="$test_config"
            eval "if [[ -n \"\$NGINX_CONFIG\" ]]; then $nginx"
        )
        if [[ "$blocked" == yes ]]; then
            check "$description" '✅ ✓ Bloqueo de extensiones peligrosas' "$output"
        else
            check "$description" 'NO se encontró bloqueo de extensiones peligrosas' "$output"
        fi
    done <<'CASES'
grupo no capturante|yes|location ~* \.(?:env)$ { deny all; }
server y location en una línea|yes|server { location ~* \.(env|log|sql|git|sh|bak)$ { deny all; } }
access_log|no|access_log /var/log/x.log;
location sin modificador regex|no|location / { access_log /var/log/x.log; }
location comentado|no|  # location ~* \.(env)$ { deny all; }
server comentado|no|# server { location ~* \.(env)$ { deny all; } }
comentario dentro de server|no|server { # location ~* \.(env)$ { deny all; }
CASES

    output=$(eval "$setup"; eval "$ownership")
    check 'grupo incorrecto en storage/' '❌ storage/ es de deploy:otro-grupo (esperado: deploy:www-data)' "$output"
    check 'propietario incorrecto en .env' '❌ .env es de www-data:www-data (esperado: deploy:www-data)' "$output"
    check 'propietario y grupo correctos' '✅ bootstrap/cache/ es de deploy:www-data' "$output"
    check 'código de otro usuario' '✅ El código no es del usuario web' "$output"
    output=$(codigo_de=www-data; eval "$setup"; eval "$ownership")
    check 'código del usuario web' '❌ El código es de www-data' "$output"
done

printf '\nFallos: %d\n' "$failures"
(( failures == 0 ))
