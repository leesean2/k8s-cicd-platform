#!/bin/bash
set -euo pipefail

#============================================================
# Kubernetes 네이티브 CI/CD 플랫폼 - Phase 1: 인프라 기반 구축
#============================================================
# 실행 환경: WSL2 + Docker Desktop
# 소요 시간: 약 15~20분
#============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_NAME="cicd-platform"

# 색상 정의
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
# 0. 사전 요건 확인
#------------------------------------------------------------
log_step "0. 사전 요건 확인"

for cmd in docker kubectl kind helm; do
  if ! command -v $cmd &>/dev/null; then
    log_err "$cmd 이 설치되어 있지 않습니다."
    case $cmd in
      kind)
        echo "  설치: go install sigs.k8s.io/kind@v0.25.0"
        echo "  또는: curl -Lo ./kind https://kind.sigs.k8s.io/dl/v0.25.0/kind-linux-amd64 && chmod +x ./kind && sudo mv ./kind /usr/local/bin/"
        ;;
      helm)
        echo "  설치: curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash"
        ;;
      kubectl)
        echo "  설치: curl -LO https://dl.k8s.io/release/\$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl && chmod +x kubectl && sudo mv kubectl /usr/local/bin/"
        ;;
      docker)
        echo "  Docker Desktop이 실행 중인지 확인하세요."
        ;;
    esac
    exit 1
  fi
done

# Docker 데몬 확인
if ! docker info &>/dev/null; then
  log_err "Docker 데몬이 실행되지 않고 있습니다. Docker Desktop을 시작하세요."
  exit 1
fi

log_ok "모든 사전 요건 충족"

#------------------------------------------------------------
# 1. kind 클러스터 생성
#------------------------------------------------------------
log_step "1. kind 클러스터 생성 (3노드: 1 control-plane + 2 worker)"

if kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
  log_warn "클러스터 '${CLUSTER_NAME}'가 이미 존재합니다. 재생성하시겠습니까? (y/N)"
  read -r answer
  if [[ "$answer" =~ ^[Yy]$ ]]; then
    kind delete cluster --name "$CLUSTER_NAME"
    log_ok "기존 클러스터 삭제 완료"
  else
    log_ok "기존 클러스터 사용"
  fi
fi

if ! kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
  kind create cluster --config "${SCRIPT_DIR}/kind-config.yaml" --wait 120s
  log_ok "클러스터 생성 완료"
fi

# kubeconfig 설정
kubectl cluster-info --context "kind-${CLUSTER_NAME}"
log_ok "kubectl 연결 확인"

echo ""
kubectl get nodes -o wide
echo ""

#------------------------------------------------------------
# 2. 네임스페이스 생성
#------------------------------------------------------------
log_step "2. 네임스페이스 생성"

for ns in harbor tekton-pipelines argocd; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
done

log_ok "네임스페이스 생성 완료"
kubectl get namespaces | grep -E "harbor|tekton|argocd"

#------------------------------------------------------------
# 3. Harbor 설치
#------------------------------------------------------------
log_step "3. Harbor 설치 (컨테이너 이미지 레지스트리)"

# Helm repo 추가
helm repo add harbor https://helm.goharbor.io
helm repo update

# Harbor 설치
helm upgrade --install harbor harbor/harbor \
  --namespace harbor \
  --values "${SCRIPT_DIR}/harbor-values.yaml" \
  --wait \
  --timeout 10m

log_ok "Harbor 설치 완료"
echo ""
echo "Harbor UI: http://localhost:30080"
echo "  admin / Harbor12345"
echo ""

# Harbor 준비 대기
log_step "3-1. Harbor 준비 대기..."
kubectl -n harbor rollout status deployment/harbor-core --timeout=300s
kubectl -n harbor rollout status deployment/harbor-registry --timeout=300s
log_ok "Harbor 정상 동작 확인"

#------------------------------------------------------------
# 4. Tekton Pipelines 설치
#------------------------------------------------------------
log_step "4. Tekton Pipelines 설치"

# Tekton Pipelines (최신 안정 버전)
kubectl apply --filename https://storage.googleapis.com/tekton-releases/pipeline/latest/release.yaml

# Tekton Triggers
kubectl apply --filename https://storage.googleapis.com/tekton-releases/triggers/latest/release.yaml
kubectl apply --filename https://storage.googleapis.com/tekton-releases/triggers/latest/interceptors.yaml

# Tekton Dashboard
kubectl apply --filename https://storage.googleapis.com/tekton-releases/dashboard/latest/release.yaml

# 준비 대기
log_step "4-1. Tekton 컨트롤러 준비 대기..."
kubectl -n tekton-pipelines rollout status deployment/tekton-pipelines-controller --timeout=300s
kubectl -n tekton-pipelines rollout status deployment/tekton-triggers-controller --timeout=300s
kubectl -n tekton-pipelines rollout status deployment/tekton-dashboard --timeout=300s

log_ok "Tekton 설치 완료"

# Dashboard NodePort 설정
kubectl -n tekton-pipelines patch svc tekton-dashboard \
  --type='json' \
  -p='[{"op": "replace", "path": "/spec/type", "value": "NodePort"},
       {"op": "replace", "path": "/spec/ports/0/nodePort", "value": 30097}]'

echo ""
echo "Tekton Dashboard: http://localhost:30097"
echo ""

#------------------------------------------------------------
# 5. Argo CD 설치
#------------------------------------------------------------
log_step "5. Argo CD 설치"

# Helm repo 추가
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

# Argo CD 설치
helm upgrade --install argocd argo/argo-cd \
  --namespace argocd \
  --values "${SCRIPT_DIR}/argocd-values.yaml" \
  --wait \
  --timeout 10m

log_ok "Argo CD 설치 완료"

# 초기 admin 비밀번호 추출
ARGOCD_PASSWORD=$(kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" 2>/dev/null | base64 -d)

echo ""
echo "Argo CD UI: http://localhost:30090"
echo "  admin / ${ARGOCD_PASSWORD}"
echo ""

#------------------------------------------------------------
# 6. 설치 검증
#------------------------------------------------------------
log_step "6. 전체 설치 검증"

echo ""
echo "=============================="
echo " 클러스터 노드 상태"
echo "=============================="
kubectl get nodes

echo ""
echo "=============================="
echo " Harbor (namespace: harbor)"
echo "=============================="
kubectl -n harbor get pods

echo ""
echo "=============================="
echo " Tekton (namespace: tekton-pipelines)"
echo "=============================="
kubectl -n tekton-pipelines get pods

echo ""
echo "=============================="
echo " Argo CD (namespace: argocd)"
echo "=============================="
kubectl -n argocd get pods

echo ""
echo "=============================="
echo " 포트 포워드 안내"
echo "=============================="
echo ""
echo "NodePort가 안 되면 아래 포트 포워드 사용:"
echo "  Harbor:           kubectl -n harbor port-forward svc/harbor 8080:80 &"
echo "  Tekton Dashboard: kubectl -n tekton-pipelines port-forward svc/tekton-dashboard 9097:9097 &"
echo "  Argo CD:          kubectl -n argocd port-forward svc/argocd-server 8443:80 &"
echo ""

#------------------------------------------------------------
# 7. 검증 테스트 실행
#------------------------------------------------------------
log_step "7. 컴포넌트별 동작 검증"

echo ""
echo "--- Harbor 연결 테스트 ---"
# Harbor health check
if curl -sf http://localhost:30080/api/v2.0/health > /dev/null 2>&1; then
  log_ok "Harbor API 정상 응답"
else
  log_warn "Harbor NodePort 미응답 - port-forward 사용 필요"
fi

echo ""
echo "--- Tekton 검증: Hello World Task ---"
cat <<'TASK_EOF' | kubectl apply -f -
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: hello-world
  namespace: tekton-pipelines
spec:
  steps:
    - name: say-hello
      image: alpine:3.19
      script: |
        #!/bin/sh
        echo "============================================"
        echo " Tekton is working!"
        echo " Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo " Hostname: $(hostname)"
        echo "============================================"
TASK_EOF

# TaskRun 생성
cat <<'RUN_EOF' | kubectl apply -f -
apiVersion: tekton.dev/v1
kind: TaskRun
metadata:
  generateName: hello-world-run-
  namespace: tekton-pipelines
spec:
  taskRef:
    name: hello-world
RUN_EOF

log_ok "Tekton hello-world TaskRun 생성됨"
echo "  확인: kubectl -n tekton-pipelines get taskruns"
echo "  로그: kubectl -n tekton-pipelines logs -l tekton.dev/task=hello-world --tail=20"

echo ""
echo "--- Argo CD 검증: API 서버 상태 ---"
if kubectl -n argocd get pod -l app.kubernetes.io/name=argocd-server -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q "Running"; then
  log_ok "Argo CD 서버 Running"
else
  log_warn "Argo CD 서버 아직 준비 중"
fi

echo ""
echo "============================================================"
echo -e "${GREEN} Phase 1 완료!${NC}"
echo "============================================================"
echo ""
echo " 접속 정보:"
echo "   Harbor:           http://localhost:30080  (admin / Harbor12345)"
echo "   Tekton Dashboard: http://localhost:30097"
echo "   Argo CD:          http://localhost:30090  (admin / ${ARGOCD_PASSWORD:-<아래 명령으로 확인>})"
echo ""
echo " Argo CD 비밀번호 확인:"
echo "   kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
echo ""
echo " 다음 단계: Phase 2 - Tekton + Buildpacks 빌드 파이프라인 구축"
echo "============================================================"
