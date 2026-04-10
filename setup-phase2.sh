#!/bin/bash
set -euo pipefail

#============================================================
# Phase 2: Tekton 빌드 파이프라인 구축
#============================================================
# Phase 1 완료 후 실행
# Harbor + Tekton이 정상 동작 중이어야 함
#============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_step() { echo -e "\n${BLUE}[STEP]${NC} $1"; }
log_ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_err()  { echo -e "${RED}[ERROR]${NC} $1"; }

#------------------------------------------------------------
# 0. Phase 1 상태 확인
#------------------------------------------------------------
log_step "0. Phase 1 상태 확인"

if ! kubectl -n harbor get pod -l component=core -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q Running; then
  log_err "Harbor가 실행 중이지 않습니다. Phase 1을 먼저 완료하세요."
  exit 1
fi
log_ok "Harbor Running"

if ! kubectl -n tekton-pipelines get pod -l app=tekton-pipelines-controller -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q Running; then
  log_err "Tekton이 실행 중이지 않습니다."
  exit 1
fi
log_ok "Tekton Running"

#------------------------------------------------------------
# 1. GitHub에 샘플 앱 푸시 (또는 로컬 Git 서버)
#------------------------------------------------------------
log_step "1. 샘플 앱 Git 저장소 준비"

echo "샘플 앱 파일 위치: ${SCRIPT_DIR}/sample-app/"
echo ""
echo "GitHub에 sample-app 저장소를 생성하고 push하세요:"
echo ""
echo "  cd ${SCRIPT_DIR}/sample-app"
echo "  git init"
echo "  git add ."
echo "  git commit -m 'Initial commit: sample Go app'"
echo "  git remote add origin https://github.com/leesean2/sample-app.git"
echo "  git push -u origin main"
echo ""

# 자동 진행 여부 확인
read -p "GitHub push를 완료했거나 건너뛰시겠습니까? (y=완료/s=건너뛰기/n=취소): " answer
case "$answer" in
  s|S)
    log_warn "GitHub push 건너뜀 - 나중에 PipelineRun에서 실제 repo URL 지정 필요"
    SAMPLE_REPO="https://github.com/leesean2/sample-app.git"
    ;;
  y|Y)
    SAMPLE_REPO="https://github.com/leesean2/sample-app.git"
    log_ok "GitHub 저장소 준비 완료"
    ;;
  *)
    echo "취소됨"
    exit 0
    ;;
esac

#------------------------------------------------------------
# 2. Harbor에 cicd 프로젝트 생성
#------------------------------------------------------------
log_step "2. Harbor에 'cicd' 프로젝트 생성"

# Harbor API로 프로젝트 생성
HTTP_CODE=$(curl -sf -o /dev/null -w "%{http_code}" \
  -u admin:Harbor12345 \
  -X POST "http://localhost:30080/api/v2.0/projects" \
  -H "Content-Type: application/json" \
  -d '{
    "project_name": "cicd",
    "public": true,
    "metadata": {
      "auto_scan": "true"
    }
  }' 2>/dev/null || echo "000")

case "$HTTP_CODE" in
  201) log_ok "cicd 프로젝트 생성 완료" ;;
  409) log_ok "cicd 프로젝트 이미 존재" ;;
  *)   log_warn "Harbor 프로젝트 생성 응답: $HTTP_CODE (port-forward 확인 필요)" ;;
esac

#------------------------------------------------------------
# 3. Tekton 리소스 배포
#------------------------------------------------------------
log_step "3. Tekton 빌드 리소스 배포"

# 네임스페이스 + RBAC
kubectl apply -f "${SCRIPT_DIR}/tekton/00-setup.yaml"
log_ok "빌드 네임스페이스 및 RBAC 생성"

# Kaniko용 Docker config Secret 생성
# Harbor 클러스터 내부 주소에 대한 인증 정보
kubectl -n cicd-builds create secret generic harbor-docker-config \
  --from-literal=config.json='{
    "auths": {
      "harbor.harbor.svc.cluster.local": {
        "auth": "'$(echo -n "admin:Harbor12345" | base64)'"
      }
    }
  }' \
  --dry-run=client -o yaml | kubectl apply -f -
log_ok "Harbor Docker config Secret 생성"

# Tasks 배포
kubectl apply -f "${SCRIPT_DIR}/tekton/01-task-git-clone.yaml"
log_ok "git-clone Task 배포"

kubectl apply -f "${SCRIPT_DIR}/tekton/02-task-kaniko-build.yaml"
log_ok "kaniko-build Task 배포"

kubectl apply -f "${SCRIPT_DIR}/tekton/03-task-trivy-scan.yaml"
log_ok "trivy-scan-check Task 배포"

# Pipeline 배포
kubectl apply -f "${SCRIPT_DIR}/tekton/04-pipeline.yaml"
log_ok "build-and-scan Pipeline 배포"

echo ""
kubectl -n cicd-builds get tasks
kubectl -n cicd-builds get pipelines

#------------------------------------------------------------
# 4. 파이프라인 실행 테스트
#------------------------------------------------------------
log_step "4. 빌드 파이프라인 실행"

echo "PipelineRun 생성 중..."

cat <<EOF | kubectl create -f -
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: build-and-scan-run-
  namespace: cicd-builds
spec:
  pipelineRef:
    name: build-and-scan
  params:
    - name: repo-url
      value: "${SAMPLE_REPO}"
    - name: revision
      value: main
    - name: image
      value: "harbor.harbor.svc.cluster.local/cicd/sample-app"
    - name: image-tag
      value: "v1.0.0"
  workspaces:
    - name: shared-workspace
      volumeClaimTemplate:
        spec:
          accessModes:
            - ReadWriteOnce
          resources:
            requests:
              storage: 1Gi
    - name: docker-credentials
      secret:
        secretName: harbor-docker-config
  taskRunTemplate:
    serviceAccountName: tekton-build-sa
  timeouts:
    pipeline: 30m
EOF

log_ok "PipelineRun 생성됨"

echo ""
echo "=============================="
echo " 파이프라인 모니터링"
echo "=============================="
echo ""
echo " 상태 확인:"
echo "   kubectl -n cicd-builds get pipelineruns -w"
echo ""
echo " TaskRun 상태:"
echo "   kubectl -n cicd-builds get taskruns"
echo ""
echo " 빌드 로그 (실시간):"
echo "   kubectl -n cicd-builds logs -l tekton.dev/pipeline=build-and-scan -f --all-containers"
echo ""
echo " 특정 TaskRun 로그:"
echo "   kubectl -n cicd-builds logs -l tekton.dev/pipelineTask=fetch-source -f --all-containers"
echo "   kubectl -n cicd-builds logs -l tekton.dev/pipelineTask=build-push -f --all-containers"
echo "   kubectl -n cicd-builds logs -l tekton.dev/pipelineTask=scan-image -f --all-containers"
echo ""
echo " Tekton Dashboard:"
echo "   http://localhost:30097"
echo ""

#------------------------------------------------------------
# 5. 완료 대기 (선택적)
#------------------------------------------------------------
log_step "5. 파이프라인 완료 대기 중... (Ctrl+C로 건너뛰기 가능)"

PIPELINERUN_NAME=$(kubectl -n cicd-builds get pipelineruns --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}')
echo "PipelineRun: ${PIPELINERUN_NAME}"

# 최대 10분 대기
TIMEOUT=600
ELAPSED=0
while [ $ELAPSED -lt $TIMEOUT ]; do
  STATUS=$(kubectl -n cicd-builds get pipelinerun "$PIPELINERUN_NAME" \
    -o jsonpath='{.status.conditions[0].reason}' 2>/dev/null || echo "Pending")

  case "$STATUS" in
    Succeeded)
      echo ""
      log_ok "파이프라인 성공!"
      echo ""
      echo "Harbor에서 이미지 확인:"
      echo "  http://localhost:30080 → cicd/sample-app"
      echo ""
      curl -sf -u admin:Harbor12345 \
        "http://localhost:30080/api/v2.0/projects/cicd/repositories/sample-app/artifacts?with_scan_overview=true" \
        2>/dev/null | python3 -m json.tool 2>/dev/null || echo "(Harbor API 직접 확인)"
      break
      ;;
    Failed|PipelineRunTimeout)
      echo ""
      log_err "파이프라인 실패: $STATUS"
      echo ""
      echo "디버깅:"
      echo "  kubectl -n cicd-builds describe pipelinerun $PIPELINERUN_NAME"
      echo "  kubectl -n cicd-builds get taskruns"
      break
      ;;
    *)
      echo -ne "\r  상태: ${STATUS} (${ELAPSED}s/${TIMEOUT}s)"
      sleep 10
      ELAPSED=$((ELAPSED + 10))
      ;;
  esac
done

echo ""
echo "============================================================"
echo -e "${GREEN} Phase 2 완료!${NC}"
echo "============================================================"
echo ""
echo " 파이프라인 흐름:"
echo "   git-clone → kaniko-build → Harbor push → Trivy 스캔 확인"
echo ""
echo " 확인할 것:"
echo "   1. Tekton Dashboard (http://localhost:30097) 에서 PipelineRun 확인"
echo "   2. Harbor (http://localhost:30080) 에서 cicd/sample-app 이미지 확인"
echo "   3. Harbor에서 Trivy 스캔 결과 확인"
echo ""
echo " 수동 재실행:"
echo "   kubectl -n cicd-builds create -f ${SCRIPT_DIR}/tekton/05-pipelinerun-manual.yaml"
echo ""
echo " 다음 단계: Phase 3 - Argo CD GitOps 배포 파이프라인"
echo "============================================================"
