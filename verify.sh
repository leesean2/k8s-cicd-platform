#!/bin/bash
set -euo pipefail

#============================================================
# Phase 1 검증 스크립트
# setup.sh 실행 후 각 컴포넌트가 정상인지 확인
#============================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

PASS=0
FAIL=0
WARN=0

check() {
  local name="$1"
  local cmd="$2"
  if eval "$cmd" &>/dev/null; then
    echo -e "  ${GREEN}✓${NC} $name"
    ((PASS++))
  else
    echo -e "  ${RED}✗${NC} $name"
    ((FAIL++))
  fi
}

check_warn() {
  local name="$1"
  local cmd="$2"
  if eval "$cmd" &>/dev/null; then
    echo -e "  ${GREEN}✓${NC} $name"
    ((PASS++))
  else
    echo -e "  ${YELLOW}△${NC} $name (port-forward 필요할 수 있음)"
    ((WARN++))
  fi
}

echo ""
echo "=============================="
echo " Phase 1 검증 시작"
echo "=============================="

echo ""
echo "[클러스터]"
check "kind 클러스터 존재" "kind get clusters | grep -q cicd-platform"
check "노드 3개 Ready" "[ \$(kubectl get nodes --no-headers | grep -c Ready) -eq 3 ]"

echo ""
echo "[Harbor]"
check "harbor-core Running" "kubectl -n harbor get pod -l component=core -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check "harbor-registry Running" "kubectl -n harbor get pod -l component=registry -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check "harbor-database Running" "kubectl -n harbor get pod -l component=database -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check "harbor-redis Running" "kubectl -n harbor get pod -l component=redis -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check "harbor-trivy Running" "kubectl -n harbor get pod -l component=trivy -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check_warn "Harbor API 응답" "curl -sf http://localhost:30080/api/v2.0/health"

echo ""
echo "[Tekton]"
check "pipelines-controller Running" "kubectl -n tekton-pipelines get pod -l app=tekton-pipelines-controller -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check "triggers-controller Running" "kubectl -n tekton-pipelines get pod -l app=tekton-triggers-controller -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check "tekton-dashboard Running" "kubectl -n tekton-pipelines get pod -l app=tekton-dashboard -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check "hello-world Task 존재" "kubectl -n tekton-pipelines get task hello-world"

echo ""
echo "[Argo CD]"
check "argocd-server Running" "kubectl -n argocd get pod -l app.kubernetes.io/name=argocd-server -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check "argocd-repo-server Running" "kubectl -n argocd get pod -l app.kubernetes.io/name=argocd-repo-server -o jsonpath='{.items[0].status.phase}' | grep -q Running"
check "argocd-application-controller Running" "kubectl -n argocd get pod -l app.kubernetes.io/name=argocd-application-controller -o jsonpath='{.items[0].status.containerStatuses[0].ready}' | grep -q true"
check "initial-admin-secret 존재" "kubectl -n argocd get secret argocd-initial-admin-secret"

echo ""
echo "=============================="
echo -e " 결과: ${GREEN}PASS=${PASS}${NC} ${RED}FAIL=${FAIL}${NC} ${YELLOW}WARN=${WARN}${NC}"
echo "=============================="

if [ $FAIL -eq 0 ]; then
  echo -e "\n${GREEN}Phase 1 인프라 구축 성공!${NC}"
  echo "다음 단계로 진행 가능합니다."
else
  echo -e "\n${RED}일부 검증 실패. 위 항목을 확인하세요.${NC}"
  echo ""
  echo "디버깅 명령어:"
  echo "  kubectl -n harbor get pods"
  echo "  kubectl -n tekton-pipelines get pods"
  echo "  kubectl -n argocd get pods"
  echo "  kubectl -n harbor logs deploy/harbor-core --tail=30"
fi
