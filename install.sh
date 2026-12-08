#!/bin/sh
# Install natpmp-qbit on a Unifi Dream Machine (UDM/UDR)
#
# This script:
#   1. Copies the service files to /data/scripts/
#   2. Caches the natpmpc debs to /data/debs/ for offline reinstall
#   3. Creates the on_boot.d hook (survives firmware updates, incl. natpmpc)
#   4. Enables and starts the service
#
# Run this from the repo directory on the UDM:
#   ssh root@<udm-ip>
#   cd /data/scripts/udm-natpmp-qbit   # or wherever you cloned/copied
#   sh install.sh
set -eu

SCRIPTS_DIR="/data/scripts"
BOOT_DIR="/data/on_boot.d"
DEBS_DIR="/data/debs"

echo "Installing natpmp-qbit..."

# Create directories
mkdir -p "$SCRIPTS_DIR" "$BOOT_DIR"

# Copy files
cp natpmp-qbit.sh "$SCRIPTS_DIR/natpmp-qbit.sh"
cp natpmp-qbit.service "$SCRIPTS_DIR/natpmp-qbit.service"
chmod +x "$SCRIPTS_DIR/natpmp-qbit.sh"

# Cache the natpmpc debs so the on_boot hook can reinstall offline after a
# firmware wipe (the root FS is not persistent; /data is). Best-effort — the
# hook also falls back to apt if the debs aren't present.
if command -v natpmpc >/dev/null 2>&1; then
    mkdir -p "$DEBS_DIR"
    cp /var/cache/apt/archives/libnatpmp1_*.deb \
       /var/cache/apt/archives/natpmpc_*.deb \
       /var/cache/apt/archives/natpmp-utils_*.deb "$DEBS_DIR/" 2>/dev/null || true
fi

# Create env file from example if it doesn't exist
if [ ! -f "$SCRIPTS_DIR/natpmp-qbit.env" ]; then
    cp natpmp-qbit.env.example "$SCRIPTS_DIR/natpmp-qbit.env"
    echo ""
    echo ">>> IMPORTANT: Edit $SCRIPTS_DIR/natpmp-qbit.env with your values <<<"
    echo ""
fi

# Create on_boot.d hook (reinstalls the service after firmware updates).
# Firmware updates wipe the root FS, so natpmpc must be reinstalled too —
# prefer the debs cached in /data/debs/ (offline), fall back to apt.
cat > "$BOOT_DIR/10-natpmp-qbit.sh" << 'EOF'
#!/bin/sh
if ! command -v natpmpc >/dev/null 2>&1; then
    dpkg -i /data/debs/libnatpmp1_*.deb /data/debs/natpmpc_*.deb /data/debs/natpmp-utils_*.deb 2>/dev/null \
      || apt-get install -y natpmp-utils \
      || true
fi
cp /data/scripts/natpmp-qbit.service /etc/systemd/system/natpmp-qbit.service
systemctl daemon-reload
systemctl enable --now natpmp-qbit
EOF
chmod +x "$BOOT_DIR/10-natpmp-qbit.sh"

# Install and start now
cp "$SCRIPTS_DIR/natpmp-qbit.service" /etc/systemd/system/natpmp-qbit.service
systemctl daemon-reload
systemctl enable --now natpmp-qbit

echo "Done. Check status with: journalctl -u natpmp-qbit -f"
