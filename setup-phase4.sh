#!/bin/bash
set -euo pipefail

#============================================================
# Phase 4: 보안 및 컴플라이언스 강화
#============================================================
# 1. Cosign 이미지 서명 및 검증
# 2. Tekton 파이프라인 최소 권한 ServiceAccount
# 3. Argo CD RBAC (프로젝트별 배포 권한 분리)
# 4. Harbor 보안 정책 강화
# 5. 이미지 서명 검증 Tekton Task 추가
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
# 0. 사전 상태 확인
#------------------------------------------------------------
log_step "0. 사전 상태 확인"

kubectl -n sample-app get deploy sample-app -o jsonpath='{.status.readyReplicas}' | grep -q "2" && \
  log_ok "sample-app Running (2 replicas)" || log_warn "sample-app 상태 확인 필요"

kubectl -n harbor get pod -l component=core -o jsonpath='{.items[0].status.phase}' | grep -q Running && \
  log_ok "Harbor Running" || log_err "Harbor 비정상"

#------------------------------------------------------------
# 1. Cosign 설치 및 키 생성
#------------------------------------------------------------
log_step "1. Cosign 설치 및 서명 키 생성"

if ! command -v cosign &>/dev/null; then
  echo "Cosign 설치 중..."
  COSIGN_VERSION="v2.4.1"
  curl -sSfL "https://github.com/sigstore/cosign/releases/download/${COSIGN_VERSION}/cosign-linux-amd64" -o /tmp/cosign
  chmod +x /tmp/cosign
  sudo mv /tmp/cosign /usr/local/bin/cosign
fi

cosign version
log_ok "Cosign 설치 완료"

# 서명 키 생성 (비밀번호 없이)
COSIGN_KEY_DIR="${SCRIPT_DIR}/cosign-keys"
mkdir -p "$COSIGN_KEY_DIR"

if [ ! -f "${COSIGN_KEY_DIR}/cosign.key" ]; then
  echo "서명 키 생성 중..."
  COSIGN_PASSWORD="" cosign generate-key-pair --output-key-prefix="${COSIGN_KEY_DIR}/cosign"
  log_ok "Cosign 키 생성 완료"
  echo "  Private key: ${COSIGN_KEY_DIR}/cosign.key"
  echo "  Public key:  ${COSIGN_KEY_DIR}/cosign.pub"
else
  log_ok "Cosign 키 이미 존재"
fi

# Kubernetes Secret으로 키 저장 (Tekton에서 사용)
kubectl -n cicd-builds create secret generic cosign-keys \
  --from-file=cosign.key="${COSIGN_KEY_DIR}/cosign.key" \
  --from-file=cosign.pub="${COSIGN_KEY_DIR}/cosign.pub" \
  --from-literal=cosign.password="" \
  --dry-run=client -o yaml | kubectl apply -f -
log_ok "Cosign 키 Secret 생성 (cicd-builds)"

# sample-app 네임스페이스에도 공개 키 저장 (검증용)
kubectl -n sample-app create secret generic cosign-pub-key \
  --from-file=cosign.pub="${COSIGN_KEY_DIR}/cosign.pub" \
  --dry-run=client -o yaml | kubectl apply -f -
log_ok "Cosign 공개 키 Secret 생성 (sample-app)"

#------------------------------------------------------------
# 2. Cosign으로 기존 이미지 서명
#------------------------------------------------------------
log_step "2. 기존 Harbor 이미지에 Cosign 서명"

IMAGE="harbor.harbor.svc.cluster.local/cicd/sample-app:v1.0.0"
# 로컬에서 Harbor에 접근할 때는 localhost 사용
IMAGE_LOCAL="localhost:30080/cicd/sample-app:v1.0.0"

echo "이미지 서명 중: ${IMAGE_LOCAL}"
COSIGN_PASSWORD="" cosign sign --key "${COSIGN_KEY_DIR}/cosign.key" \
  --allow-insecure-registry \
  --allow-http-registry \
  "${IMAGE_LOCAL}" 2>/dev/null && \
  log_ok "이미지 서명 완료" || \
  log_warn "이미지 서명 실패 (Harbor 접근 확인 필요 - 수동 서명 가이드 참고)"

#------------------------------------------------------------
# 3. Tekton Task: Cosign 서명
#------------------------------------------------------------
log_step "3. Tekton Cosign 서명 Task 배포"

cat <<'EOF' | kubectl apply -f -
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: cosign-sign
  namespace: cicd-builds
spec:
  params:
    - name: image
      type: string
      description: "서명할 이미지 (레지스트리 포함 전체 경로)"
    - name: image-tag
      type: string
      default: latest
  workspaces:
    - name: cosign-keys
      description: Cosign 서명 키
  steps:
    - name: sign
      image: bitnami/cosign:2.4.1
      script: |
        #!/bin/sh
        set -ex
        IMAGE="$(params.image):$(params.image-tag)"
        echo "Signing image: ${IMAGE}"

        export COSIGN_PASSWORD=""
        cosign sign \
          --key $(workspaces.cosign-keys.path)/cosign.key \
          --allow-insecure-registry \
          --allow-http-registry \
          --yes \
          "${IMAGE}"

        echo "Image signed successfully!"
      env:
        - name: COSIGN_PASSWORD
          value: ""
EOF
log_ok "cosign-sign Task 배포"

#------------------------------------------------------------
# 4. Tekton Task: Cosign 서명 검증
#------------------------------------------------------------
log_step "4. Tekton Cosign 검증 Task 배포"

cat <<'EOF' | kubectl apply -f -
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: cosign-verify
  namespace: cicd-builds
spec:
  params:
    - name: image
      type: string
      description: "검증할 이미지"
    - name: image-tag
      type: string
      default: latest
  workspaces:
    - name: cosign-keys
      description: Cosign 공개 키
  steps:
    - name: verify
      image: bitnami/cosign:2.4.1
      script: |
        #!/bin/sh
        set -ex
        IMAGE="$(params.image):$(params.image-tag)"
        echo "Verifying image signature: ${IMAGE}"

        cosign verify \
          --key $(workspaces.cosign-keys.path)/cosign.pub \
          --allow-insecure-registry \
          --allow-http-registry \
          "${IMAGE}"

        echo "Signature verification passed!"
EOF
log_ok "cosign-verify Task 배포"

#------------------------------------------------------------
# 5. 보안 강화 Pipeline (build → sign → scan → verify → deploy)
#------------------------------------------------------------
log_step "5. 보안 강화 Pipeline 배포"

cat <<'EOF' | kubectl apply -f -
apiVersion: tekton.dev/v1
kind: Pipeline
metadata:
  name: secure-build-deploy
  namespace: cicd-builds
spec:
  params:
    - name: repo-url
      type: string
    - name: revision
      type: string
      default: main
    - name: image
      type: string
      default: "harbor.harbor.svc.cluster.local/cicd/sample-app"
    - name: image-tag
      type: string
    - name: gitops-repo-url
      type: string
      default: "https://github.com/leesean2/sample-app-deploy.git"

  workspaces:
    - name: shared-workspace
    - name: docker-credentials
    - name: cosign-keys
    - name: gitops-workspace

  tasks:
    # 1. Git Clone
    - name: fetch-source
      taskRef:
        name: git-clone
      workspaces:
        - name: source
          workspace: shared-workspace
      params:
        - name: repo-url
          value: $(params.repo-url)
        - name: revision
          value: $(params.revision)

    # 2. Build & Push
    - name: build-push
      taskRef:
        name: kaniko-build
      runAfter: [fetch-source]
      workspaces:
        - name: source
          workspace: shared-workspace
        - name: dockerconfig
          workspace: docker-credentials
      params:
        - name: image
          value: $(params.image)
        - name: image-tag
          value: $(params.image-tag)

    # 3. Cosign Sign (빌드 직후 서명)
    - name: sign-image
      taskRef:
        name: cosign-sign
      runAfter: [build-push]
      workspaces:
        - name: cosign-keys
          workspace: cosign-keys
      params:
        - name: image
          value: $(params.image)
        - name: image-tag
          value: $(params.image-tag)

    # 4. Trivy Scan
    - name: scan-image
      taskRef:
        name: trivy-scan-check
      runAfter: [sign-image]
      params:
        - name: project
          value: cicd
        - name: repository
          value: sample-app
        - name: tag
          value: $(params.image-tag)
        - name: fail-on-critical
          value: "true"

    # 5. Cosign Verify (배포 전 서명 재검증)
    - name: verify-image
      taskRef:
        name: cosign-verify
      runAfter: [scan-image]
      workspaces:
        - name: cosign-keys
          workspace: cosign-keys
      params:
        - name: image
          value: $(params.image)
        - name: image-tag
          value: $(params.image-tag)

    # 6. GitOps Update
    - name: update-deploy
      taskRef:
        name: update-gitops-repo
      runAfter: [verify-image]
      workspaces:
        - name: source
          workspace: gitops-workspace
      params:
        - name: gitops-repo-url
          value: $(params.gitops-repo-url)
        - name: image-tag
          value: $(params.image-tag)
EOF
log_ok "secure-build-deploy Pipeline 배포"

#------------------------------------------------------------
# 6. Tekton ServiceAccount 최소 권한 강화
#------------------------------------------------------------
log_step "6. Tekton ServiceAccount 최소 권한 RBAC"

cat <<'EOF' | kubectl apply -f -
# 빌드 SA가 cicd-builds 네임스페이스에서만 동작하도록 제한
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: tekton-build-role
  namespace: cicd-builds
rules:
  # PipelineRun/TaskRun 상태 업데이트에 필요
  - apiGroups: ["tekton.dev"]
    resources: ["pipelineruns", "taskruns"]
    verbs: ["get", "list", "watch"]
  # workspace PVC 생성/삭제
  - apiGroups: [""]
    resources: ["persistentvolumeclaims"]
    verbs: ["get", "list", "create", "delete"]
  # Secret 읽기 (레지스트리 인증, cosign 키)
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: tekton-build-rb
  namespace: cicd-builds
subjects:
  - kind: ServiceAccount
    name: tekton-build-sa
    namespace: cicd-builds
roleRef:
  kind: Role
  name: tekton-build-role
  apiGroup: rbac.authorization.k8s.io
EOF
log_ok "Tekton ServiceAccount RBAC 적용"

#------------------------------------------------------------
# 7. Argo CD RBAC 프로젝트 분리
#------------------------------------------------------------
log_step "7. Argo CD RBAC - 프로젝트별 권한 분리"

cat <<'EOF' | kubectl apply -f -
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: production
  namespace: argocd
spec:
  description: "프로덕션 배포 프로젝트"
  # 소스 제한: sample-app-deploy repo만 허용
  sourceRepos:
    - "https://github.com/leesean2/sample-app-deploy.git"
  # 배포 대상 제한
  destinations:
    - namespace: sample-app
      server: https://kubernetes.default.svc
  # 허용 리소스 제한
  clusterResourceWhitelist:
    - group: ""
      kind: Namespace
  namespaceResourceWhitelist:
    - group: "apps"
      kind: Deployment
    - group: ""
      kind: Service
    - group: ""
      kind: ConfigMap
    - group: ""
      kind: Secret
  # 위험한 리소스 차단
  namespaceResourceBlacklist:
    - group: ""
      kind: ResourceQuota
    - group: "rbac.authorization.k8s.io"
      kind: Role
    - group: "rbac.authorization.k8s.io"
      kind: RoleBinding
---
# read-only 역할
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-rbac-cm
  namespace: argocd
data:
  policy.csv: |
    # 개발자: 읽기 + sync만 가능
    p, role:developer, applications, get, production/*, allow
    p, role:developer, applications, sync, production/*, allow
    p, role:developer, applications, action/*, production/*, allow
    p, role:developer, logs, get, production/*, allow

    # 운영자: 전체 관리
    p, role:operator, applications, *, */*, allow
    p, role:operator, clusters, *, *, allow
    p, role:operator, repositories, *, *, allow
    p, role:operator, projects, *, *, allow

    # 기본: 읽기만
    p, role:readonly, applications, get, */*, allow
    p, role:readonly, logs, get, */*, allow

    # admin 그룹 매핑
    g, admin, role:admin
  policy.default: role:readonly
EOF
log_ok "Argo CD RBAC 프로젝트 및 권한 설정 완료"

#------------------------------------------------------------
# 8. Harbor 보안 정책 강화
#------------------------------------------------------------
log_step "8. Harbor 보안 정책 강화"

# 자동 스캔 확인
echo "cicd 프로젝트 자동 스캔 설정 확인..."
curl -sf -u admin:Harbor12345 \
  "http://localhost:30080/api/v2.0/projects/cicd" 2>/dev/null | \
  python3 -c "import sys,json; d=json.load(sys.stdin); print(f'  auto_scan: {d.get(\"metadata\",{}).get(\"auto_scan\",\"N/A\")}')" 2>/dev/null || \
  echo "  Harbor API 확인 필요"

# 취약점 차단 정책 설정 (Critical 이미지 pull 방지)
echo "취약점 차단 정책 설정 중..."
curl -sf -u admin:Harbor12345 \
  -X PUT "http://localhost:30080/api/v2.0/projects/cicd" \
  -H "Content-Type: application/json" \
  -d '{
    "metadata": {
      "auto_scan": "true",
      "prevent_vul": "true",
      "severity": "critical"
    }
  }' 2>/dev/null && log_ok "Harbor: Critical 취약점 이미지 pull 차단 활성화" || \
  log_warn "Harbor 정책 설정 실패 (수동 설정 필요)"

# Content Trust (Cosign/Notation) 확인
echo ""
echo "Harbor Content Trust 설정:"
echo "  Harbor UI → cicd 프로젝트 → Configuration → Content Trust"
echo "  'Cosign' 체크하면 서명 안 된 이미지 배포 차단 가능"

#------------------------------------------------------------
# 9. 보안 검증
#------------------------------------------------------------
log_step "9. 보안 설정 검증"

echo ""
echo "=============================="
echo " 보안 설정 체크리스트"
echo "=============================="

echo ""
echo "[Cosign 이미지 서명]"
echo -n "  Cosign 키 존재: "
[ -f "${COSIGN_KEY_DIR}/cosign.key" ] && echo -e "${GREEN}✓${NC}" || echo -e "${RED}✗${NC}"
echo -n "  Cosign Secret (cicd-builds): "
kubectl -n cicd-builds get secret cosign-keys &>/dev/null && echo -e "${GREEN}✓${NC}" || echo -e "${RED}✗${NC}"
echo -n "  cosign-sign Task: "
kubectl -n cicd-builds get task cosign-sign &>/dev/null && echo -e "${GREEN}✓${NC}" || echo -e "${RED}✗${NC}"
echo -n "  cosign-verify Task: "
kubectl -n cicd-builds get task cosign-verify &>/dev/null && echo -e "${GREEN}✓${NC}" || echo -e "${RED}✗${NC}"

echo ""
echo "[Pipeline 보안]"
echo -n "  secure-build-deploy Pipeline: "
kubectl -n cicd-builds get pipeline secure-build-deploy &>/dev/null && echo -e "${GREEN}✓${NC}" || echo -e "${RED}✗${NC}"
echo -n "  Tekton RBAC Role: "
kubectl -n cicd-builds get role tekton-build-role &>/dev/null && echo -e "${GREEN}✓${NC}" || echo -e "${RED}✗${NC}"

echo ""
echo "[Argo CD RBAC]"
echo -n "  production AppProject: "
kubectl -n argocd get appproject production &>/dev/null && echo -e "${GREEN}✓${NC}" || echo -e "${RED}✗${NC}"
echo -n "  RBAC ConfigMap: "
kubectl -n argocd get cm argocd-rbac-cm &>/dev/null && echo -e "${GREEN}✓${NC}" || echo -e "${RED}✗${NC}"

echo ""
echo "[Harbor 보안]"
echo -n "  Trivy 스캐너 (v0.69.3 - safe): "
kubectl -n harbor exec harbor-trivy-0 -- trivy --version 2>/dev/null | grep -q "0.69.3" && echo -e "${GREEN}✓${NC}" || echo -e "${YELLOW}확인 필요${NC}"

echo ""
echo "=============================="
echo " 보안 강화 파이프라인 흐름"
echo "=============================="
echo ""
echo "  git-clone → kaniko-build → cosign-sign → trivy-scan → cosign-verify → update-gitops"
echo "              ↓               ↓              ↓             ↓"
echo "           Harbor push    서명 첨부     취약점 확인    서명 재검증"
echo "                                      (CRITICAL→실패)  (변조 감지→실패)"
echo ""

#------------------------------------------------------------
# 10. 보안 파이프라인 테스트 안내
#------------------------------------------------------------
log_step "10. 보안 파이프라인 테스트 안내"

echo ""
echo "secure-build-deploy 파이프라인 실행:"
echo ""
cat << 'PIPELINEEOF'
cat <<'EOF' | kubectl create -f -
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: secure-deploy-run-
  namespace: cicd-builds
spec:
  pipelineRef:
    name: secure-build-deploy
  params:
    - name: repo-url
      value: "https://github.com/leesean2/sample-app.git"
    - name: revision
      value: main
    - name: image
      value: "harbor.harbor.svc.cluster.local/cicd/sample-app"
    - name: image-tag
      value: "v2.0.0-signed"
    - name: gitops-repo-url
      value: "https://github.com/leesean2/sample-app-deploy.git"
  taskRunTemplate:
    serviceAccountName: tekton-build-sa
  timeouts:
    pipeline: 30m
  workspaces:
    - name: shared-workspace
      volumeClaimTemplate:
        spec:
          accessModes: [ReadWriteOnce]
          resources:
            requests:
              storage: 1Gi
    - name: docker-credentials
      secret:
        secretName: harbor-docker-config
    - name: cosign-keys
      secret:
        secretName: cosign-keys
    - name: gitops-workspace
      volumeClaimTemplate:
        spec:
          accessModes: [ReadWriteOnce]
          resources:
            requests:
              storage: 500Mi
EOF
PIPELINEEOF

echo ""
echo "============================================================"
echo -e "${GREEN} Phase 4 완료!${NC}"
echo "============================================================"
echo ""
echo " 보안 강화 항목:"
echo "   1. Cosign 이미지 서명/검증 파이프라인"
echo "   2. Tekton SA 최소 권한 RBAC"
echo "   3. Argo CD 프로젝트별 권한 분리"
echo "   4. Harbor Critical 취약점 이미지 차단"
echo "   5. Trivy v0.69.3 버전 고정 (공급망 침해 대응)"
echo ""
echo " 다음 단계: Phase 5 - 통합 데모 및 대시보드"
echo "============================================================"
