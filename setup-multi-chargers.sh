#!/bin/bash
# Setup script for multiple EVerest charger simulations with Node-RED UIs

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

EVEREST_CORE_DIR=""

echo -e "${GREEN}=== EVerest Multi-Charger Simulation Setup ===${NC}\n"

# Determine script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Load configuration from file
CONFIG_FILE="${SCRIPT_DIR}/config/multi-charger.env"
if [ ! -f "$CONFIG_FILE" ]; then
    # Try old location for backwards compatibility
    CONFIG_FILE="${SCRIPT_DIR}/multi-charger.env"
fi

if [ -f "$CONFIG_FILE" ]; then
    echo -e "${GREEN}Loading configuration from $CONFIG_FILE${NC}"
    source "$CONFIG_FILE"
    DOCKER_BUILD_DIR="$EVEREST_CORE_DIR/applications/utils/docker/everest-docker-image"
else
    echo -e "${RED}Error: No config file found.${NC}"
    echo -e "${YELLOW}Copy config/multi-charger.env.example to config/multi-charger.env and customize it.${NC}"
    exit 1
fi

# Determine config source (templates or everest-core repo)
TEMPLATES_DIR="${SCRIPT_DIR}/config/templates"
USE_TEMPLATES=false

# Templates dir is required for control scripts (stop.sh, logs.sh, etc.)
if [ ! -d "$TEMPLATES_DIR" ]; then
    echo -e "${RED}Error: Templates directory not found at $TEMPLATES_DIR${NC}"
    exit 1
fi
missing_scripts=()
for f in stop.sh logs.sh restart.sh status.sh; do
    [ -f "$TEMPLATES_DIR/$f" ] || missing_scripts+=("$f")
done
if [ ${#missing_scripts[@]} -gt 0 ]; then
    echo -e "${RED}Error: Missing control scripts in $TEMPLATES_DIR: ${missing_scripts[*]}${NC}"
    exit 1
fi

# EVerest configs: prefer templates if complete, else fall back to everest-core repo
required_cfg=(config-sil-dc-flow.json)
if [[ "$OCPP_VERSION" == "2.0.1" ]]; then
    required_cfg+=(config-sil-ocpp201.yaml)
else
    required_cfg+=(config-sil-ocpp.yaml ocpp-config.json)
fi
missing_cfg=()
for f in "${required_cfg[@]}"; do
    [ -f "$TEMPLATES_DIR/$f" ] || missing_cfg+=("$f")
done
if [ ${#missing_cfg[@]} -eq 0 ]; then
    echo -e "${GREEN}Using EVerest configs from templates: $TEMPLATES_DIR${NC}"
    USE_TEMPLATES=true
    CONFIG_SOURCE="$TEMPLATES_DIR"
elif [ -d "$EVEREST_CORE_DIR" ]; then
    echo -e "${YELLOW}Templates incomplete (missing: ${missing_cfg[*]}), falling back to everest-core repo${NC}"
    USE_TEMPLATES=false
    CONFIG_SOURCE="$EVEREST_CORE_DIR"
else
    echo -e "${RED}Error: No usable EVerest config source!${NC}"
    echo -e "${YELLOW}Options:${NC}"
    echo "  1. Provide complete templates in: $TEMPLATES_DIR"
    echo "  2. Set EVEREST_CORE_DIR to point to everest-core repository"
    exit 1
fi

# Check if we can build (only needed for local builds)
if [[ "$IMAGE_NAME" != *"/"* ]] && ! docker images --format '{{.Repository}}' | grep -q "^${IMAGE_NAME}$"; then
    # Local build - need everest-core repo
    if [ ! -d "$EVEREST_CORE_DIR" ]; then
        echo -e "${RED}Error: Building locally requires everest-core directory${NC}"
        echo -e "${YELLOW}Set EVEREST_CORE_DIR in config/multi-charger.env or use Docker Hub image${NC}"
        exit 1
    fi
fi

# Validate inputs
if [[ -z "$CSMS_URL" ]]; then
    echo -e "${RED}Error: CSMS URL is required${NC}"
    exit 1
fi

# Build image reference, preserving any tag the user already supplied
if [[ "$IMAGE_NAME" == *":"* ]]; then
    IMAGE_REF="$IMAGE_NAME"
else
    IMAGE_REF="${IMAGE_NAME}:latest"
fi

# Default branch to build from when building locally
EVEREST_BRANCH="${EVEREST_BRANCH:-main}"

if ! [[ "$NUM_CHARGERS" =~ ^[0-9]+$ ]] || [ "$NUM_CHARGERS" -lt 1 ]; then
    echo -e "${RED}Error: Number of chargers must be a positive integer${NC}"
    exit 1
fi

# Resource prefix for Docker names and the output folder, derived from CHARGER_PREFIX.
# Compose project names allow only lowercase letters, digits, "-" and "_".
SLUG=$(printf '%s' "$CHARGER_PREFIX" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g; s/^[_-]*//; s/[_-]*$//')
if [ -z "$SLUG" ]; then
    echo -e "${RED}Error: CHARGER_PREFIX must contain at least one letter or digit${NC}"
    exit 1
fi

# One output folder per prefix, so groups don't overwrite each other
MULTI_CHARGER_BASE="${MULTI_CHARGER_DIR:-./multi-charger-sim}"
MULTI_CHARGER_DIR="${MULTI_CHARGER_BASE%/}-$SLUG"

# Random UI ports. The default range is below Linux's ephemeral ports (32768+).
PORT_MIN="${PORT_MIN:-20000}"
PORT_MAX="${PORT_MAX:-29999}"
if ! [[ "$PORT_MIN" =~ ^[0-9]+$ && "$PORT_MAX" =~ ^[0-9]+$ ]] \
    || [ "$PORT_MIN" -lt 1024 ] || [ "$PORT_MAX" -gt 65535 ] || [ "$PORT_MIN" -gt "$PORT_MAX" ]; then
    echo -e "${RED}Error: PORT_MIN/PORT_MAX must be a range within 1024-65535${NC}"
    exit 1
fi

# Skip ports that are listening now, or assigned to another group (which may be stopped)
USED_PORTS=" $({
    ss -Hltn 2>/dev/null | awk '{print $4}' | sed 's/.*://'
    sed -n 's/^ *- "\([0-9]*\):1880"$/\1/p' "${MULTI_CHARGER_BASE%/}"*/docker-compose.yml 2>/dev/null
} | tr '\n' ' ') "
UI_PORTS=()
for port in $(shuf -i "${PORT_MIN}-${PORT_MAX}"); do
    [[ "$USED_PORTS" == *" $port "* ]] && continue
    UI_PORTS+=("$port")
    [ "${#UI_PORTS[@]}" -eq "$NUM_CHARGERS" ] && break
done
if [ "${#UI_PORTS[@]}" -lt "$NUM_CHARGERS" ]; then
    echo -e "${RED}Error: Not enough free ports in ${PORT_MIN}-${PORT_MAX}${NC}"
    exit 1
fi

echo -e "\n${YELLOW}Configuration:${NC}"
echo "  Image: $IMAGE_NAME"
echo "  CSMS URL: $CSMS_URL"
echo "  Number of chargers: $NUM_CHARGERS"
echo "  Charger ID prefix: $CHARGER_PREFIX"
echo "  Docker resource prefix: $SLUG"
echo "  UI ports (random): ${UI_PORTS[*]}"
echo "  OCPP Version: $OCPP_VERSION"
echo ""

echo -e "${GREEN}Using config from $CONFIG_FILE${NC}\n"

# Create directory structure
mkdir -p "$MULTI_CHARGER_DIR/configs"
mkdir -p "$MULTI_CHARGER_DIR/nodered-data"
mkdir -p "$MULTI_CHARGER_DIR/logs"
mkdir -p "$MULTI_CHARGER_DIR/other-logs"

echo -e "\n${BLUE}Step 1: Preparing EVerest Docker image...${NC}"

# Determine config file based on OCPP version
if [ "$USE_TEMPLATES" = true ]; then
    CONFIG_BASE_DIR="$TEMPLATES_DIR"
else
    CONFIG_BASE_DIR="$EVEREST_CORE_DIR/config"
fi

if [[ "$OCPP_VERSION" == "2.0.1" ]]; then
    BASE_CONFIG="$CONFIG_BASE_DIR/config-sil-ocpp201.yaml"
    if [ ! -f "$BASE_CONFIG" ]; then
        echo -e "${RED}Error: OCPP 2.0.1 selected but $BASE_CONFIG not found.${NC}"
        echo -e "${YELLOW}Set OCPP_VERSION=1.6 in your config or provide the 2.0.1 config.${NC}"
        exit 1
    fi
else
    BASE_CONFIG="$CONFIG_BASE_DIR/config-sil.yaml"
fi

# Check if image already exists (only build if it's the local name, not a registry image)
if [[ "$IMAGE_NAME" == *"/"* ]]; then
    echo -e "${BLUE}Using registry image: $IMAGE_NAME${NC}"
    echo "Pulling image..."
    docker pull "$IMAGE_NAME" || echo -e "${YELLOW}Warning: Could not pull image, will use local if available${NC}"
elif docker image inspect "$IMAGE_REF" >/dev/null 2>&1; then
    echo -e "${YELLOW}Image $IMAGE_REF already exists. Skipping build.${NC}"
    echo "To rebuild, run: docker rmi $IMAGE_REF"
else
    # Build the base EVerest image
    echo "Building image (this may take 10-15 minutes on first build, cached after that)..."
    ORIGINAL_DIR=$(pwd)
    trap 'cd "$ORIGINAL_DIR" 2>/dev/null || true' EXIT
    cd "$DOCKER_BUILD_DIR"
    ./build.sh --conf "$BASE_CONFIG" --name "$IMAGE_NAME" --branch "$EVEREST_BRANCH"

    # Load the built image
    TARBALL=$(ls -t ${IMAGE_NAME}*.tar.gz 2>/dev/null | head -1)
    if [ -n "$TARBALL" ]; then
        echo -e "${GREEN}Loading image from $TARBALL...${NC}"
        docker load < "$TARBALL"
    else
        echo -e "${RED}Error: Could not find built image tarball${NC}"
        exit 1
    fi
fi

echo -e "\n${BLUE}Step 2: Creating Docker Compose configuration...${NC}"

# Create docker-compose.yml
cat > "$MULTI_CHARGER_DIR/docker-compose.yml" <<EOF
name: $SLUG

services:
EOF

# Determine OCPP module name
if [[ "$OCPP_VERSION" == "2.0.1" ]]; then
    OCPP_MODULE="OCPP201"
else
    OCPP_MODULE="OCPP"
fi

# Generate charger services and configs
for i in $(seq 1 $NUM_CHARGERS); do
    CHARGER_ID="${CHARGER_PREFIX}$(printf "%03d" $i)"
    SERVICE_NAME="${SLUG}_charger_$i"
    NODERED_SERVICE="${SLUG}_nodered_$i"
    MQTT_SERVICE="${SLUG}_mqtt_$i"
    NETWORK_NAME="${SLUG}_network_$i"
    UI_PORT=${UI_PORTS[i-1]}

    echo -e "${YELLOW}Configuring $CHARGER_ID (UI port: $UI_PORT)...${NC}"

    # Create Node-RED data directory for this charger
    mkdir -p "$MULTI_CHARGER_DIR/nodered-data/charger-$i"

    # Copy real DC charging flow
    if [ "$USE_TEMPLATES" = true ]; then
        FLOW_SOURCE="$CONFIG_SOURCE/config-sil-dc-flow.json"
    else
        FLOW_SOURCE="$CONFIG_SOURCE/config/nodered/config-sil-dc-flow.json"
    fi

    if [ -f "$FLOW_SOURCE" ]; then
        cp "$FLOW_SOURCE" "$MULTI_CHARGER_DIR/nodered-data/charger-$i/flows.json"
        # Patch the mqtt-broker node's hostname to point to this charger's isolated MQTT broker
        sed -i "s/\"broker\": \"localhost\"/\"broker\": \"$MQTT_SERVICE\"/g" "$MULTI_CHARGER_DIR/nodered-data/charger-$i/flows.json"

        # Ensure the "Car Simulation" dropdown has all three scenarios (AC, DC basic, DC ISO15118-2).
        # Idempotent: if a label is already present it is left in place; missing entries are inserted
        # before any existing entries so the default remains the first listed.
        python3 - "$MULTI_CHARGER_DIR/nodered-data/charger-$i/flows.json" <<'PYEOF'
import json, sys
path = sys.argv[1]
with open(path) as f:
    flow = json.load(f)

AC_OPT = {
    "label": "AC IEC61851 (PWM)",
    "value": "sleep 1;iec_wait_pwr_ready;sleep 1;draw_power_regulated 16,3;sleep 60;unplug#unplug#pause_charging#draw_power_regulated 16,3",
    "type": "str",
}
DC_ISO_OPT = {
    "label": "DC ISO15118-2",
    "value": "sleep 1;iso_wait_slac_matched;iso_start_v2g_session DC 86400 0;iso_wait_pwr_ready;iso_dc_power_on;iso_wait_for_stop 36000#iso_stop_charging;iso_wait_v2g_session_stopped;unplug#iso_pause_charging;iso_wait_for_resume#iso_start_bcb_toggle 3;iso_wait_pwm_is_running;iso_start_v2g_session DC 86400 0;iso_wait_pwr_ready;iso_dc_power_on;sleep 36000;",
    "type": "str",
}

CANONICAL = [AC_OPT, DC_ISO_OPT]
LABEL_ORDER = {"AC IEC61851 (PWM)": 0, "DC ISO15118-2": 1}

changed = False
for node in flow:
    if node.get("type") == "ui_dropdown" and node.get("label") == "Car Simulation":
        existing = node.get("options", [])
        existing_labels = {o.get("label") for o in existing}
        merged = []
        # Insert canonical entries in canonical order, only if missing.
        for opt in CANONICAL:
            if opt["label"] in existing_labels:
                # keep the original definition (don't overwrite user edits)
                merged.append(next(o for o in existing if o.get("label") == opt["label"]))
            else:
                merged.append(opt)
                changed = True
        # Append any non-canonical options (defensive: shouldn't be any, but safe).
        for opt in existing:
            if opt.get("label") not in LABEL_ORDER:
                merged.append(opt)
        node["options"] = merged
        break

if changed:
    with open(path, "w") as f:
        json.dump(flow, f, indent=4)
PYEOF
    else
        echo -e "${YELLOW}Warning: DC flow not found at $FLOW_SOURCE${NC}"
        echo "[]" > "$MULTI_CHARGER_DIR/nodered-data/charger-$i/flows.json"
    fi

    # Add MQTT broker for this charger (isolated, no host port binding)
    cat >> "$MULTI_CHARGER_DIR/docker-compose.yml" <<EOF
  $MQTT_SERVICE:
    image: ghcr.io/everest/everest-dev-environment/mosquitto:docker-images-v0.2.0
    container_name: ${SLUG}-mqtt-$i
    networks:
      - $NETWORK_NAME

EOF

    # Add Node-RED service
    cat >> "$MULTI_CHARGER_DIR/docker-compose.yml" <<EOF
  $NODERED_SERVICE:
    image: ghcr.io/everest/everest-dev-environment/nodered:docker-images-v0.2.0
    container_name: ${SLUG}-nodered-$i
    ports:
      - "${UI_PORT}:1880"
    volumes:
      - ./nodered-data/charger-$i:/data
    environment:
      - NODE_RED_ENABLE_SAFE_MODE=false
      - MQTT_BROKER=$MQTT_SERVICE
      - MQTT_PORT=1883
    depends_on:
      - $MQTT_SERVICE
    networks:
      - $NETWORK_NAME

EOF

    # Add EVerest charger service
    if [[ "$OCPP_VERSION" == "2.0.1" ]]; then
        cat >> "$MULTI_CHARGER_DIR/docker-compose.yml" <<EOF
  $SERVICE_NAME:
    image: ${IMAGE_REF}
    container_name: ${SLUG}-charger-$i
    depends_on:
      - $MQTT_SERVICE
      - $NODERED_SERVICE
    volumes:
      - ./configs/charger-$i.yaml:/opt/everest/config/config.yaml:ro
      - ./logs:/opt/everest/logs
      - ./other-logs:/tmp/everest-logs
    environment:
      - EVEREST_CHARGER_ID=$CHARGER_ID
      - EVEREST_CSMS_URL=$CSMS_URL
    networks:
      - $NETWORK_NAME

EOF
    else
        cat >> "$MULTI_CHARGER_DIR/docker-compose.yml" <<EOF
  $SERVICE_NAME:
    image: ${IMAGE_REF}
    container_name: ${SLUG}-charger-$i
    depends_on:
      - $MQTT_SERVICE
      - $NODERED_SERVICE
    volumes:
      - ./configs/charger-$i.yaml:/opt/everest/config/config.yaml:ro
      - ./configs/ocpp-$i.json:/opt/everest/config/ocpp-$i.json:ro
      - ./logs:/opt/everest/logs
      - ./other-logs:/tmp/everest-logs
    environment:
      - EVEREST_CHARGER_ID=$CHARGER_ID
      - EVEREST_CSMS_URL=$CSMS_URL
    entrypoint: ["/opt/everest/bin/manager", "--conf", "/opt/everest/config/config.yaml"]
    networks:
      - $NETWORK_NAME

EOF
    fi

    # Copy real EVerest OCPP config
    if [[ "$OCPP_VERSION" == "2.0.1" ]]; then
        OCPP_CONFIG_YAML="config-sil-ocpp201.yaml"
    else
        OCPP_CONFIG_YAML="config-sil-ocpp.yaml"
    fi

    if [ "$USE_TEMPLATES" = true ]; then
        cp "$CONFIG_SOURCE/$OCPP_CONFIG_YAML" "$MULTI_CHARGER_DIR/configs/charger-$i.yaml"
    else
        cp "$CONFIG_SOURCE/config/$OCPP_CONFIG_YAML" "$MULTI_CHARGER_DIR/configs/charger-$i.yaml"
    fi

    # Update OCPP config path to point to charger-specific JSON (1.6 only; 2.0.1 uses device model DB)
    if [[ "$OCPP_VERSION" != "2.0.1" ]]; then
        sed -i 's|ChargePointConfigPath:.*|ChargePointConfigPath: /opt/everest/config/ocpp-'$i'.json|' "$MULTI_CHARGER_DIR/configs/charger-$i.yaml"
    fi


    # Strip any existing top-level 'settings:' block to avoid duplicate YAML keys,
    # then add our own with per-charger MQTT broker configuration
    python3 -c "
import sys
p = sys.argv[1]
lines = open(p).readlines()
out = []
skip = False
for line in lines:
    if line.startswith('settings:'):
        skip = True
        continue
    if skip:
        if line.startswith((' ', '\t')) or line.strip() == '':
            continue
        skip = False
    out.append(line)
open(p, 'w').writelines(out)
" "$MULTI_CHARGER_DIR/configs/charger-$i.yaml"

    cat >> "$MULTI_CHARGER_DIR/configs/charger-$i.yaml" <<SETTINGS_EOF

settings:
  mqtt_broker_host: $MQTT_SERVICE
  mqtt_broker_port: 1883
  telemetry_enabled: false
SETTINGS_EOF

    # Create OCPP JSON config for this charger (1.6 only)
    if [[ "$OCPP_VERSION" != "2.0.1" ]]; then
        if [ "$USE_TEMPLATES" = true ]; then
            cp "$CONFIG_SOURCE/ocpp-config.json" "$MULTI_CHARGER_DIR/configs/ocpp-$i.json"
        else
            cp "$CONFIG_SOURCE/lib/everest/ocpp/config/v16/config-docker.json" "$MULTI_CHARGER_DIR/configs/ocpp-$i.json"
        fi

        sed -i "s/\"ChargePointId\": \".*\"/\"ChargePointId\": \"$CHARGER_ID\"/" "$MULTI_CHARGER_DIR/configs/ocpp-$i.json"
        sed -i "s|\"CentralSystemURI\": \".*\"|\"CentralSystemURI\": \"$CSMS_URL\"|" "$MULTI_CHARGER_DIR/configs/ocpp-$i.json"
        sed -i "s/\"ChargeBoxSerialNumber\": \".*\"/\"ChargeBoxSerialNumber\": \"SN-$CHARGER_ID\"/" "$MULTI_CHARGER_DIR/configs/ocpp-$i.json"
    fi

done

# Add networks section to docker-compose
cat >> "$MULTI_CHARGER_DIR/docker-compose.yml" <<EOF

networks:
EOF

# Add per-charger networks
for i in $(seq 1 $NUM_CHARGERS); do
    cat >> "$MULTI_CHARGER_DIR/docker-compose.yml" <<EOF
  ${SLUG}_network_$i:
    name: ${SLUG}_network_$i
    enable_ipv6: true
    driver: bridge
EOF
done

echo -e "\n${BLUE}Step 3: Creating control scripts...${NC}"

# Copy simple scripts from templates
cp "$TEMPLATES_DIR/stop.sh"       "$MULTI_CHARGER_DIR/stop.sh"
sed "s/__SLUG__/$SLUG/g" "$TEMPLATES_DIR/logs.sh" > "$MULTI_CHARGER_DIR/logs.sh"
cp "$TEMPLATES_DIR/restart.sh"    "$MULTI_CHARGER_DIR/restart.sh"
cp "$TEMPLATES_DIR/status.sh"     "$MULTI_CHARGER_DIR/status.sh"
chmod +x "$MULTI_CHARGER_DIR/stop.sh" "$MULTI_CHARGER_DIR/logs.sh" \
         "$MULTI_CHARGER_DIR/restart.sh" "$MULTI_CHARGER_DIR/status.sh"

# Create open-uis.sh (dynamic: per-charger port list)
cat > "$MULTI_CHARGER_DIR/open-uis.sh" <<'EOF'
#!/bin/bash
echo "Opening charger UIs in browser..."
EOF
for i in $(seq 1 $NUM_CHARGERS); do
    UI_PORT=${UI_PORTS[i-1]}
    echo "xdg-open http://localhost:$UI_PORT/ui 2>/dev/null || open http://localhost:$UI_PORT/ui 2>/dev/null &" >> "$MULTI_CHARGER_DIR/open-uis.sh"
done
echo "echo 'UIs opened in browser'" >> "$MULTI_CHARGER_DIR/open-uis.sh"
chmod +x "$MULTI_CHARGER_DIR/open-uis.sh"

# Create start.sh
cat > "$MULTI_CHARGER_DIR/start.sh" <<'STARTEOF'
#!/bin/bash
echo "Starting multi-charger simulation..."
docker compose up -d

echo ""
echo "Chargers started!"
echo ""
echo "Access UIs:"
STARTEOF

for i in $(seq 1 $NUM_CHARGERS); do
    CHARGER_ID="${CHARGER_PREFIX}$(printf "%03d" $i)"
    UI_PORT=${UI_PORTS[i-1]}
    echo "echo \"   $CHARGER_ID: http://localhost:$UI_PORT/ui\"" >> "$MULTI_CHARGER_DIR/start.sh"
done

cat >> "$MULTI_CHARGER_DIR/start.sh" <<'STARTEOF'
echo ""
echo "View logs:  ./logs.sh"
echo "Stop:       ./stop.sh"
STARTEOF
chmod +x "$MULTI_CHARGER_DIR/start.sh"

# Create README
cat > "$MULTI_CHARGER_DIR/README.md" <<EOF
# Multi-Charger Simulation with UIs

Runs **$NUM_CHARGERS chargers** simultaneously with Node-RED UIs.

## Configuration

- **CSMS URL**: $CSMS_URL
- **Charger IDs**: ${CHARGER_PREFIX}001 through ${CHARGER_PREFIX}$(printf "%03d" $NUM_CHARGERS)
- **OCPP Version**: $OCPP_VERSION
- **Docker resource prefix**: $SLUG
- **UI Ports**: ${UI_PORTS[*]} (random, reassigned each time setup runs)
- **Docker Image**: $IMAGE_NAME

## Quick Start

\`\`\`bash
./start.sh       # Start all chargers
./open-uis.sh    # Open all UIs in browser
./status.sh      # Check status
./logs.sh        # View all logs
./stop.sh        # Stop all chargers
\`\`\`

## Individual Charger UIs

EOF

for i in $(seq 1 $NUM_CHARGERS); do
    CHARGER_ID="${CHARGER_PREFIX}$(printf "%03d" $i)"
    UI_PORT=${UI_PORTS[i-1]}
    echo "- **$CHARGER_ID**: http://localhost:$UI_PORT/ui" >> "$MULTI_CHARGER_DIR/README.md"
done

cat >> "$MULTI_CHARGER_DIR/README.md" <<'EOF'

## Rebuild EVerest Image

If you need to rebuild the EVerest image:

```bash
docker rmi everest-multi-sim
cd ..
./setup-multi-chargers.sh
```

## Troubleshooting

### Chargers not connecting to CSMS

Check logs:
```bash
./logs.sh 1
```

Update CSMS URL in `configs/charger-N.yaml` and restart:
```bash
./restart.sh
```

### Port conflicts

Run the setup script again to pick new random ports, then `./start.sh`.

### Reset everything

```bash
./stop.sh
docker compose down -v
./start.sh
```
EOF

echo -e "\n${GREEN}=== Setup Complete! ===${NC}\n"
echo -e "Multi-charger simulation created in: ${YELLOW}$MULTI_CHARGER_DIR${NC}\n"
echo "Next steps:"
echo "  cd $MULTI_CHARGER_DIR"
echo "  ./start.sh"
echo "  ./open-uis.sh"
echo ""
echo -e "${YELLOW}Chargers and UIs:${NC}"
for i in $(seq 1 $NUM_CHARGERS); do
    CHARGER_ID="${CHARGER_PREFIX}$(printf "%03d" $i)"
    UI_PORT=${UI_PORTS[i-1]}
    echo "  $CHARGER_ID - http://localhost:$UI_PORT/ui"
done
echo ""
echo -e "${YELLOW}Note:${NC} Make sure your CSMS is running at: $CSMS_URL"
