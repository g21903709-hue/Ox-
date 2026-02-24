#!/usr/bin/env bash
set -euo pipefail

# End-to-end OpenClaw deployment on GCP with retries.
# Requires: gcloud CLI authenticated with permissions to create projects, billing links,
# APIs, service accounts, firewall rules, and VM instances.

PROJECT_ID="${PROJECT_ID:-my-openclaw-project}"
PROJECT_NAME="${PROJECT_NAME:-My OpenClaw Project}"
BILLING_ACCOUNT_ID="${BILLING_ACCOUNT_ID:-}"
REGION="${REGION:-us-central1}"
ZONE="${ZONE:-us-central1-a}"
VM_NAME="${VM_NAME:-openclaw-gateway}"
MACHINE_TYPE="${MACHINE_TYPE:-e2-standard-4}"
DISK_SIZE_GB="${DISK_SIZE_GB:-100}"
OPENCLAW_IMAGE="${OPENCLAW_IMAGE:-ghcr.io/openclaw/openclaw:latest}"
TOKEN_SECRET_NAME="${TOKEN_SECRET_NAME:-openclaw-gateway-token}"
MAX_RETRIES="${MAX_RETRIES:-5}"
RETRY_DELAY_SECS="${RETRY_DELAY_SECS:-12}"

run_with_retry() {
  local description="$1"
  shift
  local attempt=1
  until "$@"; do
    if (( attempt >= MAX_RETRIES )); then
      echo "❌ ${description} failed after ${attempt} attempt(s)." >&2
      return 1
    fi
    echo "⚠️ ${description} failed on attempt ${attempt}; retrying in ${RETRY_DELAY_SECS}s..." >&2
    sleep "${RETRY_DELAY_SECS}"
    attempt=$((attempt + 1))
  done
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "❌ Required command not found: $1" >&2
    exit 1
  }
}

require_env() {
  local var_name="$1"
  if [[ -z "${!var_name:-}" ]]; then
    echo "❌ Missing required env var: ${var_name}" >&2
    exit 1
  fi
}

require_cmd gcloud
require_cmd openssl

run_with_retry "check gcloud authentication" gcloud auth list --filter=status:ACTIVE --format='value(account)' | grep -q .

if ! gcloud projects describe "${PROJECT_ID}" >/dev/null 2>&1; then
  run_with_retry "create project ${PROJECT_ID}" \
    gcloud projects create "${PROJECT_ID}" --name="${PROJECT_NAME}"
else
  echo "ℹ️ Project ${PROJECT_ID} already exists; continuing."
fi

require_env BILLING_ACCOUNT_ID
run_with_retry "link billing account" \
  gcloud billing projects link "${PROJECT_ID}" --billing-account="${BILLING_ACCOUNT_ID}"

run_with_retry "set gcloud project" gcloud config set project "${PROJECT_ID}"
run_with_retry "enable required APIs" \
  gcloud services enable compute.googleapis.com secretmanager.googleapis.com iam.googleapis.com

if ! gcloud compute firewall-rules describe openclaw-allow-80-443 >/dev/null 2>&1; then
  run_with_retry "create firewall rule" \
    gcloud compute firewall-rules create openclaw-allow-80-443 \
      --allow tcp:80,tcp:443,tcp:3000 \
      --target-tags=openclaw-gateway \
      --description="Allow OpenClaw gateway traffic"
else
  echo "ℹ️ Firewall rule openclaw-allow-80-443 already exists; continuing."
fi

OPENCLAW_TOKEN="$(openssl rand -hex 32)"

echo -n "${OPENCLAW_TOKEN}" >/tmp/openclaw-token.txt
if ! gcloud secrets describe "${TOKEN_SECRET_NAME}" >/dev/null 2>&1; then
  run_with_retry "create Secret Manager secret" \
    gcloud secrets create "${TOKEN_SECRET_NAME}" --replication-policy=automatic
fi
run_with_retry "upload OpenClaw token to Secret Manager" \
  gcloud secrets versions add "${TOKEN_SECRET_NAME}" --data-file=/tmp/openclaw-token.txt
rm -f /tmp/openclaw-token.txt

STARTUP_SCRIPT="$(mktemp)"
cat >"${STARTUP_SCRIPT}" <<'STARTUP'
#!/usr/bin/env bash
set -euo pipefail

apt-get update
apt-get install -y docker.io
systemctl enable --now docker

token="__OPENCLAW_TOKEN__"
image="__OPENCLAW_IMAGE__"

docker rm -f openclaw >/dev/null 2>&1 || true
docker pull "${image}"
docker run -d --name openclaw --restart=always \
  -p 80:3000 \
  -e OPENCLAW_AUTH_TOKEN="${token}" \
  "${image}"
STARTUP

sed -i "s|__OPENCLAW_TOKEN__|${OPENCLAW_TOKEN}|g" "${STARTUP_SCRIPT}"
sed -i "s|__OPENCLAW_IMAGE__|${OPENCLAW_IMAGE}|g" "${STARTUP_SCRIPT}"

if gcloud compute instances describe "${VM_NAME}" --zone "${ZONE}" >/dev/null 2>&1; then
  echo "ℹ️ VM ${VM_NAME} already exists; updating metadata startup-script and restarting."
  run_with_retry "update instance startup script" \
    gcloud compute instances add-metadata "${VM_NAME}" --zone="${ZONE}" \
      --metadata-from-file startup-script="${STARTUP_SCRIPT}"
  run_with_retry "restart existing VM" \
    gcloud compute instances reset "${VM_NAME}" --zone="${ZONE}"
else
  run_with_retry "create VM ${VM_NAME}" \
    gcloud compute instances create "${VM_NAME}" \
      --zone="${ZONE}" \
      --machine-type="${MACHINE_TYPE}" \
      --boot-disk-size="${DISK_SIZE_GB}GB" \
      --image-family=ubuntu-2204-lts \
      --image-project=ubuntu-os-cloud \
      --tags=openclaw-gateway \
      --metadata-from-file startup-script="${STARTUP_SCRIPT}"
fi

rm -f "${STARTUP_SCRIPT}"

run_with_retry "retrieve VM external IP" \
  bash -lc "gcloud compute instances describe '${VM_NAME}' --zone '${ZONE}' --format='get(networkInterfaces[0].accessConfigs[0].natIP)' | grep -E '^[0-9.]+' >/tmp/openclaw_ip"
GATEWAY_IP="$(cat /tmp/openclaw_ip)"
rm -f /tmp/openclaw_ip

GATEWAY_URL="http://${GATEWAY_IP}"

echo ""
echo "✅ OpenClaw deployment complete"
echo "Gateway URL: ${GATEWAY_URL}"
echo "Gateway token: ${OPENCLAW_TOKEN}"
