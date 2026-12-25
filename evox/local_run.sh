#!/bin/bash
set -o pipefail

# Always resolve paths relative to the script's directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"
WORK_DIR="${SCRIPT_DIR}"

# Safely load .env (strip Windows \r if present)
if [ -f "${SCRIPT_DIR}/.env" ]; then
    ENV_FILE="${SCRIPT_DIR}/.env"
elif [ -f ".env" ]; then
    ENV_FILE=".env"
else
    echo "ERROR: .env file not found!" >&2
    exit 1
fi

set -a
# shellcheck disable=SC1090
source <(sed 's/\r$//' "$ENV_FILE")
set +a

# Support common variable names and strip optional "bot" prefix
BOT_TOKEN="${TG_TOKEN:-${BOT_TOKEN:-}}"
BOT_TOKEN="${BOT_TOKEN#bot}"
NOTIFY_CHAT="${NOTIFY_CHAT:-${CHAT_ID:-${TG_CHAT_ID:-${TG_CHAT:-${TG_GROUP:-}}}}}"
export TG_PERSONAL="${TG_PERSONAL:-${TG_CHAT:-${NOTIFY_CHAT}}}"
export CHAT_ID="${CHAT_ID:-${TG_GROUP:-${NOTIFY_CHAT}}}"

# Fail fast if credentials are missing
if [ -z "$BOT_TOKEN" ] || [ -z "$NOTIFY_CHAT" ]; then
    echo "ERROR: Missing TG_TOKEN or NOTIFY_CHAT in ${ENV_FILE}" >&2
    exit 1
fi

tg_send() {
    local text="$1"
    local resp
    resp=$(curl -sS --connect-timeout 15 --max-time 30 --retry 3 --retry-delay 3 --retry-all-errors \
        -X POST "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
        -d "chat_id=${NOTIFY_CHAT}" \
        --data-urlencode "text=${text}" \
        -d "parse_mode=HTML" \
        -d "disable_web_page_preview=true")

    if ! echo "$resp" | grep -q '"ok":true'; then
        echo "WARNING: Telegram send failed: ${resp}" >&2
    fi
}

BRANCH="17"
VERS="cnb"
RAW_URL="https://raw.githubusercontent.com/nuruszama/build_scripts/A${BRANCH}"
clear 2>/dev/null || true

# Array of target variants: "FS_TYPE GAPPS_BUILD" (override with BUILD_VARIANTS="erofs gapps")
if [ -n "${BUILD_VARIANTS:-}" ]; then
    readarray -t VARIANTS <<< "${BUILD_VARIANTS}"
else
    VARIANTS=(
        "erofs vanilla"
        "erofs gapps"
    )
fi

# Export environment variables for the upload script
export SF_USER="nuruszama"
export SF_PROJECT="xiaomicreek"
export ROM_NAME="EvolutionX"
export ANDROID_VER="${BRANCH}"
export RELEASE_TYPE="stable"
export BUILD_TYPE="user"
export DEVICE="creek"
export SSH_KEY="$HOME/.ssh/id_ed25519"
export SCREENSHOTS="https://t.me/creekglobal/3776"
export DISCUSSION="https://t.me/creekglobal"
export BANNER="${RAW_URL}/evox/EvolutionX_Banner.png"

# Build Optimizations & Checks
export SKIP_ABI_CHECKS=true
export WITH_DEXPREOPT=true

# Clean up qcom-caf hardware repo without deleting it
if [ -d "hardware/qcom-caf/common" ]; then
    echo "==> Resetting hardware/qcom-caf/common..."
    git -C hardware/qcom-caf/common checkout . 2>/dev/null || true
    git -C hardware/qcom-caf/common clean -fd 2>/dev/null || true
fi

# Ensure git cleanup always runs even if the build is interrupted or fails
cleanup_patches() {
    echo "==> Restoring original Updater strings.xml..."
    if [ -d "packages/apps/Updater" ]; then
        git -C packages/apps/Updater checkout app/src/main/res/values/strings.xml 2>/dev/null || true
    fi
    if [ -d "vendor/lineage" ]; then
        git -C vendor/lineage checkout config/version.mk 2>/dev/null || true
    fi
}

on_error() {
    local rc=$?
    local tail_err=""
    if [ -f "${WORK_DIR}/build.log" ]; then
        tail_err=$(tail -n 30 "${WORK_DIR}/build.log" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
    fi
    tg_send "❌ <b>${ROM_NAME} (${VERS}) build failed</b> (exit ${rc}) on <code>${DEVICE}</code> (${BUILD_TYPE}).
<pre>${tail_err}</pre>"
    cleanup_patches
}
trap on_error ERR

tg_send "🚀 <b>${ROM_NAME} (${VERS}) started</b>
• Device: <code>${DEVICE}</code> | Type: <code>${BUILD_TYPE}</code>
• Variants: <code>erofs-vanilla</code> &amp; <code>erofs-gapps</code>
• Step 1/4: Wiping DT &amp; initializing EvolutionX..."

if [ "${SKIP_SYNC:-0}" != "1" ]; then
    # Remove local manifest and device/vendor trees to allow fresh local_manifest sync
    rm -rf .repo/local_manifests
    rm -rf vendor/xiaomi/creek
    rm -rf device/xiaomi/creek
    rm -rf device/xiaomi/creek-kernel

    tg_send "🔄 <b>${ROM_NAME} (${VERS})</b>
• Step 2/4: Running <code>repo sync</code>..."

    # Re-initialize the source
    repo init -u https://github.com/Evolution-X/manifest -b ${VERS} --git-lfs --depth=1

    # Clone local manifest
    git clone https://github.com/XiaomiCreek/android.git -b ${VERS} --depth=1 .repo/local_manifests

    # Resync the repo source
    repo sync -c -j$(nproc --all) --force-sync --no-clone-bundle --no-tags

    # Ensure critical local_manifest projects checked out cleanly
    if [ ! -d "packages/apps/DolbyAtmos" ]; then
        repo sync -c -j1 --force-sync --no-clone-bundle --no-tags packages/apps/DolbyAtmos
    fi

    tg_send "✅ <b>${ROM_NAME} (${VERS})</b> sync complete!
• Step 3/4: Building <code>erofs-vanilla</code> then <code>erofs-gapps</code> (<code>${BUILD_TYPE}</code>)..."
else
    echo "==> SKIP_SYNC=1: Skipping repo init/sync and reusing existing source tree..."
    tg_send "🔄 <b>${ROM_NAME} (${VERS})</b>
• Resuming build with <code>SKIP_SYNC=1</code> (<code>erofs-vanilla</code> then <code>erofs-gapps</code>, <code>${BUILD_TYPE}</code>)..."
fi

for VARIANT in "${VARIANTS[@]}"; do
    read -r FS_TYPE GAPPS_CHOICE <<< "$VARIANT"
    
    echo ""
    echo "=================================================="
    echo " STARTING BUILD: FS=${FS_TYPE^^} | TYPE=${GAPPS_CHOICE^^}"
    echo "=================================================="
    echo ""

    # Export flags read by your Lineage device tree / overlay config
    if [ "$FS_TYPE" == "erofs" ]; then
        export WITH_EROFS=true
    else
        export WITH_EROFS=false
    fi
    
    if [ "$GAPPS_CHOICE" == "gapps" ]; then
        export WITH_GMS=true
    else
        export WITH_GMS=false
    fi
    
    # Reset version.mk before applying changes for this iteration
    if [ -d "vendor/lineage" ]; then
        git -C vendor/lineage checkout config/version.mk 2>/dev/null || true
    fi

    # Patch EVO_BUILD_TYPE in version.mk
    VERSION_MK="vendor/lineage/config/version.mk"
    if [ -f "$VERSION_MK" ]; then
        echo "==> Patching EVO_BUILD_TYPE to stable..."
        sed -i 's/EVO_BUILD_TYPE ?= Unofficial/EVO_BUILD_TYPE := stable/' "$VERSION_MK"
        sed -i 's/\$(error EVO_BUILD_TYPE must be Official or Unofficial./# \$(error EVO_BUILD_TYPE must be Official or Unofficial./' "$VERSION_MK"
    fi
    
    # Reset strings.xml so sed can find the original string every loop
    if [ -d "packages/apps/Updater" ]; then
        git -C packages/apps/Updater checkout app/src/main/res/values/strings.xml 2>/dev/null || true
    fi
    
    # Dynamically patch the Updater URL with variable expansion and pipe delimiters
    UPDATER_FILE="packages/apps/Updater/app/src/main/res/values/strings.xml"
    if [ -f "$UPDATER_FILE" ]; then
        echo "==> Patching Updater URL for ${FS_TYPE}-${GAPPS_CHOICE}..."
        TARGET_URL="raw.githubusercontent.com/XiaomiCreek/OTA/${VERS}/builds/{device}-${FS_TYPE}-${GAPPS_CHOICE}.json"
        sed -i "s|raw.githubusercontent.com/Evolution-X/OTA/${VERS}/builds/{device}.json|${TARGET_URL}|g" "$UPDATER_FILE"
        grep -n "XiaomiCreek/OTA" "$UPDATER_FILE"
    fi

    # Setup build env
    source build/envsetup.sh

    # Maintainer and Host Info
    export BUILD_USERNAME="nuruszama"
    export BUILD_HOSTNAME="creek"

    # Make build name unique (e.g. erofs-vanilla, erofs-gapps)
    export BUILD_CONFIG="${FS_TYPE}-${GAPPS_CHOICE}"
    export TARGET_UNOFFICIAL_BUILD_ID=${BUILD_CONFIG}

    tg_send "🛠️ <b>${ROM_NAME} (${FS_TYPE}-${GAPPS_CHOICE}, ${DEVICE})</b>
• Building <code>breakfast ${DEVICE} ${BUILD_TYPE} &amp;&amp; m evolution</code>..."

    # Prepare device menu
    breakfast ${DEVICE} ${BUILD_TYPE}

    # Clean staging dirs
    make installclean

    # Start building
    m evolution 2>&1 | tee build.log

    # Custom SSH key location (if using a different key or path)
    export SSH_KEY="$HOME/.ssh/id_ed25519"

    # Upload
    echo "uploading file..."
    ROM_DIR="out/target/product/${DEVICE}/"
    ZIP_FILE=$(ls "$ROM_DIR" | grep "${ROM_NAME}-.*.zip$" | tail -n 1)
    export BUILD_DATE=$(echo "$ZIP_FILE" | grep -oP '\b20\d{6}\b')
    if [ -n "${ZIP_FILE}" ]; then
        export ROM_VERSION="${ROM_VERSION:-${VERS}}"
        curl -sfLo ota_json.sh "${RAW_URL}/tools/telegram/send_doc.sh"
        chmod +x ota_json.sh
        if [ -f "${ROM_DIR}${DEVICE}.json" ]; then
            ./ota_json.sh "${ROM_DIR}${DEVICE}.json"
        fi
        if [ -f "${SSH_KEY}" ]; then
            curl -sfLo upload.sh "${RAW_URL}/tools/sf-upload.sh"
            chmod +x upload.sh
            ./upload.sh "${ROM_DIR}${ZIP_FILE}"
            if [ -f "${ROM_DIR}recovery.img" ]; then
                ./upload.sh "${ROM_DIR}recovery.img"
            fi
            echo "upload done!"
            export ROM_URL="https://sourceforge.net/projects/${SF_PROJECT}/files/${ANDROID_VER}/${ROM_NAME}/${ZIP_FILE}/download"
            export REC_URL="https://sourceforge.net/projects/${SF_PROJECT}/files/${ANDROID_VER}/${ROM_NAME}/recovery.img/download"
            curl -sfLo post_release.sh "${RAW_URL}/tools/telegram/post_release.sh"
            chmod +x post_release.sh
            if [ -f "changelog.txt" ]; then
                ./post_release.sh
            else
                ./post_release.sh "EvolutionX ${ANDROID_VER} (${VERS}) ${BUILD_CONFIG} build for ${DEVICE}."
            fi
            echo "release updated to telegram"
        elif [ -n "${PIXELDRAIN:-}" ]; then
            echo "SSH_KEY (${SSH_KEY}) not found; uploading to PixelDrain..."
            PD_RESP=$(curl -sS -u ":${PIXELDRAIN}" -T "${ROM_DIR}${ZIP_FILE}" "https://pixeldrain.com/api/file/")
            PD_ID=$(python3 -c "import sys,json; print(json.load(sys.stdin).get('id',''))" <<< "$PD_RESP" 2>/dev/null || true)
            if [ -n "$PD_ID" ]; then
                export ROM_URL="https://pixeldrain.com/u/${PD_ID}"
                tg_send "✅ <b>${ROM_NAME} (${FS_TYPE}-${GAPPS_CHOICE}, ${DEVICE})</b> uploaded to PixelDrain:
• <a href=\"${ROM_URL}\">${ZIP_FILE}</a>"
                echo "PixelDrain upload done: ${ROM_URL}"
            else
                echo "ERROR: PixelDrain upload failed: ${PD_RESP}" >&2
                exit 1
            fi
        else
            echo "ERROR: Neither SSH_KEY (${SSH_KEY}) nor PIXELDRAIN is configured!" >&2
            exit 1
        fi
    else
        echo "no zip found at out/ dir..."
        exit 1
    fi
done

clear 2>/dev/null || true
echo "All variants built and uploaded successfully!"
