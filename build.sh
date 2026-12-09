#!/usr/bin/env bash
# AOSPA build helper script

# red = errors, cyan = warnings, green = confirmations, blue = informational
# plain for generic text, bold for titles, reset flag at each end of line
# plain blue should not be used for readability reasons - use plain cyan instead
CLR_RST=$(tput sgr0)                        ## reset flag
CLR_RED=$CLR_RST$(tput setaf 1)             #  red, plain
CLR_GRN=$CLR_RST$(tput setaf 2)             #  green, plain
CLR_BLU=$CLR_RST$(tput setaf 4)             #  blue, plain
CLR_CYA=$CLR_RST$(tput setaf 6)             #  cyan, plain
CLR_BLD=$(tput bold)                        ## bold flag
CLR_BLD_RED=$CLR_RST$CLR_BLD$(tput setaf 1) #  red, bold
CLR_BLD_GRN=$CLR_RST$CLR_BLD$(tput setaf 2) #  green, bold
CLR_BLD_BLU=$CLR_RST$CLR_BLD$(tput setaf 4) #  blue, bold
CLR_BLD_CYA=$CLR_RST$CLR_BLD$(tput setaf 6) #  cyan, bold

# Set defaults
BUILD_TYPE="userdebug"

function checkExit () {
    EXIT_CODE=$?
    if [ $EXIT_CODE -ne 0 ]; then
        echo "${CLR_BLD_RED}Build failed!${CLR_RST}"
        echo -e ""
        exit $EXIT_CODE
    fi
}

# Output usage help
function showHelpAndExit {
        echo -e "${CLR_BLD_BLU}Usage: $0 <device> [options]${CLR_RST}"
        echo -e ""
        echo -e "${CLR_BLD_BLU}Options:${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -h, --help            Display this help message${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -c, --clean           Wipe the tree before building${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -i, --installclean    Dirty build - Use 'installclean'${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -r, --repo-sync       Sync before building${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -v, --variant         AOSPA variant - Can be alpha, beta or stable${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -t, --build-type      Specify build type${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -j, --jobs            Specify jobs/threads to use${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -m, --module          Build a specific module${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -s, --sign-keys       Specify path to sign key mappings${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -p, --pwfile          Specify path to sign key password file${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -b, --backup-unsigned Store a copy of unsigned package along with signed${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -d, --delta           Generate a delta ota from the specified target_files zip (or 'auto' for latest)${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -z, --imgzip          Generate fastboot flashable image zip from signed target_files${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -n, --version         Specify build minor version (number)${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -g, --gms             Build with GMS (package is tagged -gms)${CLR_RST}"
        echo -e "${CLR_BLD_BLU}  -l, --vanilla         Build without GMS${CLR_RST}"
        exit 1
}

# Setup getopt.
long_opts="help,clean,installclean,repo-sync,variant:,build-type:,jobs:,module:,sign-keys:,pwfile:,backup-unsigned,delta:,imgzip,version:,gms,vanilla"
getopt_cmd=$(getopt -o hcirv:t:j:m:s:p:bd:zn:gl --long "$long_opts" \
            -n $(basename $0) -- "$@") || \
            { echo -e "${CLR_BLD_RED}\nError: Getopt failed. Extra args\n${CLR_RST}"; showHelpAndExit; exit 1;}

eval set -- "$getopt_cmd"

while true; do
    case "$1" in
        -h|--help|h|help) showHelpAndExit;;
        -c|--clean|c|clean) FLAG_CLEAN_BUILD=y;;
        -i|--installclean|i|installclean) FLAG_INSTALLCLEAN_BUILD=y;;
        -r|--repo-sync|r|repo-sync) FLAG_SYNC=y;;
        -v|--variant|v|variant) AOSPA_VARIANT="$2"; shift;;
        -t|--build-type|t|build-type) BUILD_TYPE="$2"; shift;;
        -j|--jobs|j|jobs) JOBS="$2"; shift;;
        -m|--module|m|module) MODULES+=("$2"); echo $2; shift;;
        -s|--sign-keys|s|sign-keys) KEY_MAPPINGS="$2"; shift;;
        -p|--pwfile|p|pwfile) PWFILE="$2"; shift;;
        -b|--backup-unsigned|b|backup-unsigned) FLAG_BACKUP_UNSIGNED=y;;
        -d|--delta|d|delta) DELTA_TARGET_FILES="$2"; shift;;
        -z|--imgzip|img|imgzip) FLAG_IMG_ZIP=y;;
        -n|--version|n|version) AOSPA_USER_VERSION="$2"; shift;;
        -g|--gms|g|gms) export TARGET_DISABLES_GMS=false;;
        -l|--vanilla|l|vanilla) export TARGET_DISABLES_GMS=true;;
        --) shift; break;;
    esac
    shift
done

# Mandatory argument
if [ $# -eq 0 ]; then
    echo -e "${CLR_BLD_RED}Error: No device specified${CLR_RST}"
    showHelpAndExit
fi
export DEVICE="$1"; shift

# Make sure we are running on 64-bit before carrying on with anything
ARCH=$(uname -m | sed 's/x86_//;s/i[3-6]86/32/')
if [ "$ARCH" != "64" ]; then
        echo -e "${CLR_BLD_RED}error: unsupported arch (expected: 64, found: $ARCH)${CLR_RST}"
        exit 1
fi

# Set up paths
cd $(dirname $0)
DIR_ROOT=$(pwd)

# Make sure everything looks sane so far
if [ ! -d "$DIR_ROOT/vendor/aospa" ]; then
        echo -e "${CLR_BLD_RED}error: insane root directory ($DIR_ROOT)${CLR_RST}"
        exit 1
fi

# Setup AOSPA variant if specified
if [ $AOSPA_VARIANT ]; then
    AOSPA_VARIANT=`echo $AOSPA_VARIANT |  tr "[:upper:]" "[:lower:]"`
    if [ "${AOSPA_VARIANT}" = "stable" ]; then
        export AOSPA_BUILDTYPE=STABLE
    elif [ "${AOSPA_VARIANT}" = "beta" ]; then
        export AOSPA_BUILDTYPE=BETA
    elif [ "${AOSPA_VARIANT}" = "alpha" ]; then
        export AOSPA_BUILDTYPE=ALPHA
    elif [ "${AOSPA_VARIANT}" = "official" ]; then
        export AOSPA_BUILDTYPE=OFFICIAL
    else
        echo -e "${CLR_BLD_RED} Unknown AOSPA variant - use alpha, beta, official or stable${CLR_RST}"
        exit 1
    fi
fi

# Setup AOSPA version if specified
if [ $AOSPA_USER_VERSION ]; then
    # Check if it is a number
    if [[ $AOSPA_USER_VERSION =~ ^[0-9]{1,3}(\.[0-9]{1,2})?(\.[0-9]{1,2})?$ ]]; then
        export AOSPA_BUILDVERSION=$AOSPA_USER_VERSION
    else
        echo -e "${CLR_BLD_RED}Invalid AOSPA version - use any non-negative number${CLR_RST}"
        exit 1
    fi
fi

# Initializationizing!
echo -e "${CLR_BLD_BLU}Setting up the environment${CLR_RST}"
echo -e ""
. build/envsetup.sh
echo -e ""

# Use the thread count specified by user
CMD=""
if [ $JOBS ]; then
  CMD+="-j$JOBS"
fi

# Pick the default thread count (allow overrides from the environment)
if [ -z "$JOBS" ]; then
        if [ "$(uname -s)" = 'Darwin' ]; then
                JOBS=$(sysctl -n machdep.cpu.core_count)
        else
                JOBS=$(cat /proc/cpuinfo | grep '^processor' | wc -l)
        fi
fi

# Grab the build version
AOSPA_DISPLAY_VERSION="$(cat $DIR_ROOT/vendor/aospa/target/product/version.mk | grep 'AOSPA_MAJOR_VERSION := *' | sed 's/.*= //')"
if [ $AOSPA_BUILDVERSION ]; then
    AOSPA_DISPLAY_VERSION+="$AOSPA_BUILDVERSION"
fi

# Prep for a clean build, if requested so
if [ "$FLAG_CLEAN_BUILD" = 'y' ]; then
        echo -e "${CLR_BLD_BLU}Cleaning output files left from old builds${CLR_RST}"
        echo -e ""
        m clobber "$CMD"
        [ -d "$DIR_ROOT/kernel_platform/out/" ] && rm -r "$DIR_ROOT/kernel_platform/out/"
fi

# Sync up, if asked to
if [ "$FLAG_SYNC" = 'y' ]; then
        echo -e "${CLR_BLD_BLU}Downloading the latest source files${CLR_RST}"
        echo -e ""
        repo sync -j"$JOBS" -c --current-branch --no-tags
fi

# Check the starting time (of the real build process)
TIME_START=$(date +%s.%N)

# Friendly logging to tell the user everything is working fine is always nice
echo -e "${CLR_BLD_GRN}Building PredatorOS 1.0 ($AOSPA_DISPLAY_VERSION) for $DEVICE${CLR_RST}"
echo -e "${CLR_GRN}Start time: $(date)${CLR_RST}"
echo -e ""

# Lunch-time!
echo -e "${CLR_BLD_BLU}Lunching $DEVICE${CLR_RST} ${CLR_CYA}(Including dependencies sync)${CLR_RST}"
echo -e ""
lunch "aospa_$DEVICE-$BUILD_TYPE"
AOSPA_VERSION="$(get_build_var AOSPA_VERSION)-$(date -u +%H%M)"
AOSPA_BUILD_VARIANT="$(get_build_var AOSPA_BUILD_VARIANT)"

# Tag GMS packages so they can't be mistaken for vanilla ones. Taken from what the product
# resolved rather than from the flags, since a device can set TARGET_DISABLES_GMS itself.
if [ "$(get_build_var TARGET_DISABLES_GMS)" != "true" ]; then
    AOSPA_BUILD_FLAVOR=gms
    AOSPA_VERSION+="-gms"
else
    AOSPA_BUILD_FLAVOR=vanilla
fi
echo -e "${CLR_CYA}Build flavor: ${AOSPA_BUILD_FLAVOR}${CLR_RST}"

# Where the packages are served from. {device}, {version} and {filename} are substituted.
# Assigned rather than defaulted with :=, whose own closing brace would end at the first one
# in the URL and leave it truncated.
if [ -z "$AOSPA_OTA_URL" ]; then
    AOSPA_OTA_URL='https://sourceforge.net/projects/predatoros/files/{device}/{filename}/download'
fi
if [ -z "$AOSPA_DELTA_OTA_URL" ]; then
    AOSPA_DELTA_OTA_URL='https://github.com/PredatorOS/OTA/releases/download/{version}/{filename}'
fi

# --delta auto resolves the newest published target_files.zip (from local hot cache
# or SourceForge/configured archive backend); gracefully builds full-only on first release.
if [ "$DELTA_TARGET_FILES" = "auto" ]; then
    echo -e "${CLR_BLD_BLU}Resolving latest base target_files for ${DEVICE}${CLR_RST}"
    DELTA_TARGET_FILES="$("$DIR_ROOT"/vendor/aospa/build/tools/publish_ota.sh \
        --pull-base "$DEVICE" --print-path --allow-missing)"
    checkExit
    if [ -n "$DELTA_TARGET_FILES" ]; then
        echo -e "${CLR_BLD_GRN}Delta base:${CLR_RST} ${DELTA_TARGET_FILES}"
    else
        echo -e "${CLR_BLD_CYA}No previous target_files found for ${DEVICE}; building full OTA only.${CLR_RST}"
    fi
fi

TARGET_KERNEL_OUT="$DIR_ROOT/$(get_build_var KERNEL_PREBUILT_DIR)"
TARGET_KERNEL_VERSION="$(get_build_var TARGET_KERNEL_VERSION)"
# kernel_platform variant: gki on 6.1 targets, perf or consolidate on 6.6 ones
TARGET_KERNEL_VARIANT="$(get_build_var TARGET_KERNEL_VARIANT)"
checkExit
echo -e ""

# Perform installclean, if requested so
if [ "$FLAG_INSTALLCLEAN_BUILD" = 'y' ]; then
	echo -e "${CLR_BLD_BLU}Cleaning compiled image files left from old builds${CLR_RST}"
	echo -e ""
	m installclean "$CMD"
fi

# Build away!
echo -e "${CLR_BLD_BLU}Starting compilation${CLR_RST}"
echo -e ""

# Build kernel platform if it exists and the kernel version is supported
if [ -d "$DIR_ROOT/kernel_platform/" ] && (
   [ "${TARGET_KERNEL_VERSION}" != "4.4" ] &&
   [ "${TARGET_KERNEL_VERSION}" != "4.9" ] &&
   [ "${TARGET_KERNEL_VERSION}" != "4.14" ] &&
   [ "${TARGET_KERNEL_VERSION}" != "4.19" ] &&
   [ "${TARGET_KERNEL_VERSION}" != "5.4" ] ); then

    EXTRA_KERNEL_FLAGS=""
    if [ "${BUILD_TYPE}" = "user" ]; then
        EXTRA_KERNEL_FLAGS+=' LTO="full"'
    fi
    if [ "${BUILD_TYPE}" != "user" ]; then
        EXTRA_KERNEL_FLAGS+=' LZ4_RAMDISK_COMPRESS_ARGS="--fast" LTO="thin"'
    fi
    if [ "${FLAG_CLEAN_BUILD}" = 'y' ] || [ "${FLAG_INSTALLCLEAN_BUILD}" = 'y' ]; then
        EXTRA_KERNEL_FLAGS+=' RECOMPILE_KERNEL=1'
        [ -d "${TARGET_KERNEL_OUT}" ] && rm -r "${TARGET_KERNEL_OUT}"
    fi
    eval "${EXTRA_KERNEL_FLAGS}" ANDROID_KERNEL_OUT="${TARGET_KERNEL_OUT}" KERNEL_VARIANT="${TARGET_KERNEL_VARIANT:-gki}" ./kernel_platform/build/android/prepare_vendor.sh
fi

# Detect inline signing (vendor/aospa-priv/keys/keys.mk). When active, APKs and APEXes
# are already signed during compilation; skip sign_target_files_apks if -s points to the
# same inline keys dir (whose APEX keys use LineageOS *.certificate.override naming).
INLINE_SIGNING=n
if [ -f "$DIR_ROOT/vendor/aospa-priv/keys/releasekey.pk8" ] && \
   [ -f "$DIR_ROOT/vendor/aospa-priv/keys/platform.pk8" ] && \
   [ -f "$DIR_ROOT/vendor/aospa-priv/keys/Android.bp" ]; then
    INLINE_SIGNING=y
fi

if [ -n "${KEY_MAPPINGS}" ]; then
    KEY_MAPPINGS="${KEY_MAPPINGS%/}"
    if [ "$INLINE_SIGNING" = 'y' ] && [ -f "$KEY_MAPPINGS/keys.mk" ] && [ ! -f "$KEY_MAPPINGS/com.android.art.pk8" ]; then
        echo -e "${CLR_CYA}Inline signing active via $KEY_MAPPINGS/keys.mk — skipping sign_target_files_apks${CLR_RST}"
        KEY_MAPPINGS=""
    fi
fi

# Build a specific module(s)
if [ "${MODULES}" ]; then
    m ${MODULES[@]} "$CMD"
    checkExit

# Build signed rom package if specified
elif [ "${KEY_MAPPINGS}" ]; then
    # Set sign key password file if specified
    if [ "${PWFILE}" ]; then
        export ANDROID_PW_FILE=$PWFILE
    fi

    # Make target-files-package
    m otatools target-files-package "$CMD"

    checkExit

    echo -e "${CLR_BLD_BLU}Signing target files apks${CLR_RST}"
    TARGET_FILES="$OUT"/obj/PACKAGING/target_files_intermediates/aospa_$DEVICE-target_files.zip

    # APEXes name their own keys on the command line; the list is built from the package
    # being signed so it follows the APEXes the build actually produced.
    EXTRA_SIGN_ARGS="$(python3 "$DIR_ROOT"/vendor/aospa/build/tools/gen_sign_args.py \
        "$TARGET_FILES" "$KEY_MAPPINGS")"
    checkExit

    sign_target_files_apks -o -d $KEY_MAPPINGS $EXTRA_SIGN_ARGS \
        "$TARGET_FILES" \
        $AOSPA_VERSION-$DEVICE-signed-target_files.zip

    checkExit

    echo -e "${CLR_BLD_BLU}Generating signed install package${CLR_RST}"
    ota_from_target_files -k $KEY_MAPPINGS/releasekey \
        --block ${INCREMENTAL} \
        $AOSPA_VERSION-$DEVICE-signed-target_files.zip \
        $AOSPA_VERSION-$DEVICE.zip

    checkExit

    if [ "$DELTA_TARGET_FILES" ]; then
        # die if base target doesn't exist
        if [ ! -f "$DELTA_TARGET_FILES" ]; then
                echo -e "${CLR_BLD_RED}Delta error: base target files don't exist ($DELTA_TARGET_FILES)${CLR_RST}"
                exit 1
        fi
        ota_from_target_files -k $KEY_MAPPINGS/releasekey \
            --block --incremental_from $DELTA_TARGET_FILES \
            --full_ota_partitions=boot,init_boot,recovery,vbmeta \
            $AOSPA_VERSION-$DEVICE-signed-target_files.zip \
            $AOSPA_VERSION-$DEVICE-delta.zip
        checkExit
    fi

    if [ "$FLAG_IMG_ZIP" = 'y' ]; then
        echo -e "${CLR_BLD_BLU}Generating signed fastboot package${CLR_RST}"
        img_from_target_files \
            $AOSPA_VERSION-$DEVICE-signed-target_files.zip \
            $AOSPA_VERSION-$DEVICE-image.zip
        checkExit
    fi
# Build target-files-package for imgzip, delta OTA, or inline-signed public releases
elif [ "$FLAG_IMG_ZIP" = 'y' ] || [ -n "$DELTA_TARGET_FILES" ] || \
     { [ "$INLINE_SIGNING" = 'y' ] && [[ "${AOSPA_BUILD_VARIANT}" =~ ^(beta|official|stable)$ ]]; }; then
    m otatools target-files-package "$CMD"

    checkExit

    TARGET_FILES="$OUT"/obj/PACKAGING/target_files_intermediates/aospa_$DEVICE-target_files.zip
    cp -f "$TARGET_FILES" "$AOSPA_VERSION-$DEVICE-target_files.zip"

    echo -e "${CLR_BLD_BLU}Generating install package${CLR_RST}"
    ota_from_target_files --block \
        "$TARGET_FILES" \
        "$AOSPA_VERSION-$DEVICE.zip"

    checkExit

    if [ "$DELTA_TARGET_FILES" ]; then
        # die if base target doesn't exist
        if [ ! -f "$DELTA_TARGET_FILES" ]; then
                echo -e "${CLR_BLD_RED}Delta error: base target files don't exist ($DELTA_TARGET_FILES)${CLR_RST}"
                exit 1
        fi
        echo -e "${CLR_BLD_BLU}Generating delta install package${CLR_RST}"
        ota_from_target_files --block --incremental_from "$DELTA_TARGET_FILES" \
            --full_ota_partitions=boot,init_boot,recovery,vbmeta \
            "$TARGET_FILES" \
            "$AOSPA_VERSION-$DEVICE-delta.zip"
        checkExit
    fi

    if [ "$FLAG_IMG_ZIP" = 'y' ]; then
        echo -e "${CLR_BLD_BLU}Generating fastboot package${CLR_RST}"
        img_from_target_files \
            "$TARGET_FILES" \
            "$AOSPA_VERSION-$DEVICE-image.zip"
        checkExit
    fi

else
    m otapackage "$CMD"

    checkExit

    cp -f $OUT/aospa_$DEVICE-ota.zip $OUT/$AOSPA_VERSION-$DEVICE.zip
    echo "Package Complete: $OUT/$AOSPA_VERSION-$DEVICE.zip"
fi
echo -e ""

# Write the updater's feed for a public release, and show it: it has to be committed to the OTA
# repo before anyone is offered the build, so it is printed rather than left to be found.
case "${AOSPA_BUILD_VARIANT}" in
    beta|official|stable)
        OTA_PACKAGE="$AOSPA_VERSION-$DEVICE.zip"
        [ -f "$OTA_PACKAGE" ] || OTA_PACKAGE="$OUT/$AOSPA_VERSION-$DEVICE.zip"
        if [ -f "$OTA_PACKAGE" ]; then
            echo -e "${CLR_BLD_BLU}Generating updater JSON${CLR_RST}"
            # A delta built with --delta goes in the same entry; the updater offers it to
            # devices on the base build and the full package to everyone else.
            DELTA_PACKAGE=""
            if [ "$DELTA_TARGET_FILES" ] && [ -f "$AOSPA_VERSION-$DEVICE-delta.zip" ]; then
                DELTA_PACKAGE="$AOSPA_VERSION-$DEVICE-delta.zip"
            fi
            python3 "$DIR_ROOT"/vendor/aospa/build/tools/gen_ota_json.py \
                "$OTA_PACKAGE" $DELTA_PACKAGE \
                --type "$AOSPA_BUILD_VARIANT" \
                --url "$AOSPA_OTA_URL" \
                --delta-url "$AOSPA_DELTA_OTA_URL" \
                -o "$DEVICE.json"
            checkExit
            echo -e ""
            echo -e "${CLR_BLD_BLU}Generated $DEVICE.json (run vendor/aospa/build/tools/publish_ota.sh $DEVICE to upload & auto-commit to PredatorOS/OTA):${CLR_RST}"
            cat "$DEVICE.json"
            echo -e ""
        fi
        ;;
esac

# Check the finishing time
TIME_END=$(date +%s.%N)

# Log those times at the end as a fun fact of the day
echo -e "${CLR_BLD_GRN}Total time elapsed:${CLR_RST} ${CLR_GRN}$(echo "($TIME_END - $TIME_START) / 60" | bc) minutes ($(echo "$TIME_END - $TIME_START" | bc) seconds)${CLR_RST}"
echo -e ""

exit 0
