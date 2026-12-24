#!/usr/bin/env bash
# Pruebas sintéticas de flutter/env-check.sh: PATH y herramientas simuladas.
# Uso: bash tests/flutter-env-check.sh
# No toca el entorno real. No borra nada: conserva su directorio temporal.
set -euo pipefail

script=$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd)/flutter/env-check.sh
tmp=$(mktemp -d)
tmp=$(cd -P -- "$tmp" && pwd)
marker="$tmp/EJECUTADO"
failures=0
total=0

check() {
    total=$((total + 1))
    if [[ "$2" != "$3" ]]; then
        failures=$((failures + 1))
        printf 'FALLO %s: esperado «%s», obtenido «%s»\n' "$1" "$2" "$3"
    fi
}

# Herramienta simulada: si alguien la ejecuta, deja una marca.
stub() {
    mkdir -p "${1%/*}"
    printf '#!/bin/sh\n: > "%s"\n' "$marker" > "$1"
    chmod +x "$1"
}

file() {
    mkdir -p "${1%/*}"
    printf '%s\n' "$2" > "$1"
}

# Entorno completo en $1, con espacios en la ruta.
environment() {
    local e=$1
    for tool in fvm adb sdkmanager; do stub "$e/bin/$tool"; done
    stub "$e/jdk/bin/java"
    file "$e/jdk/release" 'JAVA_VERSION="17.0.10"'
    mkdir -p "$e/home" "$e/sdk/build-tools/36.0.0"
    file "$e/sdk/platforms/android-36/android.jar" 'sintético'
    stub "$e/home/fvm/versions/9.9.9/bin/flutter"
    file "$e/app/.fvmrc" '{ "flutter": "9.9.9" }'
    file "$e/app/android/app/build.gradle" $'android {\n    // compileSdk = 1\n    compileSdk = 36\n}'
    file "$e/app/.env" 'SECRETO-env'
}

# run <entorno> [VAR=valor...]; deja output y code.
run() {
    local e=$1
    shift
    code=0
    output=$(env -i HOME="$e/home" PATH="$e/bin" JAVA_HOME="$e/jdk" ANDROID_HOME="$e/sdk" "$@" \
        "$BASH" "$script" "$e/app" 2>&1) || code=$?
}

state() {
    local line
    while IFS= read -r line; do
        # Sin contar columnas: el relleno depende de la codificación de los acentos.
        if [[ "$line" =~ ^[a-z]+[[:space:]]+(.*)$ && "${BASH_REMATCH[1]}" == "$1 "* ]]; then
            printf '%s' "${line%% *}"
            return
        fi
    done < <(printf '%s\n' "$output")
    printf 'sin-línea'
}

snapshot() {
    find "$1" -printf '%y %m %s %T@ %p %l\n' | sort
    find "$1" -type f -exec sha256sum {} + | sort
}

items=(fvm .fvmrc 'Flutter en caché' java 'JDK 17' 'Android SDK' adb sdkmanager 'SDK platform' 'SDK build-tools')

# --- Entorno completo -----------------------------------------------------------------------------
full="$tmp/con espacios/completo"
environment "$full"
before=$(snapshot "$full")
run "$full"
check 'completo: código' 0 "$code"
for item in "${items[@]}"; do
    expected=ok
    # La versión requerida de build-tools no está declarada en ningún sitio.
    [[ "$item" != 'SDK build-tools' ]] || expected=unknown
    check "completo: $item" "$expected" "$(state "$item")"
done
check 'completo: sin rutas' no "$([[ "$output" == *"$tmp"* ]] && echo si || echo no)"
check 'completo: sin .env' no "$([[ "$output" == *SECRETO* ]] && echo si || echo no)"
check 'completo: no modifica nada' "$before" "$(snapshot "$full")"

# --- Entorno vacío --------------------------------------------------------------------------------
empty="$tmp/vacio"
mkdir -p "$empty/app" "$empty/bin" "$empty/home"
run "$empty" JAVA_HOME= ANDROID_HOME=
check 'vacío: código' 1 "$code"
for item in fvm .fvmrc java adb sdkmanager; do
    check "vacío: $item" missing "$(state "$item")"
done
for item in 'Flutter en caché' 'JDK 17' 'Android SDK' 'SDK platform' 'SDK build-tools'; do
    check "vacío: $item" unknown "$(state "$item")"
done

# --- Versiones que no coinciden -------------------------------------------------------------------
other="$tmp/otras"
environment "$other"
file "$other/jdk/release" 'JAVA_VERSION="1.8.0_402"'
file "$other/app/.fvmrc" '{"flutter":"8.8.8"}'
file "$other/app/android/app/build.gradle" $'compileSdk = 35\nbuildToolsVersion = "35.0.0"'
run "$other"
check 'otras: código' 1 "$code"
for item in 'Flutter en caché' 'JDK 17' 'SDK platform' 'SDK build-tools'; do
    check "otras: $item" missing "$(state "$item")"
done

# --- Fuentes indeterminables ----------------------------------------------------------------------
unsure="$tmp/dudoso"
environment "$unsure"
file "$unsure/app/.fvmrc" '{"flutter":"../../fuera"}'
file "$unsure/app/android/app/build.gradle" 'compileSdk = flutter.compileSdkVersion'
printf '' > "$unsure/jdk/release"
run "$unsure" ANDROID_SDK_ROOT="$unsure/otro-sdk"
check 'dudoso: código' 0 "$code"
for item in .fvmrc 'Flutter en caché' 'JDK 17' 'Android SDK' 'SDK platform'; do
    check "dudoso: $item" unknown "$(state "$item")"
done
run "$unsure"
check 'dudoso: compileSdk indirecto' unknown "$(state 'SDK platform')"

# --- Windows: ni se usa su PATH ni se consultan sus rutas ------------------------------------------
win="$tmp/ventanas"
environment "$win"
mkdir -p "$tmp/mnt/c"
for tool in fvm adb sdkmanager; do stub "$tmp/mnt/c/bin/$tool"; done
run "$win" ENV_CHECK_WINDOWS_PREFIX="$tmp/mnt" PATH="$tmp/mnt/c/bin" \
    ANDROID_HOME="$tmp/mnt/c/devtools/android-sdk" JAVA_HOME="$tmp/mnt/c/jdk"
check 'windows: código' 1 "$code"
for item in fvm adb sdkmanager; do
    check "windows: $item ignorado en PATH" missing "$(state "$item")"
done
check 'windows: SDK' unknown "$(state 'Android SDK')"
check 'windows: java' unknown "$(state java)"
# Un enlace del PATH de Linux que acaba en Windows tampoco vale.
mkdir -p "$win/enlaces"
ln -s "$tmp/mnt/c/bin/fvm" "$win/enlaces/fvm"
run "$win" ENV_CHECK_WINDOWS_PREFIX="$tmp/mnt" PATH="$win/enlaces"
check 'windows: enlace' unknown "$(state fvm)"

# --- Solo una versión exacta x.y.z ----------------------------------------------------------------
channel="$tmp/canales"
environment "$channel"
for value in stable beta master 3.24 3.24.4-pre; do
    stub "$channel/home/fvm/versions/$value/bin/flutter"
    file "$channel/app/.fvmrc" "{\"flutter\":\"$value\"}"
    run "$channel"
    check "versión $value: .fvmrc" unknown "$(state .fvmrc)"
    check "versión $value: caché" unknown "$(state 'Flutter en caché')"
done

# --- Enlaces hacia Windows ------------------------------------------------------------------------
# El «Windows» sintético contiene ficheros válidos: si se siguiera un enlace, saldría ok.
mnt="$tmp/mnt"
environment "$mnt/c/entorno"
remote="$mnt/c/entorno"
stub "$remote/sdk/platform-tools/adb"
stub "$remote/sdk/cmdline-tools/latest/bin/sdkmanager"

# linked <nombre>: entorno Linux completo sin adb ni sdkmanager en el PATH. Deja $case_dir.
linked() {
    case_dir="$tmp/enlace-$1"
    environment "$case_dir"
    mv "$case_dir/bin/adb" "$case_dir/bin/adb.apartado"
    mv "$case_dir/bin/sdkmanager" "$case_dir/bin/sdkmanager.apartado"
    stub "$case_dir/sdk/platform-tools/adb"
    stub "$case_dir/sdk/cmdline-tools/latest/bin/sdkmanager"
}

# replace <ruta> <destino>: aparta la ruta (no la borra) y pone un enlace.
replace() {
    mv "$1" "$1.apartado"
    ln -s "$2" "$1"
}

run_win() {
    local e=$1
    shift
    run "$e" ENV_CHECK_WINDOWS_PREFIX="$mnt" "$@"
}

linked normal
run_win "$case_dir"
check 'linux normal: código' 0 "$code"
for item in adb sdkmanager 'SDK platform'; do
    check "linux normal: $item" ok "$(state "$item")"
done

# nombre | ruta a sustituir | destino en Windows | elementos que deben quedar unknown
while IFS='|' read -r name path target expected; do
    linked "$name"
    replace "$case_dir/$path" "$remote/$target"
    run_win "$case_dir"
    IFS=',' read -r -a affected <<<"$expected"
    for item in "${affected[@]}"; do
        check "$name: $item" unknown "$(state "$item")"
    done
done <<'CASES'
sdk|sdk|sdk|Android SDK,SDK platform,SDK build-tools
platform-tools|sdk/platform-tools|sdk/platform-tools|adb
adb|sdk/platform-tools/adb|sdk/platform-tools/adb|adb
cmdline-tools|sdk/cmdline-tools|sdk/cmdline-tools|sdkmanager
cmdline-latest|sdk/cmdline-tools/latest|sdk/cmdline-tools/latest|sdkmanager
platforms|sdk/platforms|sdk/platforms|SDK platform
build-tools|sdk/build-tools|sdk/build-tools|SDK build-tools
cache|home/fvm|home/fvm|Flutter en caché
cache-version|home/fvm/versions/9.9.9|home/fvm/versions/9.9.9|Flutter en caché
java-home|jdk|jdk|java,JDK 17
java-bin|jdk/bin|jdk/bin|java,JDK 17
path-dir|bin|bin|fvm
path-tool|bin/fvm|bin/fvm|fvm
project|app|app|.fvmrc
CASES

# cmdline-tools: solo «latest» o carpetas con nombre de versión.
linked apartados
mv "$case_dir/sdk/cmdline-tools/latest" "$case_dir/sdk/cmdline-tools/latest.apartado"
stub "$case_dir/sdk/cmdline-tools/beta/bin/sdkmanager"
stub "$case_dir/sdk/cmdline-tools/12.0-old/bin/sdkmanager"
run_win "$case_dir"
check 'carpetas apartadas o sin versión' missing "$(state sdkmanager)"

stub "$case_dir/sdk/cmdline-tools/12.0/bin/sdkmanager"
run_win "$case_dir"
check 'solo carpeta de versión' ok "$(state sdkmanager)"

# Prioridad: un «latest» que apunta a Windows no se suple con una versión válida...
linked latest-windows
stub "$case_dir/sdk/cmdline-tools/12.0/bin/sdkmanager"
replace "$case_dir/sdk/cmdline-tools/latest" "$remote/sdk/cmdline-tools/latest"
run_win "$case_dir"
check 'latest a Windows gana a versión' unknown "$(state sdkmanager)"

# ...y un «latest» válido no se ve afectado por una versión que apunta a Windows.
linked latest-linux
ln -s "$remote/sdk/cmdline-tools/latest" "$case_dir/sdk/cmdline-tools/12.0"
run_win "$case_dir"
check 'latest válido gana a versión' ok "$(state sdkmanager)"

# Cadena de enlaces que termina en Windows.
linked cadena
ln -s "$remote/bin/fvm" "$case_dir/intermedio"
replace "$case_dir/bin/fvm" ../intermedio
run_win "$case_dir"
check 'cadena a Windows' unknown "$(state fvm)"

# Cadena relativa normal en Linux, como /usr/bin/java con alternatives.
linked alternativas
mkdir -p "$case_dir/alternatives"
ln -s ../jdk/bin/java "$case_dir/alternatives/java"
ln -s ../alternatives/java "$case_dir/bin/java"
run_win "$case_dir" JAVA_HOME=
check 'cadena Linux: java' ok "$(state java)"
check 'cadena Linux: JDK' ok "$(state 'JDK 17')"

linked bucle
replace "$case_dir/bin/fvm" fvm
run_win "$case_dir"
check 'bucle de enlaces' unknown "$(state fvm)"

# --- release y Gradle solo dentro de su ámbito ----------------------------------------------------
linked release-fuera
file "$case_dir/fuera/release" 'JAVA_VERSION="17.0.10"'
replace "$case_dir/jdk/release" ../fuera/release
run_win "$case_dir"
check 'release fuera del JDK' unknown "$(state 'JDK 17')"

linked release-dentro
file "$case_dir/jdk/lib/release" 'JAVA_VERSION="17.0.10"'
replace "$case_dir/jdk/release" lib/release
run_win "$case_dir"
check 'release dentro del JDK' ok "$(state 'JDK 17')"

for path in android android/app android/app/build.gradle; do
    linked "gradle-${path//\//-}"
    mv "$case_dir/app/$path" "$case_dir/movido"
    ln -s "$case_dir/movido" "$case_dir/app/$path"
    run_win "$case_dir"
    check "enlace en $path: SDK platform" unknown "$(state 'SDK platform')"
done

# --- Argumentos -----------------------------------------------------------------------------------
for args in '' "$tmp/no-existe" '--otra' '--jdk x'; do
    code=0
    # shellcheck disable=SC2086
    output=$("$BASH" "$script" $args 2>&1) || code=$?
    check "argumentos «${args##*/}»: código" 2 "$code"
done

check 'ninguna herramienta ejecutada' no "$([[ -e "$marker" ]] && echo si || echo no)"

printf '%d comprobaciones, %d fallos. Directorio temporal conservado: %s\n' "$total" "$failures" "$tmp"
((failures == 0))
