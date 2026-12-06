#!/bin/bash

source "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/scripts/lib/common.sh"

# Prints "yes" only for Android SDK 36.1 firmware (ro.build.version.sdk_full)
IS_SIDE_FP_SUPPORTED() {
    local SDK_FULL
    SDK_FULL="$(GET_PROP "$1" "system" "ro.build.version.sdk_full")"

    if [ "$SDK_FULL" = "36.1" ]; then
        return 0
    fi

    echo "- Side fingerprint patch only targets ro.build.version.sdk_full=36.1 (found: '${SDK_FULL:-unset}'). Skipping."
    return 1
}


# ---------------------------------------------------------------------------
# Extra side-fingerprint fixups (things a plain diff cannot express).
# Smali dex buckets (smali, smali_classes2, ...) differ between builds, so
# every file is located with find instead of a hard-coded path.
# ---------------------------------------------------------------------------

# SIDE_FP_FIND <DECODED_DIR> <PATH_SUFFIX> -> prints the first match
SIDE_FP_FIND() {
    find "$1" -type f -path "*/$2" -print -quit
}

# SIDE_FP_SET_IMPLEMENTS <DECODED_DIR> <CLASS_SUFFIX.smali> <INTERFACE>
# Replaces every ".implements" line of the class with the given interface.
SIDE_FP_SET_IMPLEMENTS() {
    local FILE
    FILE="$(SIDE_FP_FIND "$1" "$2")"
    if [ -z "$FILE" ]; then
        echo "- Not found: $2"
        return 1
    fi
    sed -i "s|^\.implements.*|.implements $3|" "$FILE"
}

# SIDE_FP_REMOVE_CLASSES <DECODED_DIR> <DIR_SUFFIX> <CLASS_NAME>...
# Deletes orphaned synthetic classes left behind by the patches.
SIDE_FP_REMOVE_CLASSES() {
    local DIR="$1" SUFFIX="$2" NAME FILE
    shift 2
    for NAME in "$@"; do
        FILE="$(SIDE_FP_FIND "$DIR" "${SUFFIX}/${NAME}.smali")"
        if [ -n "$FILE" ]; then
            rm -f "$FILE"
        else
            echo "- Already absent: ${NAME}.smali"
        fi
    done
}

# Side sensor options, same meaning as the old TARGET_FINGERPRINT_CONFIG_SENSOR
# ("navi=1", "swipe_enroll", "wof_off"). Override with SIDE_FP_CONFIG.
SIDE_FP_CONFIG="${SIDE_FP_CONFIG:-navi=1}"

# SIDE_FP_ENABLE_FLAG <SERVICES_DIR> <FLAG_NAME>
SIDE_FP_ENABLE_FLAG() {
    local FILE
    FILE="$(SIDE_FP_FIND "$1" "com/android/server/biometrics/SemBiometricFeature.smali")"
    if [ -z "$FILE" ]; then
        echo "- SemBiometricFeature.smali not found, cannot enable $2"
        return 1
    fi
    echo "- Enabling $2:Z in SemBiometricFeature.smali"
    sed -i "s|sput-boolean v3, Lcom/android/server/biometrics/SemBiometricFeature;->$2:Z|sput-boolean v2, Lcom/android/server/biometrics/SemBiometricFeature;->$2:Z|" "$FILE"
}

# services.jar fixups. Arg: decoded services dir.
SIDE_FP_FIXUP_SERVICES() {
    local DIR="$1" FILE
    FILE="$(SIDE_FP_FIND "$DIR" "com/android/server/biometrics/sensors/fingerprint/SemFingerprintServiceExtImpl.smali")"
    if [ -z "$FILE" ]; then
        echo "- SemFingerprintServiceExtImpl.smali not found."
        return 1
    fi
    if ! grep -q "^\.implements .*SemFpHalLifecycleListener;" "$FILE"; then
        sed -i '\|implements|i .implements Lcom/android/server/biometrics/sensors/fingerprint/SemFpHalLifecycleListener;' "$FILE"
    fi

    [[ "$SIDE_FP_CONFIG" == *"navi=1"* ]] && SIDE_FP_ENABLE_FLAG "$DIR" "FP_FEATURE_GESTURE_MODE"
    [[ "$SIDE_FP_CONFIG" == *"swipe_enroll"* ]] && SIDE_FP_ENABLE_FLAG "$DIR" "FP_FEATURE_SWIPE_ENROLL"
    [[ "$SIDE_FP_CONFIG" == *"wof_off"* ]] && SIDE_FP_ENABLE_FLAG "$DIR" "FP_FEATURE_WOF_OPTION_DEFAULT_OFF"
    return 0
}

# SecSettings.apk fixups. Arg: decoded apk dir.
SIDE_FP_FIXUP_SETTINGS() {
    local DIR="$1"
    SIDE_FP_SET_IMPLEMENTS "$DIR" 'com/samsung/android/settings/biometrics/fingerprint/SuwFingerprintUsefulFeature$$ExternalSyntheticLambda1.smali' \
        'Landroid/widget/CompoundButton$OnCheckedChangeListener;' || return 1
    SIDE_FP_REMOVE_CLASSES "$DIR" "com/samsung/android/settings/biometrics/fingerprint" \
        'SuwFingerprintUsefulFeature$$ExternalSyntheticLambda4' \
        'SuwFingerprintUsefulFeature$$ExternalSyntheticLambda9' \
        'SuwFingerprintUsefulFeature$1'
}

# SystemUI.apk fixups. Arg: decoded apk dir.
SIDE_FP_FIXUP_SYSTEMUI() {
    local DIR="$1" N
    SIDE_FP_SET_IMPLEMENTS "$DIR" 'com/android/keyguard/KeyguardSecUpdateMonitorImpl$$ExternalSyntheticLambda28.smali' \
        'Ljava/util/function/Consumer;' || return 1
    for N in 24 29 33 40 42; do
        SIDE_FP_REMOVE_CLASSES "$DIR" "com/android/keyguard" "KeyguardSecUpdateMonitorImpl\$\$ExternalSyntheticLambda$N"
    done
}

# services.jar must already be decompiled (done by the workflow); the workflow recompiles it afterwards.
PATCH_SIDE_FINGERPRINT_SERVICES() {
    echo " "

    if [ "$#" -ne 2 ]; then
        echo -e "Usage: ${FUNCNAME[0]} <EXTRACTED_FIRM_DIR> <EXTRACTED_SERVICES_DIRECTORY>"
        return 1
    fi

    local EXTRACTED_FIRM_DIR="$1"
    local SERVICES_DIR="$2"

    echo -e "Patching side fingerprint (services.jar)."
    IS_SIDE_FP_SUPPORTED "$EXTRACTED_FIRM_DIR" || return 0

    APPLY_SMALI_PATCH "$SERVICES_DIR" "${QT_DIR}/ProjectDozG/patches/side_fingerprint/fingerprint/services.patch" || return 0
    SIDE_FP_FIXUP_SERVICES "$SERVICES_DIR" || { echo "- services.jar side fingerprint fixups failed."; return 1; }
    echo "- services.jar side fingerprint patch applied."
}


# Decodes an apk/jar, applies one patch, rebuilds, signs (apk only) and replaces the original.
_PATCH_SIDE_FP_PACKAGE() {
    local FILE="$1"
    local PATCH_FILE="$2"
    local FRAMEWORK_RES="$3"
    local FIXUP="$4"   # optional: function run on the decoded dir after the patch

    local FW_DIR="${QT_DIR}/external-bin/java/apktool/framework"
    local TAG="ONEUI"
    local BASE_WORK="${WORK_DIR:-${QT_DIR}/work}"
    local NAME="$(basename "$FILE")"
    local WORK_TMP="${BASE_WORK}/sidefp_${NAME%.*}"
    local EXT="${NAME##*.}"
    local OUT_FILE="${WORK_TMP}/patched.${EXT}"

    if [ ! -f "$FILE" ]; then
        echo "- Not found, skipping: $FILE"
        return 0
    fi

    rm -rf "$WORK_TMP"
    mkdir -p "$WORK_TMP" "$FW_DIR"

    _RUN_APKTOOL_QT if -p "$FW_DIR" -t "$TAG" "$FRAMEWORK_RES" >/dev/null 2>&1 || true

    echo "- Decoding $NAME"
    if ! _RUN_APKTOOL_QT d -f -p "$FW_DIR" -t "$TAG" -o "$WORK_TMP/d" "$FILE" >/dev/null 2>&1; then
        echo "- Failed to decode $NAME, skipping."
        rm -rf "$WORK_TMP"
        return 0
    fi

    if ! APPLY_SMALI_PATCH "$WORK_TMP/d" "$PATCH_FILE"; then
        rm -rf "$WORK_TMP"
        return 0
    fi

    if [ -n "$FIXUP" ] && ! "$FIXUP" "$WORK_TMP/d"; then
        echo "- Fixups failed for $NAME, keeping original."
        rm -rf "$WORK_TMP"
        return 0
    fi

    echo "- Rebuilding $NAME"
    if ! _RUN_APKTOOL_QT b -p "$FW_DIR" -o "$OUT_FILE" "$WORK_TMP/d" >/dev/null 2>&1; then
        echo "- Failed to rebuild $NAME, keeping original."
        rm -rf "$WORK_TMP"
        return 0
    fi

    if [ "$EXT" = "apk" ]; then
        _SIGN_APK_QT "$OUT_FILE" || { echo "- Failed to sign $NAME, keeping original."; rm -rf "$WORK_TMP"; return 0; }
    fi

    cp -f "$OUT_FILE" "$FILE"
    rm -rf "$WORK_TMP"
    echo "- Patched $NAME"
}


PATCH_SIDE_FINGERPRINT() {
    echo " "

    if [ "$#" -ne 1 ]; then
        echo -e "Usage: ${FUNCNAME[0]} <EXTRACTED_FIRM_DIR>"
        return 1
    fi
    SHOW_MODULE_PROP patches side_fingerprint

    local EXTRACTED_FIRM_DIR="$1"
    local PATCH_DIR="${QT_DIR}/ProjectDozG/patches/side_fingerprint/fingerprint"
    local SYS="${EXTRACTED_FIRM_DIR}/system/system"

    echo -e "Patching side fingerprint (framework, SystemUI, SecSettings, BiometricSetting)."
    IS_SIDE_FP_SUPPORTED "$EXTRACTED_FIRM_DIR" || return 0

    # framework.jar has no resources, reuse the same decompile/recompile flow as services.jar.
    if [ -f "${SYS}/framework/framework.jar" ]; then
        echo "- Patching framework.jar"
        DECOMPILE "$APKTOOL" "${SYS}/framework" "${SYS}/framework/framework.jar" "$WORK_DIR" >/dev/null 2>&1
        if APPLY_SMALI_PATCH "$WORK_DIR/framework" "${PATCH_DIR}/framework.patch"; then
            RECOMPILE "$APKTOOL" "${SYS}/framework" "$WORK_DIR/framework" "$WORK_DIR" >/dev/null 2>&1 \
                && [ -f "$WORK_DIR/framework.jar" ] \
                && mv -f "$WORK_DIR/framework.jar" "${SYS}/framework/framework.jar" \
                && echo "- Patched framework.jar" \
                || echo "- Failed to rebuild framework.jar, keeping original."
        fi
        rm -rf "$WORK_DIR/framework"
    else
        echo "- framework.jar not found, skipping."
    fi

    _PATCH_SIDE_FP_PACKAGE "${SYS}/priv-app/SystemUI/SystemUI.apk" "${PATCH_DIR}/systemui.patch" "${SYS}/framework/framework-res.apk" SIDE_FP_FIXUP_SYSTEMUI
    _PATCH_SIDE_FP_PACKAGE "${SYS}/priv-app/SecSettings/SecSettings.apk" "${PATCH_DIR}/settings.patch" "${SYS}/framework/framework-res.apk" SIDE_FP_FIXUP_SETTINGS

    # BiometricSetting: take the APK from the Z Flip4 (b4qxxx) prebuilt, then patch it.
    local DONOR_APK="${QT_DIR}/prebuilts/samsung/b4qxxx/BiometricSetting.apk"
    local BIO_DIR="${SYS}/priv-app/BiometricSetting"
    if [ ! -f "$DONOR_APK" ]; then
        echo "- Donor not found: $DONOR_APK. Skipping BiometricSetting."
    else
        mkdir -p "$BIO_DIR"
        cp -f "$DONOR_APK" "${BIO_DIR}/BiometricSetting.apk"
        chmod 644 "${BIO_DIR}/BiometricSetting.apk"
        if [ -f "${PATCH_DIR}/biometricsetting.patch" ]; then
            _PATCH_SIDE_FP_PACKAGE "${BIO_DIR}/BiometricSetting.apk" "${PATCH_DIR}/biometricsetting.patch" "${SYS}/framework/framework-res.apk"
        else
            echo "- biometricsetting.patch not found in ${PATCH_DIR}, skipping patch."
        fi
    fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    if [ "$#" -eq 0 ]; then
        echo "Usage: $0 <FUNCTION> [ARGS...]"
        echo "Functions: IS_SIDE_FP_SUPPORTED SIDE_FP_FIXUP_SERVICES PATCH_SIDE_FINGERPRINT_SERVICES _PATCH_SIDE_FP_PACKAGE PATCH_SIDE_FINGERPRINT"
        exit 1
    fi
    "$@"
fi
