#!/bin/bash

set -euo pipefail

# --- CONFIGURATION ---
# Provide either REPO_URL or OWNER/REPO. Environment overrides are supported.
REPO_URL=${REPO_URL:-"https://github.com/schoolofai/PDFLessonExtractor"}
OWNER=${OWNER:-""}
REPO=${REPO:-""}
RUNNER_NAME=${RUNNER_NAME:-"mac-docker-runner"}
# Optionally provide ACCESS_TOKEN via environment. Do NOT hardcode tokens in this file.
ACCESS_TOKEN=${ACCESS_TOKEN:-""}
LABELS=${LABELS:-"mac,docker"}
WORKDIR=${WORKDIR:-"/tmp/github-runner"}
CONTAINER_NAME=${CONTAINER_NAME:-"gh-runner"}

# --- PRECHECKS ---
command -v jq >/dev/null 2>&1 || { echo "❌ jq is required"; exit 1; }
command -v docker >/dev/null 2>&1 || { echo "❌ docker is required"; exit 1; }

# Derive OWNER/REPO from REPO_URL if not provided
if [[ -z "${OWNER}" || -z "${REPO}" ]]; then
  if [[ "${REPO_URL}" =~ github.com/([^/]+)/([^/.]+) ]]; then
    OWNER="${BASH_REMATCH[1]}"
    REPO="${BASH_REMATCH[2]}"
  else
    echo "❌ Unable to parse OWNER/REPO from REPO_URL='${REPO_URL}'"
    exit 1
  fi
fi

echo "📦 Target repository: ${OWNER}/${REPO}"

# --- GET RUNNER TOKEN ---
echo "🔑 Generating runner registration token..."
RUNNER_TOKEN=""

get_token_with_pat() {
  local token_value
  token_value=$(curl -s -X POST \
    -H "Authorization: token ${ACCESS_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${OWNER}/${REPO}/actions/runners/registration-token" \
    | jq -r .token)
  echo -n "${token_value}"
}

get_token_with_gh() {
  command -v gh >/dev/null 2>&1 || { echo -n ""; return; }
  if gh auth status -h github.com >/dev/null 2>&1; then
    gh api -X POST \
      -H "Accept: application/vnd.github+json" \
      "/repos/${OWNER}/${REPO}/actions/runners/registration-token" \
      --jq .token 2>/dev/null || echo -n ""
  else
    echo -n ""
  fi
}

if [[ -n "${ACCESS_TOKEN}" ]]; then
  RUNNER_TOKEN=$(get_token_with_pat || true)
fi

if [[ -z "${RUNNER_TOKEN}" || "${RUNNER_TOKEN}" == "null" ]]; then
  RUNNER_TOKEN=$(get_token_with_gh || true)
fi

if [[ -z "${RUNNER_TOKEN}" || "${RUNNER_TOKEN}" == "null" ]]; then
  echo "❌ Failed to obtain runner token. Provide a valid ACCESS_TOKEN env var with 'repo' and 'workflow' scopes, or authenticate 'gh' (GitHub CLI)."
  exit 1
fi

echo "✅ Retrieved runner token."

# --- START OR CREATE CONTAINER ---
echo "🐳 Pulling runner image..."
docker pull myoung34/github-runner:latest >/dev/null

mkdir -p "${HOME}/gh-runner-work"

# Always remove existing container to ensure clean state
if docker ps -a --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
  echo "🧹 Removing existing container '${CONTAINER_NAME}'..."
  docker rm -f "${CONTAINER_NAME}" >/dev/null
fi

echo "🚀 Creating and starting container '${CONTAINER_NAME}'..."
docker run -d \
  --name "${CONTAINER_NAME}" \
  --restart always \
  -e REPO_URL="${REPO_URL}" \
  -e RUNNER_NAME="${RUNNER_NAME}" \
  -e RUNNER_TOKEN="${RUNNER_TOKEN}" \
  -e RUNNER_WORKDIR="${WORKDIR}" \
  -e LABELS="${LABELS}" \
  -e RUNNER_ALLOW_RUNASROOT="1" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "${HOME}/gh-runner-work:${WORKDIR}" \
  myoung34/github-runner:latest >/dev/null

echo "✅ Runner container is up. Labels='${LABELS}', Workdir='${WORKDIR}'"

# Wait for container to be ready and clean up any configuration conflicts
echo "🔧 Ensuring clean runner configuration..."
sleep 3

# Check if the runner configuration has issues and fix them
docker logs "${CONTAINER_NAME}" 2>/dev/null | tail -10 | grep -q "already configured" && {
  echo "🧹 Detected configuration conflict, cleaning up..."
  
  # Get a fresh token for removal
  if [[ -n "${ACCESS_TOKEN}" ]]; then
    REMOVAL_TOKEN=$(get_token_with_pat || true)
  else
    REMOVAL_TOKEN=$(get_token_with_gh || true)
  fi
  
  if [[ -n "${REMOVAL_TOKEN}" && "${REMOVAL_TOKEN}" != "null" ]]; then
    # Remove existing configuration
    docker exec "${CONTAINER_NAME}" bash -c "
      cd /actions-runner 2>/dev/null || exit 0
      ./config.sh remove --unattended --token '${REMOVAL_TOKEN}' 2>/dev/null || true
      rm -f .runner .credentials .credentials_rsaparams 2>/dev/null || true
    " 2>/dev/null || true
    
    # Restart the container to trigger fresh configuration
    echo "🔄 Restarting container with clean state..."
    docker restart "${CONTAINER_NAME}" >/dev/null
    
    echo "✅ Runner reconfigured successfully"
  fi
} || echo "✅ Runner configuration is clean"

echo ""
echo "🎉 GitHub Actions runner is ready!"
echo "   - Container: ${CONTAINER_NAME}"
echo "   - Repository: ${OWNER}/${REPO}"  
echo "   - Labels: ${LABELS}"
echo "   - Check status: docker logs ${CONTAINER_NAME}"