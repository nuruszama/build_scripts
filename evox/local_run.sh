#!/bin/bash
set -a
source .env
set +a
BOT_TOKEN="${TG_TOKEN#bot}"

BRANCH="17"
VERS="cnb"
RAW_URL="https://raw.githubusercontent.com/nuruszama/build_scripts/A${BRANCH}"
clear

# Array of target variants: "FS_TYPE GAPPS_BUILD"
VARIANTS=(
    "erofs vanilla"
    "erofs gapps"
)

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

tg_send() {
    local text="$1"
    curl -sS --connect-timeout 15 --max-time 30 --retry 3 --retry-delay 3 --retry-all-errors \
        -X POST "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
        -d "chat_id=${NOTIFY_CHAT}" \
        --data-urlencode "text=${text}" \
        -d "parse_mode=HTML" \
        -d "disable_web_page_preview=true" > /dev/null || true
}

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

tg_send "✅ <b>${ROM_NAME} (${VERS})</b> sync complete!
• Step 3/4: Building <code>erofs-vanilla</code> then <code>erofs-gapps</code> (<code>${BUILD_TYPE}</code>)..."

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
        curl -sfLo ota_json.sh -z ota_json.sh ${RAW_URL}/tools/telegram/send_doc.sh
        chmod +x ota_json.sh ; ./ota_json.sh "${ROM_DIR}${DEVICE}.json"
        curl -sfLo upload.sh -z upload.sh ${RAW_URL}/tools/sf-upload.sh
        chmod +x upload.sh ; ./upload.sh "${ROM_DIR}${ZIP_FILE}"
        echo "upload done!"
        export ROM_URL="https://sourceforge.net/projects/${SF_PROJECT}/files/${ANDROID_VER}/${ROM_NAME}/${ZIP_FILE}/download"
        export REC_URL="https://sourceforge.net/projects/${SF_PROJECT}/files/${ANDROID_VER}/${ROM_NAME}/recovery.img/download"
        curl -sfLo post_release.sh -z post_release.sh ${RAW_URL}/tools/telegram/post_release.sh
        chmod +x post_release.sh ; ./post_release.sh
        echo "release updated to telegram"
    else
        echo "no zip found at out/ dir..."
        exit 1
    fi
done

clear
echo "All variants built and uploaded successfully!"
