#!/usr/bin/env bash
# One-shot SonarQube deploy for .17 (lang-5700u)
# Run as: bash infra/sonarqube/deploy.sh
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_DIR"

echo "=== Pulling latest code ==="
git pull --ff-only origin main || git pull --ff-only origin chore/very-good-analysis

echo "=== Starting SonarQube + PostgreSQL ==="
docker compose -f infra/sonarqube/docker-compose.yml up -d

echo "=== Waiting for SonarQube to start (60s) ==="
sleep 60

echo "=== Checking SonarQube health ==="
if curl -sf http://localhost:9000/api/system/status | grep -q '"status":"GREEN"'; then
  echo "SonarQube is UP at http://192.168.1.17:9000"
  echo ""
  echo "Next steps:"
  echo "  1. Visit http://192.168.1.17:9000 (admin/admin, change password)"
  echo "  2. Create project 'steiner-budget'"
  echo "  3. Generate analysis token (Project Settings → Analysis Method)"
  echo "  4. Add GitLab CI/CD variables:"
  echo "     SONAR_HOST_URL=http://192.168.1.17:9000"
  echo "     SONAR_TOKEN=<the-token>"
else
  echo "SonarQube not ready yet. Check: docker compose -f infra/sonarqube/docker-compose.yml logs"
fi
