#!/bin/bash
set -euo pipefail

#============================================================
# Phase 3: Argo CD GitOps 배포 파이프라인 구축
#============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GITOPS_REPO="https://github.com/leesean2/sample-app-deploy.git"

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
# 0. Phase 2 상태 확인
#------------------------------------------------------------
log_step "0. Phase 2 상태 확인"

if curl -sf -u admin:Harbor12345 \
  "http://localhost:30080/api/v2.0/projects/cicd/repositories" 2>/dev/null | grep -q "sample-app"; then
  log_ok "Harbor에 cicd/sample-app 이미지 존재"
else
  log_warn "Harbor에 이미지 없음 - Phase 2를 먼저 완료하세요"
fi

if kubectl -n argocd get pod -l app.kubernetes.io/name=argocd-server -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q Running; then
  log_ok "Argo CD Running"
else
  log_err "Argo CD가 실행 중이지 않습니다."
  exit 1
fi

#------------------------------------------------------------
# 1. GitOps 매니페스트 저장소 준비
#------------------------------------------------------------
log_step "1. GitOps 매니페스트 저장소 준비"

echo ""
echo "GitHub에 'sample-app-deploy' 저장소를 생성하고 매니페스트를 push하세요:"
echo ""
echo "  1) GitHub에서 'sample-app-deploy' 저장소 생성 (Public)"
echo ""
echo "  2) 매니페스트 push:"
echo "     cd ${SCRIPT_DIR}/gitops-repo"
echo "     git init"
echo "     git add ."
echo "     git commit -m 'Initial GitOps manifests for sample-app'"
echo "     git branch -M main"
echo "     git remote add origin ${GITOPS_REPO}"
echo "     git push -u origin main"
echo ""

read -p "GitHub push를 완료했습니까? (y=완료/s=건너뛰기/n=취소): " answer
case "$answer" in
  s|S) log_warn "GitHub push 건너뜀" ;;
  y|Y) log_ok "GitOps 저장소 준비 완료" ;;
  *) echo "취소됨"; exit 0 ;;
esac

#------------------------------------------------------------
# 2. Harbor 이미지를 클러스터 내부에서 pull 가능하도록 설정
#------------------------------------------------------------
log_step "2. Harbor 이미지 pull 설정"

kubectl create namespace sample-app --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace sample-app \
  pod-security.kubernetes.io/enforce=baseline \
  pod-security.kubernetes.io/warn=restricted \
  --overwrite 2>/dev/null || true

echo "kind 노드에 Harbor 레지스트리 설정 중..."

for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
  docker exec "$node" bash -c '
    mkdir -p /etc/containerd/certs.d/harbor.harbor.svc.cluster.local
    cat > /etc/containerd/certs.d/harbor.harbor.svc.cluster.local/hosts.toml << TOML
[host."http://harbor.harbor.svc.cluster.local"]
  capabilities = ["pull", "resolve"]
  skip_verify = true
TOML
    systemctl restart containerd
  ' 2>/dev/null || echo "  ${node}: containerd 설정 실패 (수동 설정 필요할 수 있음)"
done

log_ok "Harbor 레지스트리 설정 완료"

#------------------------------------------------------------
# 3. Argo CD에 Application 등록
#------------------------------------------------------------
log_step "3. Argo CD Application 등록"

# 경로: ~/k8s-cicd-platform/application.yaml
kubectl apply -f "${SCRIPT_DIR}/application.yaml"
log_ok "Argo CD Application 'sample-app' 등록 완료"

echo ""
echo "Argo CD Application 상태:"
kubectl -n argocd get applications
echo ""

#------------------------------------------------------------
# 4. Tekton GitOps 업데이트 Task 배포
#------------------------------------------------------------
log_step "4. Tekton GitOps 업데이트 리소스 배포"

echo ""
echo "GitOps repo에 push하려면 GitHub Personal Access Token이 필요합니다."
echo "GitHub → Settings → Developer settings → Personal access tokens → Tokens (classic)"
echo "필요 권한: repo (Full control of private repositories)"
echo ""
read -p "GitHub PAT를 입력하세요 (건너뛰려면 Enter): " GITHUB_PAT

if [ -n "$GITHUB_PAT" ]; then
  GITOPS_REPO_WITH_AUTH="https://tekton-bot:${GITHUB_PAT}@github.com/leesean2/sample-app-deploy.git"

  kubectl -n cicd-builds create secret generic github-gitops-creds \
    --from-literal=gitops-repo-url="${GITOPS_REPO_WITH_AUTH}" \
    --dry-run=client -o yaml | kubectl apply -f -
  log_ok "GitHub PAT Secret 생성"

  # update-gitops Task 생성 (인증 포함)
  cat <<'TASK_EOF' | kubectl apply -f -
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: update-gitops-repo
  namespace: cicd-builds
spec:
  params:
    - name: gitops-repo-url
      type: string
      description: "GitOps 매니페스트 저장소 URL (인증 포함)"
    - name: image-tag
      type: string
      description: "새로운 이미지 태그"
    - name: git-user-name
      type: string
      default: "tekton-bot"
    - name: git-user-email
      type: string
      default: "tekton-bot@cicd-platform.local"
  workspaces:
    - name: source
      description: GitOps repo 클론용 workspace
  steps:
    - name: update-and-push
      image: alpine/git:2.43.0
      script: |
        #!/bin/sh
        set -ex

        cd $(workspaces.source.path)
        git clone "$(params.gitops-repo-url)" gitops
        cd gitops

        git config user.name "$(params.git-user-name)"
        git config user.email "$(params.git-user-email)"

        sed -i "s/newTag: .*/newTag: $(params.image-tag)/" kustomization.yaml

        echo "=== Updated kustomization.yaml ==="
        cat kustomization.yaml

        if git diff --quiet; then
          echo "No changes to commit"
        else
          git add kustomization.yaml
          git commit -m "chore: update sample-app image to $(params.image-tag)

        Automated by Tekton Pipeline
        Build timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"

          git push origin main
          echo "GitOps repo updated! Argo CD will auto-sync."
        fi
TASK_EOF
  log_ok "update-gitops-repo Task 배포 (PAT 인증 모드)"

else
  log_warn "GitHub PAT 건너뜀 - GitOps 자동 업데이트 불가 (수동 push 필요)"

  # 경로: ~/k8s-cicd-platform/tekton/06-task-update-gitops.yaml
  kubectl apply -f "${SCRIPT_DIR}/tekton/06-task-update-gitops.yaml"
  log_ok "update-gitops-repo Task 배포 (수동 push 모드)"
fi

# 경로: ~/k8s-cicd-platform/07-pipeline-full.yaml
kubectl apply -f "${SCRIPT_DIR}/07-pipeline-full.yaml"
log_ok "build-scan-deploy Pipeline 배포"

echo ""
kubectl -n cicd-builds get tasks
kubectl -n cicd-builds get pipelines

#------------------------------------------------------------
# 5. Argo CD 동기화 확인
#------------------------------------------------------------
log_step "5. Argo CD 동기화 상태 확인"

echo "Argo CD가 GitOps repo를 동기화하는지 확인 중..."
sleep 10

SYNC_STATUS=$(kubectl -n argocd get application sample-app \
  -o jsonpath='{.status.sync.status}' 2>/dev/null || echo "Unknown")
HEALTH_STATUS=$(kubectl -n argocd get application sample-app \
  -o jsonpath='{.status.health.status}' 2>/dev/null || echo "Unknown")

echo "  Sync:   ${SYNC_STATUS}"
echo "  Health: ${HEALTH_STATUS}"

if [ "$SYNC_STATUS" = "Synced" ]; then
  log_ok "Argo CD 동기화 성공!"
elif [ "$SYNC_STATUS" = "OutOfSync" ]; then
  log_warn "OutOfSync 상태 - 아래 명령으로 수동 동기화 가능"
  echo "  kubectl -n argocd patch application sample-app --type merge -p '{\"operation\":{\"initiatedBy\":{\"username\":\"admin\"},\"sync\":{\"revision\":\"main\"}}}'"
else
  log_warn "동기화 상태: ${SYNC_STATUS} (GitOps repo가 있는지 확인)"
fi

#------------------------------------------------------------
# 6. 드리프트 감지 데모 안내
#------------------------------------------------------------
log_step "6. 드리프트 감지 데모 안내"

echo ""
echo "=============================="
echo " 드리프트 감지 데모 방법"
echo "=============================="
echo ""
echo " 1) 현재 배포 상태 확인:"
echo "    kubectl -n sample-app get deploy sample-app"
echo ""
echo " 2) kubectl로 직접 변경 (드리프트 발생):"
echo "    kubectl -n sample-app scale deploy sample-app --replicas=5"
echo ""
echo " 3) Argo CD가 자동 교정하는지 확인 (selfHeal=true):"
echo "    kubectl -n sample-app get deploy sample-app -w"
echo "    # 잠시 후 replicas가 2로 자동 복구됨"
echo ""

#------------------------------------------------------------
# 7. End-to-End 테스트 안내
#------------------------------------------------------------
log_step "7. End-to-End 파이프라인 테스트"

if [ -n "${GITHUB_PAT:-}" ]; then
  GITOPS_URL_FOR_PIPELINE=$(kubectl -n cicd-builds get secret github-gitops-creds \
    -o jsonpath='{.data.gitops-repo-url}' 2>/dev/null | base64 -d)

  echo ""
  echo "전체 흐름 테스트 명령어:"
  echo ""
  cat << PIPELINEEOF
cat <<'EOF' | kubectl create -f -
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: full-deploy-run-
  namespace: cicd-builds
spec:
  pipelineRef:
    name: build-scan-deploy
  params:
    - name: repo-url
      value: "https://github.com/leesean2/sample-app.git"
    - name: revision
      value: main
    - name: image
      value: "harbor.harbor.svc.cluster.local/cicd/sample-app"
    - name: image-tag
      value: "v1.1.0"
    - name: gitops-repo-url
      value: "${GITOPS_URL_FOR_PIPELINE}"
  taskRunTemplate:
    serviceAccountName: tekton-build-sa
  timeouts:
    pipeline: 30m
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
    - name: gitops-workspace
      volumeClaimTemplate:
        spec:
          accessModes:
            - ReadWriteOnce
          resources:
            requests:
              storage: 500Mi
EOF
PIPELINEEOF

else
  echo ""
  echo "GitHub PAT가 설정되지 않아 수동 모드입니다."
  echo ""
  echo "빌드 후 수동으로 GitOps repo 업데이트:"
  echo "  cd ~/k8s-cicd-platform/gitops-repo"
  echo "  sed -i 's/newTag: .*/newTag: v1.1.0/' kustomization.yaml"
  echo "  git add . && git commit -m 'Update to v1.1.0' && git push"
fi

echo ""
echo "============================================================"
echo -e "${GREEN} Phase 3 완료!${NC}"
echo "============================================================"
echo ""
echo " GitOps 배포 흐름:"
echo "   Tekton 빌드 → Harbor push → GitOps repo 업데이트"
echo "   → Argo CD 자동 감지 → 클러스터에 배포"
echo ""
echo " 확인 포인트:"
echo "   1. Argo CD UI: http://localhost:30090"
echo "   2. 배포 상태: kubectl -n sample-app get pods"
echo "   3. 앱 테스트: kubectl -n sample-app port-forward svc/sample-app 8888:80"
echo "      → http://localhost:8888"
echo ""
echo " 다음 단계: Phase 4 - 보안 및 컴플라이언스 강화"
echo "============================================================"
