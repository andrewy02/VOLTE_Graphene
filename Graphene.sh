#!/bin/bash

# ==============================================================================
# GrapheneOS Custom Builder v46 (Hybrid Single/Dual Edition)
#
# 1. SIM_MODE="SINGLE": Injects the exact copy-pasted blocks from the Official Guide.
# 2. SIM_MODE="DUAL": Injects separated PSS (SIM1) and DS.PSS (SIM2) logic independently.
# 3. STANDARD: Strictly follows the 5-step Tensor Patch guide (No XML edits).
# 4. SAFETY: Key restore/backup, concurrency lock, and Updater app excluded.
# ==============================================================================

set -e

# --- [Step 0: Prevent Concurrent Execution] ---
LOCKFILE="/tmp/grapheneos_builder.lock"
exec 200>"$LOCKFILE"
flock -n 200 || {
    echo "❌ Error: The script is already running!"
    exit 1
}
echo "🔒 Execution lock activated."

# --- [User Settings] ---
DEVICE="shiba"               # Pixel 8

# Set SIM_MODE to "SINGLE" (1 Carrier) or "DUAL" (2 Carriers)
SIM_MODE="SINGLE"            

# Carrier configurations (Use "SKT", "KT", or "LGU")
CARRIER_SIM1="LGU"           # Used for both SINGLE and DUAL
CARRIER_SIM2="SKT"           # Only used if SIM_MODE="DUAL"

GOS_ROOT="$HOME/Builds/grapheneos"
USER_NAME=$(whoami)
GROUP_NAME=$(id -gn)

# --- [Step 1: Check Version Information] ---
echo ">>> [1/7] Checking version information..."
LATEST_TAG=$(curl -sL -k -4 "https://releases.grapheneos.org/${DEVICE}-stable" | awk '{print $1}' | tr -cd '0-9')
if [ -z "$LATEST_TAG" ]; then
    LATEST_TAG=$(curl -sL -k -4 "https://grapheneos.org/releases" | grep -oP "${DEVICE}-factory-\K+" | head -n 1 | tr -cd '0-9')
fi
echo "✅ Target version: $LATEST_TAG"
TODAY_BUILD=$(date +%Y%m%d00)

# --- [Step 2: Prevent Duplicate Builds] ---
EXISTING_FILE="$GOS_ROOT/releases/$TODAY_BUILD/release-$DEVICE-$TODAY_BUILD/${DEVICE}-factory-${TODAY_BUILD}.zip"
if [ -f "$EXISTING_FILE" ]; then
    echo "🎉 [Skip] Today's build ($TODAY_BUILD) is already completed."
    exit 0
fi

# --- [Step 3: Obtain Admin Privileges & Prepare Source] ---
echo ">>> [3/7] Preparing source and environment..."
sudo -v
keep_sudo_alive() {
    while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &
}
keep_sudo_alive
SUDO_PID=$!
trap 'kill "$SUDO_PID" 2>/dev/null' EXIT

if [ ! -d "$GOS_ROOT" ]; then mkdir -p "$GOS_ROOT"; fi
cd "$GOS_ROOT"

CURRENT_TAG="none"
if [ -d ".repo/manifests" ]; then
    cd .repo/manifests
    CURRENT_TAG=$(git describe --tags --exact-match 2>/dev/null || echo "none")
    cd ../..
fi

if [ "$CURRENT_TAG" == "$LATEST_TAG" ]; then
    echo "✅ [Resume] Source is up-to-date"
    SKIP_SYNC=true
    SKIP_CLEAN=true
else
    echo "🔄 [Update] Source update required"
    SKIP_SYNC=false
    SKIP_CLEAN=false
fi

if [ "$SKIP_SYNC" = false ]; then
    repo init -u https://github.com/GrapheneOS/platform_manifest.git -b "refs/tags/$LATEST_TAG"
    repo sync -j$(nproc) --force-sync
fi

# 3-1. Restore Vendor files
VENDOR_DIR="vendor/google_devices/$DEVICE"
if [ ! -d "$VENDOR_DIR" ] || [ -z "$(ls -A $VENDOR_DIR 2>/dev/null)" ]; then
    echo "⚠️  Restoring Vendor folder using Adevtool..."
    yarn --cwd vendor/adevtool/ install
    vendor/adevtool/bin/run generate-all -d "$DEVICE"
    chmod -R u+w "vendor/google_devices/$DEVICE"
fi

# 3-2. Key Restore/Generate/Backup
KEY_DIR="keys/$DEVICE"
BACKUP_DIR="backups"
REQUIRED_KEYS="releasekey platform shared media networkstack bluetooth sdk_sandbox gmscompat_lib nfc"
CN="GrapheneOS"
mkdir -p "$KEY_DIR" "$BACKUP_DIR"

if [ ! -f "$KEY_DIR/releasekey.pk8" ]; then
    LATEST_BACKUP=$(ls -t "$BACKUP_DIR"/keys_${DEVICE}_*.tar.gz 2>/dev/null | head -n 1)
    if [ -n "$LATEST_BACKUP" ]; then
        echo "🔄 Restoring key backup: $LATEST_BACKUP"
        tar -xzf "$LATEST_BACKUP" -C keys
    fi
fi

for key in $REQUIRED_KEYS; do
    if [ ! -f "$KEY_DIR/$key.pk8" ]; then
        openssl genrsa -out "$KEY_DIR/$key.pem" 4096 2>/dev/null
        openssl req -new -x509 -key "$KEY_DIR/$key.pem" -out "$KEY_DIR/$key.x509.pem" -days 10000 -subj "/CN=$CN/" 2>/dev/null
        openssl pkcs8 -topk8 -in "$KEY_DIR/$key.pem" -out "$KEY_DIR/$key.pk8" -outform DER -nocrypt 2>/dev/null
        rm "$KEY_DIR/$key.pem"
    fi
done
if [ ! -f "$KEY_DIR/avb.pem" ]; then
    openssl genrsa 4096 2>/dev/null | openssl pkcs8 -topk8 -nocrypt -out "$KEY_DIR/avb.pem"
    external/avb/avbtool.py extract_public_key --key "$KEY_DIR/avb.pem" --output "$KEY_DIR/avb_pkmd.bin"
fi
if [ ! -f "$KEY_DIR/id_ed25519" ]; then
    ssh-keygen -t ed25519 -f "$KEY_DIR/id_ed25519" -N "" > /dev/null 2>&1
fi

BACKUP_FILE="$BACKUP_DIR/keys_${DEVICE}_$(date +%Y%m%d_%H%M%S).tar.gz"
tar -czf "$BACKUP_FILE" -C keys "$DEVICE"
echo "✅ Key backup completed."

# --- [Step 4: Apply Tensor Patch] ---
echo ">>> [4/7] Applying Tensor Patch (Mode: $SIM_MODE)..."
VENDOR_PATH="vendor/google_devices/$DEVICE"

echo " - (1/5) Creating write_at_cmd.sh..."
cat <<'EOF' | sudo tee "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
#!/vendor/bin/sh
sleep 5
# --- [Base VoLTE Config] ---
echo -e 'AT+GOOGSETNV="UL3.Cap.Phych.supp_of_fdpch",0,"01,00,00,00"\r
AT+GOOGSETNV="UL3.Cap.Phych.supp_of_Efdpch",0,"01,00,00,00"\r
AT+GOOGSETNV="UL3.Cap.Phych.supp_ul_dtx",0,"00"\r
AT+GOOGSETNV="UL3.Cap.Phych.slotFormat4",0,"00,00,00,00"\r
AT+GOOGSETNV="UL3.Cap.Multi.supp_IRAT PS HO to E-UTRA",0,"01"\r
AT+GOOGSETNV="UL3.Cap.MultiCellSupport_DC_HSDPA",0,"01"\r
AT+GOOGSETNV="UL3.Etc.FastDormancyT323Rel8Support",0,"01,00,00,00"\r
AT+GOOGSETNV="UECAPA_INTRA_FREQ_SI_ACQ_FOR_HO",0,"01"\r
AT+GOOGSETNV="UECAPA_INTER_FREQ_SI_ACQ_FOR_HO",0,"01"\r
AT+GOOGSETNV="UECAPA_UTRAN_SI_ACQ_FOR_HO",0,"01"\r
AT+GOOGSETNV="UECAPA_PDCP_ROHC_PROFILES",3,"00"\r
AT+GOOGSETNV="UECAPA_REL10_FOURLAYER_TM3TM4",0,"01"\r
AT+GOOGSETNV="UECAPA_REL10_ORIG_FOURLAYER_TM3TM4",0,"01"\r
AT+GOOGSETNV="UECAPA_REL10_CA_INDEX",0,"01,00,00,00"\r
AT+GOOGSETNV="UECAPA_REL10_MIMO_CAPA_DL",0,"01"\r
AT+GOOGSETNV="UECAPA_REL10_MIMO_CAPA_UL",0,"02"\r
AT+GOOGSETNV="UECAPA_REL10_MODIFIED_MPR_BEHAVIOR",0,"00,00,00,C0"\r
AT+GOOGSETNV="UECAPA_REL10_FGI103",0,"01"\r
AT+GOOGSETNV="UECAPA_REL12_EXTENDED_MAX_MEASID_SUPPORT",0,"01"\r
AT+GOOGSETNV="UECAPA_REL14_DIFF_FALLBACKCOMB",0,"01"\r
AT+GOOGSETNV="NR.CONFIG.MODE",0,"01"\r
AT+GOOGSETNV="NR.ENDC.MODE",0,"11"\r
AT+GOOGSETNV="DS.NR.CONFIG.MODE",0,"01"\r
AT+GOOGSETNV="DS.NR.ENDC.MODE",0,"11"\r
AT+GOOGSETNV="NASU.NR.CONFIG.MODE",0,"01"\r
AT+GOOGSETNV="DS.NASU.NR.CONFIG.MODE",0,"01"\r
AT+GOOGSETNV="!NRCAPA.Switch.DssFeature",0,"01"\r
AT+GOOGSETNV="!NRCAPA.Gen.DynamicPowerSharing",0,"01"\r
AT+GOOGSETNV="PSS.AIMS.DYNAMIC_OPERATORSPEC_FLAG",0,"01"\r
AT+GOOGSETNV="PSS.AIMS.ENABLE.RPORT-InVia-Header",0,"01"\r
AT+GOOGSETNV="PSS.AIMS.Payload-EVS",0,"6E"\r
AT+GOOGSETNV="PSS.AIMS.Audio.Media.RS",0,"00,00,00,00"\r
AT+GOOGSETNV="PSS.AIMS.Audio.Media.RR",0,"20,03,00,00"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-EVS",0,"6E"\r
AT+GOOGSETNV="DS.PSS.AIMS.Audio.Media.RS",0,"00,00,00,00"\r
AT+GOOGSETNV="DS.PSS.AIMS.Audio.Media.RR",0,"20,03,00,00"\r
AT+GOOGSETNV="DS.PSS.AIMS.ENABLE.RPORT-InVia-Header",0,"01"\r
AT+GOOGSETNV="DS.PSS.AIMS.DYNAMIC_OPERATORSPEC_FLAG",0,"01"\r
AT+GOOGSETNV="DS.PSS.AIMS.ACCESSTYPE.SUPPORT",0,"00"\r
AT+GOOGSETNV="!NRSM.MsSupportLocalAddrTFTRequest",0,"01"\r
AT+GOOGSETNV="!SAEL3.PCO_IPV4_MTU_MAX_SIZE",0,"DC,05"\r
AT+GOOGSETNV="!SAEL3.IMS_PCO_IPV4_MTU_MAX_SIZE",0,"DC,05"\r
AT+GOOGSETNV="!SAEL3.EXTPCO_REQUEST",0,"01"\r
AT+GOOGSETNV="!SAEL3.ENABLE_GUARD_T_FOR_WAIT_ATTACHAPN",0,"01"\r
AT+GOOGSETNV="!SAEL3.DISABLE_IPV4_MTU_IN_PCO",0,"01"\r
AT+GOOGSETNV="!SAEL3.Dual_IP_PDP",0,"01"\r
AT+GOOGSETNV="!SAEL3.PDN_SM_PDU_DN_REQ_CONTAINER",0,"00"\r
AT+GOOGSETNV="!SAEL3_DS.PCO_IPV4_MTU_MAX_SIZE",0,"DC,05"\r
AT+GOOGSETNV="!SAEL3_DS.IMS_PCO_IPV4_MTU_MAX_SIZE",0,"DC,05"\r
AT+GOOGSETNV="!SAEL3_DS.EXTPCO_REQUEST",0,"01"\r
AT+GOOGSETNV="!SAEL3_DS.ENABLE_GUARD_T_FOR_WAIT_ATTACHAPN",0,"01"\r
AT+GOOGSETNV="!SAEL3_DS.DISABLE_IPV4_MTU_IN_PCO",0,"01"\r
AT+GOOGSETNV="HCOMMON.MM.LCS_VA_capability",0,"01"\r
AT+GOOGSETNV="NASL3.MM.umts_fdd",0,"01"\r
AT+GOOGSETNV="NASL3.MM.GeranFeaturePack1",0,"01"\r
AT+GOOGSETNV="NASL3.MM.gea_algorithms",1,"00"\r
AT+GOOGSETNV="NASL3.SM.NW Initiated Secondary PDP Activation Support",0,"01"\r
AT+GOOGSETNV="ds_NASL3.MM.umts_fdd",0,"01"\r
AT+GOOGSETNV="ds_NASL3.MM.GeranFeaturePack1",0,"01"\r
AT+GOOGSETNV="ds_NASL3.MM.gea_algorithms",1,"00"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF

if [ "$SIM_MODE" == "SINGLE" ]; then
    echo " - Mode: SINGLE. Injecting exact official guide block for $CARRIER_SIM1..."
    
    if [ "$CARRIER_SIM1" == "KT" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="PSS.AIMS.Video.Codec.H264.Baseline.Profile",0,"08"\r
AT+GOOGSETNV="PSS.AIMS.Audio.Capability",0,"01"\r
AT+GOOGSETNV="PSS.AIMS.Call.End.Condition",0,"0E"\r
AT+GOOGSETNV="!SAEL3.CATS_enabled",0,"01"\r
AT+GOOGSETNV="NASL3.MM.Enable_Quick_Rollback_To_Lte_Pdp",0,"01"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    fi

    if [ "$CARRIER_SIM1" == "SKT" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",0,"64"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",1,"FF"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",0,"62"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",1,"FF"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF",0,"65"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF.WB",0,"67"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    elif [ "$CARRIER_SIM1" == "KT" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",0,"62"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",1,"61"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",0,"65"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",1,"64"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF",0,"66"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF.WB",0,"63"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",0,"62"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",1,"61"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRNB",0,"65"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRNB",1,"64"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF",0,"66"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF.WB",0,"63"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    elif [ "$CARRIER_SIM1" == "LGU" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",0,"64"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",1,"FF"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",1,"FF"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF",0,"65"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF.WB",0,"6B"\r
AT+GOOGSETNV="PSS.AIMS.Audio.Media.RR",0,"9C,04,00,00"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",0,"64"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",1,"FF"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRNB",1,"FF"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF",0,"65"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF.WB",0,"6B"\r
AT+GOOGSETNV="DS.PSS.AIMS.Audio.Media.RR",0,"9C,04,00,00"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    fi

elif [ "$SIM_MODE" == "DUAL" ]; then
    echo " - Mode: DUAL. Injecting separated logic for SIM1($CARRIER_SIM1) and SIM2($CARRIER_SIM2)..."

    # Inject KT Base Config if either SIM is KT
    if [[ "$CARRIER_SIM1" == "KT" || "$CARRIER_SIM2" == "KT" ]]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="PSS.AIMS.Video.Codec.H264.Baseline.Profile",0,"08"\r
AT+GOOGSETNV="PSS.AIMS.Audio.Capability",0,"01"\r
AT+GOOGSETNV="PSS.AIMS.Call.End.Condition",0,"0E"\r
AT+GOOGSETNV="!SAEL3.CATS_enabled",0,"01"\r
AT+GOOGSETNV="NASL3.MM.Enable_Quick_Rollback_To_Lte_Pdp",0,"01"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    fi

    # Inject SIM1 (USIM) PSS Block
    if [ "$CARRIER_SIM1" == "SKT" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",0,"64"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",1,"FF"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",0,"62"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",1,"FF"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF",0,"65"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF.WB",0,"67"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    elif [ "$CARRIER_SIM1" == "KT" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",0,"62"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",1,"61"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",0,"65"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",1,"64"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF",0,"66"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF.WB",0,"63"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    elif [ "$CARRIER_SIM1" == "LGU" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",0,"64"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRWB",1,"FF"\r
AT+GOOGSETNV="PSS.AIMS.Payload-AMRNB",1,"FF"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF",0,"65"\r
AT+GOOGSETNV="PSS.AIMS.Payload-DTMF.WB",0,"6B"\r
AT+GOOGSETNV="PSS.AIMS.Audio.Media.RR",0,"9C,04,00,00"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    fi

    # Inject SIM2 (eSIM) DS.PSS Block
    if [ "$CARRIER_SIM2" == "SKT" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",0,"64"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",1,"FF"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRNB",0,"62"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRNB",1,"FF"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF",0,"65"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF.WB",0,"67"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    elif [ "$CARRIER_SIM2" == "KT" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",0,"62"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",1,"61"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRNB",0,"65"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRNB",1,"64"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF",0,"66"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF.WB",0,"63"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    elif [ "$CARRIER_SIM2" == "LGU" ]; then
        cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
echo -e 'AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",0,"64"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-AMRWB",1,"FF"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF",0,"65"\r
AT+GOOGSETNV="DS.PSS.AIMS.Payload-DTMF.WB",0,"6B"\r
AT+GOOGSETNV="DS.PSS.AIMS.Audio.Media.RR",0,"9C,04,00,00"\r
AT+CFUN=0\rAT+CFUN=1\r' > /dev/umts_router
EOF
    fi
fi

cat <<'EOF' | sudo tee -a "$VENDOR_PATH/write_at_cmd.sh" > /dev/null
log -t VoLTE-Config "Korea VoLTE Script finished successfully."
EOF
sudo chmod +x "$VENDOR_PATH/write_at_cmd.sh"

# 2. Modify shiba.mk
echo " - (2/5) Modifying shiba.mk..."
if ! grep -q "write_at_cmd.sh" "$VENDOR_PATH/shiba.mk"; then
    echo "" | sudo tee -a "$VENDOR_PATH/shiba.mk" > /dev/null
    echo -e 'PRODUCT_COPY_FILES += \\\n vendor/google_devices/shiba/write_at_cmd.sh:vendor/bin/write_at_cmd.sh' | sudo tee -a "$VENDOR_PATH/shiba.mk" > /dev/null
fi

# 3. Modify init.pixel.rc
echo " - (3/5) Modifying init.pixel.rc..."
if ! grep -q "service write_at_cmd" "$VENDOR_PATH/proprietary/vendor/etc/init/init.pixel.rc"; then
    cat <<EOF | sudo tee -a "$VENDOR_PATH/proprietary/vendor/etc/init/init.pixel.rc" > /dev/null

service write_at_cmd /vendor/bin/write_at_cmd.sh
    class main
    user system
    group system
    oneshot
    disabled

on property:sys.boot_completed=1
    setprop persist.dbg.volte_avail_ovr 1
    start write_at_cmd
EOF
fi

# 4. Modify file_contexts
echo " - (4/5) Modifying SEPolicy (file_contexts)..."
if ! grep -q "write_at_cmd" "$VENDOR_PATH/sepolicy/vendor/file_contexts"; then
    echo "" | sudo tee -a "$VENDOR_PATH/sepolicy/vendor/file_contexts" > /dev/null
    echo "/vendor/bin/write_at_cmd.sh u:object_r:write_at_cmd_exec:s0" | sudo tee -a "$VENDOR_PATH/sepolicy/vendor/file_contexts" > /dev/null
fi

# 5. Create write_at_cmd.te
echo " - (5/5) Creating SEPolicy (write_at_cmd.te)..."
cat <<EOF | sudo tee "$VENDOR_PATH/sepolicy/vendor/write_at_cmd.te" > /dev/null
type write_at_cmd, domain;
type write_at_cmd_exec, exec_type, vendor_file_type, file_type;

init_daemon_domain(write_at_cmd)

allow write_at_cmd radio_device:chr_file { rw_file_perms ioctl };
allow write_at_cmd logd:fd use;
allow write_at_cmd logd_socket:sock_file write;
allow shell write_at_cmd_exec:file getattr;
allow write_at_cmd shell_exec:file execute_no_trans;
allow write_at_cmd toolbox_exec:file { read getattr execute open };
get_prop(write_at_cmd, telephony_status_prop)
allow write_at_cmd vendor_toolbox_exec:file { execute execute_no_trans read open };
EOF

echo "✅ All patches applied successfully."

# --- [Step 5: Proceed with Build] ---
echo ">>> [5/7] Starting build process..."
sudo chown -R $USER_NAME:$GROUP_NAME vendor/google_devices
sudo chmod -R u+w vendor/google_devices
source build/envsetup.sh
lunch "${DEVICE}-cur-user"

if [ "$SKIP_CLEAN" = false ]; then
    echo " - 🧹 Cleaning previous build artifacts (installclean)..."
    make installclean
fi

export OFFICIAL_BUILD=false
echo " - 🚀 Running main build (vendorboot, vendorkernelboot, target-files-package)..."
m -j$(nproc) vendorbootimage vendorkernelbootimage target-files-package

if [ $? -ne 0 ]; then
    echo "❌ Main build failed. Please check the logs."
    exit 1
fi

echo " - 🛠️ Building OTA Tools (otatools-package)..."
m -j$(nproc) otatools-package

if [ $? -ne 0 ]; then
    echo "❌ OTA Tools build failed."
    exit 1
fi

# --- [Step 6: Finalize and Sign] ---
echo ">>> [6/7] Finalizing and signing releases..."
script/finalize.sh
script/generate-release.sh "$DEVICE" "$TODAY_BUILD"

if [ $? -eq 0 ]; then
    echo "🎉 Build and signing completed successfully!"
    echo "   Find your files at: releases/$TODAY_BUILD/release-$DEVICE-$TODAY_BUILD"
else
    echo "❌ Release signing failed."
    exit 1
fi
