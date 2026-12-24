#!/usr/bin/env bash
# Diagnóstico PASIVO del entorno Flutter/Android nativo en WSL (prototipo).
#
# No ejecuta fvm, java, adb, sdkmanager ni flutter: solo comprueba que existen y lee metadatos.
# No escribe, no instala, no usa red ni sudo, y no imprime rutas ni números de serie.
# Solo lee: .fvmrc, android/app/build.gradle(.kts) y el fichero «release» del JDK.
# Las rutas se resuelven componente a componente y se abandonan al llegar al disco de Windows.
set -euo pipefail
export LC_ALL=C

usage() {
    printf '%s\n' \
        'SYNOPSIS: diagnóstico pasivo del entorno Flutter/Android en WSL' \
        'USAGE: env-check.sh [--jdk N] <directorio-del-proyecto-flutter>' \
        '' \
        '  <directorio>  El que contiene .fvmrc (en un monorepo, la carpeta de la app).' \
        '  --jdk N       Versión mayor de JDK esperada (por defecto, 17).' \
        '' \
        'Estados: ok, missing (falta o no coincide), unknown (no se puede determinar).' \
        'Salida: 0 nada falta; 1 algo falta; 2 argumentos inválidos.'
}

fail_args() {
    printf 'Argumentos no válidos. Ver --help.\n' >&2
    exit 2
}

jdk_wanted=17
project=
while (($#)); do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        --jdk) [[ "${2-}" =~ ^[0-9]+$ ]] || fail_args; jdk_wanted=$2; shift 2 ;;
        -*) fail_args ;;
        *) [[ -z "$project" ]] || fail_args; project=$1; shift ;;
    esac
done
[[ -n "$project" ]] || fail_args

# Todo lo que cuelgue de este prefijo es el sistema de ficheros de Windows: no se consulta.
windows_prefix=${ENV_CHECK_WINDOWS_PREFIX:-/mnt}
windows_prefix=${windows_prefix%/}

in_windows() {
    [[ "$1" == "$windows_prefix" || "$1" == "$windows_prefix"/* ]]
}

# resolve <ruta absoluta>: deja en $resolved la ruta sin enlaces (puede no existir).
# Devuelve 1 si lleva a Windows (sin llegar a consultarlo) y 2 si no se puede determinar.
resolved=
resolve() {
    local -a parts=() more=()
    local part next target hops=0
    resolved=
    [[ "$1" == /* ]] || return 2
    IFS=/ read -r -d '' -a parts < <(printf '%s\0' "$1") || true
    while ((${#parts[@]})); do
        part=${parts[0]}
        parts=("${parts[@]:1}")
        case "$part" in
            '' | .) continue ;;
            ..) resolved=${resolved%/*}; continue ;;
        esac
        next=$resolved/$part
        if in_windows "$next"; then
            return 1
        fi
        if [[ -L "$next" ]]; then
            ((++hops <= 40)) || return 2
            target=$(command -p readlink -- "$next") || return 2
            more=()
            IFS=/ read -r -d '' -a more < <(printf '%s\0' "$target") || true
            [[ "$target" != /* ]] || resolved=
            parts=("${more[@]}" "${parts[@]}")
        else
            resolved=$next
        fi
    done
    resolved=${resolved:-/}
}

# probe <ruta> <d|f|x>: directorio, fichero o ejecutable. Deja en $state: found, none, windows o unsure.
state=
probe() {
    local rc=0
    resolve "$1" || rc=$?
    case "$rc" in
        1) state=windows; return 0 ;;
        2) state=unsure; return 0 ;;
    esac
    state=none
    case "$2" in
        d) [[ ! -d "$resolved" ]] || state=found ;;
        f) [[ ! -f "$resolved" ]] || state=found ;;
        x) [[ ! -f "$resolved" || ! -x "$resolved" ]] || state=found ;;
    esac
}

# Cierto si ningún componente de <relativa> bajo <base> es un enlace.
no_links() {
    local current=$1 part
    local -a parts=()
    IFS=/ read -r -d '' -a parts < <(printf '%s\0' "$2") || true
    for part in "${parts[@]}"; do
        current=$current/$part
        [[ ! -L "$current" ]] || return 1
    done
}

# PATH sin entradas de Windows (WSL las añade), vacías ni relativas.
path_dirs=()
IFS=: read -r -d '' -a path_entries < <(printf '%s\0' "${PATH-}") || true
for entry in "${path_entries[@]}"; do
    if [[ "$entry" == /* ]] && ! in_windows "$entry"; then
        path_dirs+=("$entry")
    fi
done

missing=0
unknown=0
report() {
    case "$1" in
        missing) missing=$((missing + 1)) ;;
        unknown) unknown=$((unknown + 1)) ;;
    esac
    printf '%-8s %-22s %s\n' "$1" "$2" "$3"
}

# find_tool <nombre>: recorre el PATH; deja $state y, si está, $resolved.
find_tool() {
    local dir
    for dir in "${path_dirs[@]}"; do
        probe "$dir/$1" x
        # Ante un candidato que no se puede consultar no se sigue: podría ser el que usa la shell.
        [[ "$state" == none ]] || return 0
    done
    state=none
}

# report_tool <nombre>: según $state.
report_tool() {
    case "$state" in
        found) report ok "$1" 'presente (no se ejecuta)' ;;
        windows) report unknown "$1" 'apunta a Windows; no se consulta' ;;
        unsure) report unknown "$1" 'ruta que no se puede resolver' ;;
        *) report missing "$1" 'no está en el PATH de Linux' ;;
    esac
}

# --- Proyecto -------------------------------------------------------------------------------------
[[ "$project" == /* ]] || project=$PWD/$project
project_readable=true
if resolve "$project"; then
    [[ -d "$resolved" ]] || fail_args
    project=$resolved
else
    project_readable=false
fi

# --- FVM, .fvmrc y caché --------------------------------------------------------------------------
find_tool fvm
report_tool fvm

version=
fvmrc="$project/.fvmrc"
if [[ "$project_readable" == false ]]; then
    report unknown .fvmrc 'proyecto en Windows o no resoluble; no se lee'
elif [[ -L "$fvmrc" ]]; then
    report unknown .fvmrc 'es un enlace simbólico; no se sigue'
elif [[ ! -f "$fvmrc" ]]; then
    report missing .fvmrc 'no existe en el directorio indicado'
else
    content=
    IFS= read -r -d '' -n 4096 content < "$fvmrc" || true
    pattern='"flutter"[[:space:]]*:[[:space:]]*"([^"]*)"'
    declared=
    if [[ "$content" =~ $pattern ]]; then
        declared=${BASH_REMATCH[1]} # la siguiente =~ sobrescribe BASH_REMATCH
    fi
    # Canales (stable, beta, master) y variantes no identifican una versión concreta.
    if [[ "$declared" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        version=$declared
        report ok .fvmrc "fija Flutter $version"
    else
        report unknown .fvmrc 'no fija una versión exacta x.y.z'
    fi
fi

cache=${FVM_CACHE_PATH:-${FVM_HOME:-}}
cache_declared=true
if [[ -z "$cache" ]]; then
    cache=${HOME:+$HOME/fvm}
    cache_declared=false
fi
if [[ -z "$version" ]]; then
    report unknown 'Flutter en caché' 'no se conoce la versión del proyecto'
else
    probe "$cache/versions/$version/bin/flutter" x
    if [[ -z "$cache" ]]; then
        report unknown 'Flutter en caché' 'sin una caché que consultar'
    elif [[ "$state" == found ]]; then
        report ok 'Flutter en caché' "$version presente"
    elif [[ "$state" != none ]]; then
        report unknown 'Flutter en caché' 'apunta a Windows o no se puede resolver'
    else
        probe "$cache/versions" d
        if [[ "$state" == found || "$cache_declared" == true ]]; then
            report missing 'Flutter en caché' "$version no está completa en la caché"
        else
            # La caché puede estar en otra ruta por la configuración global de FVM, que no se lee.
            report unknown 'Flutter en caché' 'no hay caché en la ruta por defecto'
        fi
    fi
fi

# --- JDK ------------------------------------------------------------------------------------------
java=
if [[ -z "${JAVA_HOME-}" ]]; then
    find_tool java
    report_tool java
else
    probe "$JAVA_HOME/bin/java" x
    if [[ "$state" == none ]]; then
        report missing java 'JAVA_HOME no contiene bin/java'
    else
        report_tool java
    fi
fi
[[ "$state" != found ]] || java=$resolved

major=
if [[ "$java" == */bin/java ]]; then
    jdk_root=${java%/bin/java}
    probe "$jdk_root/release" f
    # Solo se lee si, resueltos los enlaces, sigue dentro del propio JDK.
    if [[ "$state" == found && "$resolved" == "$jdk_root"/* ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" =~ ^JAVA_VERSION=\"(1\.)?([0-9]+) ]]; then
                major=${BASH_REMATCH[2]}
                break
            fi
        done < "$resolved"
    fi
fi
if [[ -z "$major" ]]; then
    report unknown "JDK $jdk_wanted" 'versión no determinable sin ejecutar java'
elif [[ "$major" == "$jdk_wanted" ]]; then
    report ok "JDK $jdk_wanted" 'coincide'
else
    report missing "JDK $jdk_wanted" "el java detectado es JDK $major"
fi

# --- Android SDK ----------------------------------------------------------------------------------
sdk=
home_sdk=${ANDROID_HOME-}
root_sdk=${ANDROID_SDK_ROOT-}
if [[ -n "$home_sdk" && -n "$root_sdk" && "${home_sdk%/}" != "${root_sdk%/}" ]]; then
    report unknown 'Android SDK' 'ANDROID_HOME y ANDROID_SDK_ROOT no coinciden'
elif [[ -z "$home_sdk$root_sdk" ]]; then
    report unknown 'Android SDK' 'ANDROID_HOME no está definido'
else
    probe "${home_sdk:-$root_sdk}" d
    case "$state" in
        found) sdk=$resolved; report ok 'Android SDK' 'directorio presente' ;;
        none) report missing 'Android SDK' 'el directorio configurado no existe' ;;
        windows) report unknown 'Android SDK' 'apunta a Windows; no se consulta' ;;
        *) report unknown 'Android SDK' 'ruta que no se puede resolver' ;;
    esac
fi

find_tool adb
if [[ "$state" == none && -n "$sdk" ]]; then
    probe "$sdk/platform-tools/adb" x
fi
report_tool adb

find_tool sdkmanager
if [[ "$state" == none && -n "$sdk" ]]; then
    probe "$sdk/cmdline-tools" d
    if [[ "$state" == found ]]; then
        tools_dir=$resolved
        # «latest» manda; solo si no tiene sdkmanager se miran las carpetas con nombre de versión.
        # Cualquier otra (copias apartadas, restos) no cuenta.
        probe "$tools_dir/latest/bin/sdkmanager" x
        if [[ "$state" == none ]]; then
            result=none
            for tool in "$tools_dir"/*; do
                [[ "${tool##*/}" =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
                probe "$tool/bin/sdkmanager" x
                [[ "$state" == none ]] || result=$state
                [[ "$state" != found ]] || break
            done
            state=$result
        fi
    fi
fi
report_tool sdkmanager

# Versiones declaradas como número literal en Gradle; las indirectas quedan como unknown.
compile_sdk=
build_tools=
gradle_linked=false
re_compile='^[[:space:]]*compileSdk(Version)?[[:space:]=(]+([0-9]+)\)?[[:space:]]*(//.*)?$'
re_tools='^[[:space:]]*buildToolsVersion[[:space:]=(]+["'\'']([0-9][0-9.]*)["'\'']'
if [[ "$project_readable" == true ]]; then
    for relative in android/app/build.gradle android/app/build.gradle.kts; do
        if ! no_links "$project" "$relative"; then
            gradle_linked=true
            continue
        fi
        [[ -f "$project/$relative" ]] || continue
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" =~ $re_compile ]]; then
                compile_sdk=${BASH_REMATCH[2]}
            elif [[ "$line" =~ $re_tools ]]; then
                build_tools=${BASH_REMATCH[1]}
            fi
        done < "$project/$relative"
    done
fi

# report_sdk_item <etiqueta> <presente> <ausente>: según $state.
report_sdk_item() {
    case "$state" in
        found) report ok "$1" "$2" ;;
        none) report missing "$1" "$3" ;;
        *) report unknown "$1" 'apunta a Windows o no se puede resolver' ;;
    esac
}

if [[ -z "$sdk" ]]; then
    report unknown 'SDK platform' 'sin Android SDK que consultar'
    report unknown 'SDK build-tools' 'sin Android SDK que consultar'
else
    if [[ -z "$compile_sdk" && "$gradle_linked" == true ]]; then
        report unknown 'SDK platform' 'Gradle pasa por un enlace; no se lee'
    elif [[ -z "$compile_sdk" ]]; then
        report unknown 'SDK platform' 'el proyecto no declara compileSdk como número'
    else
        probe "$sdk/platforms/android-$compile_sdk/android.jar" f
        report_sdk_item 'SDK platform' "android-$compile_sdk presente" "falta android-$compile_sdk"
    fi

    if [[ -n "$build_tools" ]]; then
        probe "$sdk/build-tools/$build_tools" d
        report_sdk_item 'SDK build-tools' "$build_tools presente" "falta $build_tools"
    else
        installed=
        probe "$sdk/build-tools" d
        result=$state
        if [[ "$state" == found ]]; then
            tools_dir=$resolved
            result=none
            for dir in "$tools_dir"/*; do
                name=${dir##*/}
                [[ "$name" =~ ^[0-9][0-9A-Za-z.-]*$ ]] || continue
                probe "$dir" d
                if [[ "$state" == found ]]; then
                    installed+=${installed:+, }$name
                elif [[ "$state" != none ]]; then
                    result=$state
                fi
            done
        fi
        # La versión necesaria la decide el plugin de Android para Gradle: no hay fuente aquí.
        if [[ -n "$installed" ]]; then
            report unknown 'SDK build-tools' "instaladas: $installed; la requerida no está declarada"
        elif [[ "$result" == none ]]; then
            report missing 'SDK build-tools' 'no hay ninguna versión instalada'
        else
            report unknown 'SDK build-tools' 'apunta a Windows o no se puede resolver'
        fi
    fi
fi

printf '\nmissing: %d, unknown: %d\n' "$missing" "$unknown"
((missing == 0))
