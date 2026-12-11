#!/usr/bin/env bash
set -euo pipefail

cd -- "${BASH_SOURCE[0]%/*}/.."
fixtures="$PWD/tests/fixtures"
APP_PATH="$fixtures/laravel"
failures=0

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

# Suficiente para las expresiones grep de la sección bajo prueba.
grep() {
    local option="$1" pattern="$2" line
    if [[ "$option" == -q ]]; then
        pattern=${pattern//\\|/|}
        pattern=${pattern//\\(/(}
        pattern=${pattern//\\)/)}
    fi
    while IFS= read -r line; do
        if [[ "$line" =~ $pattern ]]; then
            [[ "$option" != -E ]] || printf '%s\n' "$line"
            return 0
        fi
    done < "$3"
    return 1
}

# Simula un grupo distinto solo para storage/.
stat() {
    case "$2:$3" in
        "%U:$APP_PATH"|"%U:$APP_PATH/"*) printf '%s\n' deploy ;;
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

    output=$(eval "$setup"; eval "$ownership")
    check 'grupo incorrecto en storage/' 'Grupo es otro-grupo (esperado: www-data)' "$output"
done

printf '\nFallos: %d\n' "$failures"
(( failures == 0 ))
