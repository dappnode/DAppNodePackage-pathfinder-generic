#!/bin/bash
set -e

# Configuration
NETWORK="${PATHFINDER_NETWORK:-mainnet}"
DATA_DIR="${DATA_DIR:-/usr/share/pathfinder/data}"

# Network mapping
case "$NETWORK" in
  mainnet)
    BASE="mainnet"
    SEARCH_PATTERN="mainnet_"
    ;;
  sepolia* | testnet-sepolia)
    BASE="testnet-sepolia"
    # Handle both naming patterns: sepolia-testnet_ and testnet-sepolia_
    SEARCH_PATTERN="(sepolia-testnet_|testnet-sepolia_)"
    ;;
  *)
    echo "Unknown network: $NETWORK"
    exec pathfinder "$@"
    ;;
esac

TARGET_DB="${DATA_DIR}/${BASE}.sqlite"

# Read by the healthcheck (node-status) to report the snapshot download and extraction before
# Pathfinder serves its RPC
NODE_STATUS_DIR=/tmp/node-status
SNAPSHOT_MARKER="${NODE_STATUS_DIR}/snapshot"

# A marker left by a container that was killed mid-download must not outlive that run
rm -f "${SNAPSHOT_MARKER}" || true

# Writes the snapshot marker atomically. It never fails, so it cannot stop this script (set -e).
# Arguments: PID of the rclone or zstd process, phase, size of the compressed snapshot in bytes
write_snapshot_marker() {
  {
    mkdir -p "${NODE_STATUS_DIR}" &&
      printf 'pid=%s\nphase=%s\nsize=%s\n' "$1" "$2" "$3" >"${SNAPSHOT_MARKER}.tmp" &&
      mv -f "${SNAPSHOT_MARKER}.tmp" "${SNAPSHOT_MARKER}"
  } 2>/dev/null || true
}

# Check if database already exists
if [ -f "$TARGET_DB" ] && [ -s "$TARGET_DB" ]; then
  echo "✅ Database already exists at $TARGET_DB, skipping download"
else
  echo "📥 Downloading latest ${BASE} snapshot..."
  
  # Create rclone config using OFFICIAL Pathfinder credentials
  mkdir -p /root/.config/rclone
  cat > /root/.config/rclone/rclone.conf << EOF
[pathfinder-snapshots]
type = s3
provider = Cloudflare
env_auth = false
access_key_id = 7635ce5752c94f802d97a28186e0c96d
secret_access_key = 529f8db483aae4df4e2a781b9db0c8a3a7c75c82ff70787ba2620310791c7821
endpoint = https://cbf011119e7864a873158d83f3304e27.r2.cloudflarestorage.com
acl = private
EOF

  # List available snapshots and find the latest one for our network
  echo "🔍 Finding latest snapshot for ${BASE}..."
  
  if [ "$NETWORK" = "mainnet" ]; then
    # For mainnet, find latest mainnet_ file
    SNAPSHOT_LINE=$(rclone ls pathfinder-snapshots:pathfinder-snapshots/ | \
      grep "mainnet_.*\.sqlite\.zst" | \
      grep -v "_archive" | \
      sort -k2 | \
      tail -1)
  else
    # For sepolia, find latest from both naming patterns
    SNAPSHOT_LINE=$(rclone ls pathfinder-snapshots:pathfinder-snapshots/ | \
      grep -E "(sepolia-testnet_|testnet-sepolia_).*\.sqlite\.zst" | \
      grep -v "_archive" | \
      sort -k2 | \
      tail -1)
  fi
  # rclone ls prints "<size in bytes> <name>"; the size lets the healthcheck measure progress
  SNAPSHOT_FILE=$(echo "$SNAPSHOT_LINE" | awk '{print $2}')
  SNAPSHOT_SIZE=$(echo "$SNAPSHOT_LINE" | awk '{print $1}')
  
  if [ -z "$SNAPSHOT_FILE" ]; then
    echo "❌ No snapshot found for network: $NETWORK"
    echo "🚀 Starting Pathfinder without snapshot..."
  else
    echo "⏬ Downloading $SNAPSHOT_FILE..."
    # In the background only so that its PID can vouch for the marker; set -e still stops on failure
    rclone copy -P "pathfinder-snapshots:pathfinder-snapshots/$SNAPSHOT_FILE" . &
    SNAPSHOT_PID=$!
    write_snapshot_marker "$SNAPSHOT_PID" "Downloading snapshot" "$SNAPSHOT_SIZE"
    wait "$SNAPSHOT_PID"
    
    # Verify download
    if [ ! -f "$SNAPSHOT_FILE" ] || [ ! -s "$SNAPSHOT_FILE" ]; then
      echo "❌ Download failed. Starting Pathfinder without snapshot..."
    else
      echo "⏳ Decompressing snapshot..."
      zstd -T0 -d "$SNAPSHOT_FILE" -o "${BASE}.sqlite" &
      SNAPSHOT_PID=$!
      write_snapshot_marker "$SNAPSHOT_PID" "Extracting snapshot" "$SNAPSHOT_SIZE"
      wait "$SNAPSHOT_PID"
      
      # Move to target location
      mkdir -p "$DATA_DIR"
      mv "${BASE}.sqlite" "$TARGET_DB"
      rm -f "$SNAPSHOT_FILE"
      
      echo "✅ Database restored to $TARGET_DB"
    fi
  fi
fi

rm -f "${SNAPSHOT_MARKER}" || true

echo "🚀 Starting Pathfinder..."
exec pathfinder "$@"
