#!/bin/bash
set -euo pipefail

#============================================================
# Phase 5: 통합 데모 및 대시보드
#============================================================
# 1. Prometheus 설치 (파이프라인 메트릭 수집)
# 2. Grafana 설치 + CI/CD 대시보드
# 3. End-to-End 데모 시나리오 준비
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
# 0. 전체 상태 확인
#------------------------------------------------------------
log_step "0. 전체 플랫폼 상태 확인"

CHECKS=0
PASSED=0

for check in \
  "Harbor:kubectl -n harbor get pod -l component=core -o jsonpath={.items[0].status.phase}" \
  "Tekton:kubectl -n tekton-pipelines get pod -l app=tekton-pipelines-controller -o jsonpath={.items[0].status.phase}" \
  "ArgoCD:kubectl -n argocd get pod -l app.kubernetes.io/name=argocd-server -o jsonpath={.items[0].status.phase}" \
  "SampleApp:kubectl -n sample-app get deploy sample-app -o jsonpath={.status.readyReplicas}"
do
  NAME="${check%%:*}"
  CMD="${check#*:}"
  CHECKS=$((CHECKS+1))
  RESULT=$(eval "$CMD" 2>/dev/null)
  if [ "$RESULT" = "Running" ] || [ "$RESULT" = "2" ]; then
    log_ok "$NAME"
    PASSED=$((PASSED+1))
  else
    log_warn "$NAME (상태: ${RESULT:-unknown})"
  fi
done

echo ""
echo "  ${PASSED}/${CHECKS} 컴포넌트 정상"

#------------------------------------------------------------
# 1. Prometheus + Grafana 설치
#------------------------------------------------------------
log_step "1. Prometheus + Grafana 설치"

kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace monitoring \
  pod-security.kubernetes.io/enforce=baseline \
  pod-security.kubernetes.io/warn=restricted \
  --overwrite 2>/dev/null || true

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update

helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
  --namespace monitoring \
  --set prometheus.prometheusSpec.resources.requests.memory=256Mi \
  --set prometheus.prometheusSpec.resources.requests.cpu=100m \
  --set alertmanager.enabled=false \
  --set nodeExporter.enabled=true \
  --set grafana.enabled=true \
  --set grafana.adminPassword=admin123 \
  --set grafana.service.type=NodePort \
  --set grafana.service.nodePort=30092 \
  --set grafana.resources.requests.memory=128Mi \
  --set grafana.resources.requests.cpu=50m \
  --wait \
  --timeout 10m

log_ok "Prometheus + Grafana 설치 완료"
echo ""
echo "  Grafana: http://localhost:30092  (admin / admin123)"
echo ""

#------------------------------------------------------------
# 2. Tekton / Harbor 메트릭 수집 설정
#------------------------------------------------------------
log_step "2. 메트릭 수집 ServiceMonitor 설정"

cat <<'EOF' | kubectl apply -f -
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: tekton-pipelines
  namespace: monitoring
  labels:
    release: prometheus
spec:
  namespaceSelector:
    matchNames: [tekton-pipelines]
  selector:
    matchLabels:
      app: tekton-pipelines-controller
  endpoints:
    - port: metrics
      interval: 30s
      path: /metrics
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: tekton-triggers
  namespace: monitoring
  labels:
    release: prometheus
spec:
  namespaceSelector:
    matchNames: [tekton-pipelines]
  selector:
    matchLabels:
      app: tekton-triggers-controller
  endpoints:
    - port: metrics
      interval: 30s
      path: /metrics
EOF
log_ok "Tekton ServiceMonitor 생성"

#------------------------------------------------------------
# 3. Grafana CI/CD 대시보드
#------------------------------------------------------------
log_step "3. Grafana CI/CD 대시보드 배포"

cat <<'DASHBOARD_EOF' | kubectl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: cicd-dashboard
  namespace: monitoring
  labels:
    grafana_dashboard: "1"
data:
  cicd-pipeline-dashboard.json: |
    {
      "title": "CI/CD Pipeline Dashboard",
      "uid": "cicd-pipeline-overview",
      "version": 1,
      "editable": true,
      "panels": [
        {
          "title": "PipelineRun 총 실행 횟수",
          "type": "stat",
          "gridPos": {"h":4,"w":6,"x":0,"y":0},
          "targets": [{"expr": "tekton_pipelines_controller_pipelinerun_count", "legendFormat": "Total"}],
          "fieldConfig": {"defaults": {"thresholds": {"steps": [{"color":"green","value":null}]}}}
        },
        {
          "title": "PipelineRun 성공률",
          "type": "gauge",
          "gridPos": {"h":4,"w":6,"x":6,"y":0},
          "targets": [{"expr": "sum(tekton_pipelines_controller_pipelinerun_count{status=\"success\"}) / sum(tekton_pipelines_controller_pipelinerun_count) * 100", "legendFormat": "Success %"}],
          "fieldConfig": {"defaults": {"max":100,"min":0,"unit":"percent","thresholds": {"steps": [{"color":"red","value":null},{"color":"yellow","value":70},{"color":"green","value":90}]}}}
        },
        {
          "title": "PipelineRun p95 소요 시간",
          "type": "stat",
          "gridPos": {"h":4,"w":6,"x":12,"y":0},
          "targets": [{"expr": "histogram_quantile(0.95, sum(rate(tekton_pipelines_controller_pipelinerun_duration_seconds_bucket[1h])) by (le))", "legendFormat": "p95"}],
          "fieldConfig": {"defaults": {"unit":"s","thresholds": {"steps": [{"color":"green","value":null},{"color":"yellow","value":300},{"color":"red","value":600}]}}}
        },
        {
          "title": "실행 중 PipelineRun",
          "type": "stat",
          "gridPos": {"h":4,"w":6,"x":18,"y":0},
          "targets": [{"expr": "tekton_pipelines_controller_running_pipelineruns_count", "legendFormat": "Running"}],
          "fieldConfig": {"defaults": {"thresholds": {"steps": [{"color":"green","value":null},{"color":"yellow","value":3}]}}}
        },
        {
          "title": "PipelineRun 상태 추이",
          "type": "timeseries",
          "gridPos": {"h":8,"w":12,"x":0,"y":4},
          "targets": [
            {"expr": "sum(tekton_pipelines_controller_pipelinerun_count{status=\"success\"}) or vector(0)", "legendFormat": "Success"},
            {"expr": "sum(tekton_pipelines_controller_pipelinerun_count{status=\"failed\"}) or vector(0)", "legendFormat": "Failed"}
          ]
        },
        {
          "title": "TaskRun 단계별 소요 시간",
          "type": "timeseries",
          "gridPos": {"h":8,"w":12,"x":12,"y":4},
          "targets": [{"expr": "histogram_quantile(0.95, sum(rate(tekton_pipelines_controller_taskrun_duration_seconds_bucket[1h])) by (le, task))", "legendFormat": "{{task}} p95"}],
          "fieldConfig": {"defaults": {"unit":"s"}}
        },
        {
          "title": "노드 CPU 사용률",
          "type": "timeseries",
          "gridPos": {"h":8,"w":12,"x":0,"y":12},
          "targets": [{"expr": "100 - (avg by(instance) (rate(node_cpu_seconds_total{mode=\"idle\"}[5m])) * 100)", "legendFormat": "{{instance}}"}],
          "fieldConfig": {"defaults": {"unit":"percent","max":100}}
        },
        {
          "title": "노드 메모리 사용률",
          "type": "timeseries",
          "gridPos": {"h":8,"w":12,"x":12,"y":12},
          "targets": [{"expr": "(1 - (node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)) * 100", "legendFormat": "{{instance}}"}],
          "fieldConfig": {"defaults": {"unit":"percent","max":100}}
        },
        {
          "title": "네임스페이스별 Pod 수",
          "type": "bargauge",
          "gridPos": {"h":4,"w":24,"x":0,"y":20},
          "targets": [{"expr": "count by (namespace) (kube_pod_info{namespace=~\"sample-app|cicd-builds|harbor|tekton-pipelines|argocd|monitoring\"})", "legendFormat": "{{namespace}}"}]
        }
      ],
      "time": {"from":"now-1h","to":"now"},
      "refresh": "30s",
      "schemaVersion": 39
    }
DASHBOARD_EOF
log_ok "CI/CD 대시보드 ConfigMap 생성"

#------------------------------------------------------------
# 4. Grafana 준비 대기
#------------------------------------------------------------
log_step "4. Grafana 준비 확인"

kubectl -n monitoring rollout status deployment/prometheus-grafana --timeout=300s 2>/dev/null && \
  log_ok "Grafana Ready" || log_warn "Grafana rollout 확인 필요"

if curl -sf "http://localhost:30092/api/health" > /dev/null 2>&1; then
  log_ok "Grafana API 응답 (http://localhost:30092)"
else
  log_warn "Grafana NodePort 미응답 - port-forward 사용:"
  echo "  kubectl -n monitoring port-forward svc/prometheus-grafana 3000:80 &"
fi

#------------------------------------------------------------
# 5. 데모 시나리오 출력
#------------------------------------------------------------
log_step "5. End-to-End 데모 시나리오"

echo ""
echo "================================================================"
echo " 데모 1: 전체 CI/CD 파이프라인 (소스 → 빌드 → 서명 → 배포)"
echo "================================================================"
echo "  1) sample-app 수정 후 git push"
echo "  2) Tekton: git-clone → build → sign → scan → verify → gitops-update"
echo "  3) Argo CD 자동 배포"
echo "  4) Grafana 대시보드에서 빌드 메트릭 확인"
echo ""
echo "================================================================"
echo " 데모 2: 드리프트 감지 및 자동 복구"
echo "================================================================"
echo "  kubectl -n sample-app scale deploy sample-app --replicas=5"
echo "  → Argo CD selfHeal로 replicas=2 자동 복구"
echo ""
echo "================================================================"
echo " 데모 3: Harbor 보안 정책 (Critical 취약점 차단)"
echo "================================================================"
echo "  Critical 취약점 이미지 pull 시도 → PROJECTPOLICYVIOLATION 차단"
echo ""
echo "================================================================"
echo " 데모 4: Trivy 공급망 침해 대응"
echo "================================================================"
echo "  kubectl -n harbor exec harbor-trivy-0 -- trivy --version"
echo "  → v0.69.3 (침해된 v0.69.4~6이 아닌 안전 버전)"
echo ""

#------------------------------------------------------------
# 6. 접속 정보 총정리
#------------------------------------------------------------
log_step "6. 전체 플랫폼 접속 정보"

ARGOCD_PW=$(kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' 2>/dev/null | base64 -d)

echo ""
echo "  Harbor:           http://localhost:30080    admin / Harbor12345"
echo "  Tekton Dashboard: http://localhost:30097"
echo "  Argo CD:          http://localhost:30090    admin / ${ARGOCD_PW:-<확인 필요>}"
echo "  Grafana:          http://localhost:30092    admin / admin123"
echo "  Sample App:       kubectl -n sample-app port-forward svc/sample-app 8888:80 &"
echo ""

#------------------------------------------------------------
# 7. 최종 검증
#------------------------------------------------------------
log_step "7. 최종 검증"

echo ""
PASS=0; FAIL=0

run_check() {
  local name="$1"; local cmd="$2"
  if eval "$cmd" &>/dev/null; then
    echo -e "  ${GREEN}✓${NC} $name"; PASS=$((PASS+1))
  else
    echo -e "  ${RED}✗${NC} $name"; FAIL=$((FAIL+1))
  fi
}

echo "[인프라]"
run_check "kind 클러스터 3노드" '[ "$(kubectl get nodes --no-headers | grep -c Ready)" = "3" ]'

echo "[CI]"
run_check "Tekton Pipelines" 'kubectl -n tekton-pipelines get pod -l app=tekton-pipelines-controller -o jsonpath="{.items[0].status.phase}" | grep -q Running'
run_check "Tekton Dashboard" 'kubectl -n tekton-pipelines get pod -l app=tekton-dashboard -o jsonpath="{.items[0].status.phase}" | grep -q Running'
run_check "build-and-scan Pipeline" 'kubectl -n cicd-builds get pipeline build-and-scan'
run_check "secure-build-deploy Pipeline" 'kubectl -n cicd-builds get pipeline secure-build-deploy'

echo "[CD]"
run_check "Argo CD Server" 'kubectl -n argocd get pod -l app.kubernetes.io/name=argocd-server -o jsonpath="{.items[0].status.phase}" | grep -q Running'
run_check "sample-app Synced" 'kubectl -n argocd get application sample-app -o jsonpath="{.status.sync.status}" | grep -q Synced'
run_check "selfHeal 활성화" 'kubectl -n argocd get application sample-app -o jsonpath="{.spec.syncPolicy.automated.selfHeal}" | grep -q true'

echo "[레지스트리]"
run_check "Harbor Core" 'kubectl -n harbor get pod -l component=core -o jsonpath="{.items[0].status.phase}" | grep -q Running'
run_check "Trivy v0.69.3" 'kubectl -n harbor exec harbor-trivy-0 -- trivy --version 2>/dev/null | grep -q "0.69.3"'

echo "[보안]"
run_check "Cosign 키" '[ -f "${SCRIPT_DIR}/cosign-keys/cosign.key" ]'
run_check "cosign-sign Task" 'kubectl -n cicd-builds get task cosign-sign'
run_check "cosign-verify Task" 'kubectl -n cicd-builds get task cosign-verify'
run_check "Tekton RBAC" 'kubectl -n cicd-builds get role tekton-build-role'
run_check "Argo CD AppProject" 'kubectl -n argocd get appproject production'

echo "[모니터링]"
run_check "Prometheus" 'kubectl -n monitoring get pod -l app.kubernetes.io/name=prometheus -o jsonpath="{.items[0].status.phase}" | grep -q Running'
run_check "Grafana" 'kubectl -n monitoring get pod -l app.kubernetes.io/name=grafana -o jsonpath="{.items[0].status.phase}" | grep -q Running'

echo "[애플리케이션]"
run_check "sample-app (2 replicas)" '[ "$(kubectl -n sample-app get deploy sample-app -o jsonpath="{.status.readyReplicas}" 2>/dev/null)" = "2" ]'

echo ""
echo "=============================="
echo -e " 결과: ${GREEN}PASS=${PASS}${NC}  ${RED}FAIL=${FAIL}${NC}"
echo "=============================="

echo ""
echo "============================================================"
echo -e "${GREEN} Kubernetes 네이티브 CI/CD 플랫폼 구축 완료!${NC}"
echo "============================================================"
echo ""
echo " CNCF 기술 스택:"
echo "   Tekton (CI) + Argo CD (GitOps CD) + Harbor (Registry)"
echo "   + Cosign (서명) + Trivy (스캔) + Prometheus/Grafana (모니터링)"
echo ""
echo " 보안: 이미지 서명·검증, Critical 차단, 최소 권한 RBAC,"
echo "       드리프트 자동 교정, Trivy 공급망 침해 대응"
echo "============================================================"
