# Kubernetes Native CI/CD Pipeline Platform

CNCF 오픈소스 기술 스택 기반의 Kubernetes 네이티브 CI/CD 파이프라인 플랫폼

## 아키텍처

```
┌─────────────────────────────────────────────────────────────────────────┐
│                    Kubernetes Native CI/CD Platform                     │
│                                                                         │
│  Developer                                                              │
│    │ git push                                                           │
│    ▼                                                                    │
│  ┌──────────────────── Tekton Pipeline ──────────────────────────┐      │
│  │                                                                │      │
│  │  git-clone → kaniko-build → cosign-sign → trivy-scan          │      │
│  │                                → cosign-verify → update-gitops │      │
│  │                                                                │      │
│  └────────────────────────┬───────────────────────────────────────┘      │
│                           │                                              │
│                    Harbor │ (이미지 저장 + Trivy 스캔 + 서명)            │
│                           │                                              │
│                    GitOps │ repo 업데이트                                │
│                           ▼                                              │
│  ┌─────────── Argo CD (GitOps) ───────────┐                             │
│  │  자동 동기화 │ 드리프트 교정 │ RBAC      │                             │
│  └──────────────┬─────────────────────────┘                             │
│                  ▼                                                       │
│  ┌─────────── Application ────────────────┐                             │
│  │  sample-app (2 replicas)               │                             │
│  └────────────────────────────────────────┘                             │
│                                                                         │
│  ┌─────────── Monitoring ─────────────────┐                             │
│  │  Prometheus + Grafana 대시보드          │                             │
│  └────────────────────────────────────────┘                             │
└─────────────────────────────────────────────────────────────────────────┘
```

## CNCF 기술 스택

| 기술 | CNCF 단계 | 역할 |
|------|-----------|------|
| **Tekton** | CD Foundation | CI 파이프라인 — 빌드/테스트/서명을 각 단계별 독립 Pod로 실행 |
| **Argo CD** | Graduated | GitOps CD — Git 매니페스트와 클러스터 상태 자동 동기화, 드리프트 교정 |
| **Harbor** | Graduated | 컨테이너 레지스트리 — Trivy 취약점 스캔, 이미지 서명 검증, Critical 차단 |
| **Sigstore (Cosign)** | - | 이미지 서명/검증 — 빌드 직후 서명, 배포 전 검증으로 공급망 무결성 보장 |
| **Prometheus** | Graduated | 메트릭 수집 — 파이프라인 실행 횟수, 소요 시간, 클러스터 리소스 |
| **Grafana** | - | CI/CD 대시보드 — 빌드 성공률, 단계별 소요 시간, 노드 리소스 시각화 |

## 유사 서비스 대비 차별점

| 항목 | GitHub Actions | GitLab CI/CD | 본 프로젝트 |
|------|---------------|-------------|------------|
| 빌드 환경 | 호스팅/클라우드 | 호스팅/클라우드 | K8s 클러스터 내부 |
| 실행 비용 | 분당 과금 | 분당 과금 | 기존 클러스터 리소스 활용 |
| 배포 방식 | 스크립트 기반 | 스크립트 기반 | GitOps (선언적) |
| 이미지 레지스트리 | 외부 | 내장 (제한적) | Harbor (완전 기능) |
| 이미지 서명 | 별도 구성 | 별도 구성 | Cosign 파이프라인 내장 |
| 드리프트 교정 | 없음 | 없음 | Argo CD selfHeal 자동 교정 |
| 감사/컴플라이언스 | 제한적 | 제한적 | Argo CD 감사 로그 + Harbor 서명 |

## 사전 요건

- Docker Desktop (WSL2 통합 활성화)
- [kind](https://kind.sigs.k8s.io/) v0.25+
- [kubectl](https://kubernetes.io/docs/tasks/tools/) v1.28+
- [Helm](https://helm.sh/) v3.14+
- [Cosign](https://docs.sigstore.dev/cosign/system_config/installation/) v2.x (Phase 4에서 자동 설치)

## 빠른 시작

```bash
git clone https://github.com/leesean2/k8s-cicd-platform.git
cd k8s-cicd-platform

# Phase 1: 인프라 구축 (kind + Harbor + Tekton + Argo CD)
chmod +x setup-phase1.sh
./setup-phase1.sh

# Phase 2: 빌드 파이프라인 (Tekton + Kaniko → Harbor)
./setup-phase2.sh

# Phase 3: GitOps 배포 (Argo CD + 드리프트 교정)
./setup-phase3.sh

# Phase 4: 보안 강화 (Cosign + RBAC + Harbor 정책)
./setup-phase4.sh

# Phase 5: 모니터링 (Prometheus + Grafana 대시보드)
./setup-phase5.sh
```

## 프로젝트 구조

```
k8s-cicd-platform/
│
├── setup-phase1.sh              # Phase 1: 인프라 구축
├── setup-phase2.sh              # Phase 2: 빌드 파이프라인
├── setup-phase3.sh              # Phase 3: GitOps 배포
├── setup-phase4.sh              # Phase 4: 보안 강화
├── setup-phase5.sh              # Phase 5: 모니터링
├── verify.sh                    # Phase 1 검증 스크립트
├── teardown.sh                  # 클러스터 삭제
│
├── kind-config.yaml             # kind 클러스터 설정 (3노드)
├── harbor-values.yaml           # Harbor Helm values
├── argocd-values.yaml           # Argo CD Helm values
│
├── tekton/                      # Tekton 리소스
│   ├── 00-setup.yaml            #   빌드 네임스페이스 + RBAC
│   ├── 01-task-git-clone.yaml   #   git-clone Task
│   ├── 02-task-kaniko-build.yaml#   Kaniko 빌드 Task
│   ├── 03-task-trivy-scan.yaml  #   Trivy 스캔 확인 Task
│   ├── 05-pipelinerun-manual.yaml#  수동 PipelineRun
│   └── 06-task-update-gitops.yaml#  GitOps repo 업데이트 Task
│
├── 04-pipeline.yaml             # build-and-scan Pipeline (Phase 2)
├── 07-pipeline-full.yaml        # build-scan-deploy Pipeline (Phase 3)
├── application.yaml             # Argo CD Application (Phase 3)
│
├── sample-app/                  # 샘플 Go 웹 애플리케이션
│   ├── main.go
│   ├── go.mod
│   ├── Dockerfile
│   └── k8s-manifest.yaml
│
├── gitops-repo/                 # GitOps 배포 매니페스트 (별도 repo로도 push)
│   ├── kustomization.yaml
│   ├── namespace.yaml
│   ├── deployment.yaml
│   └── service.yaml
│
├── cosign-keys/                 # Cosign 서명 키 (Phase 4에서 생성, gitignore 대상)
│   ├── cosign.key
│   └── cosign.pub
│
└── README.md
```

## Phase별 상세 설명

### Phase 1: 인프라 기반 구축

kind로 3노드 클러스터(control-plane 1 + worker 2)를 생성하고 핵심 CNCF 도구를 설치합니다.

- **Harbor**: 이미지 레지스트리 + Trivy 스캐너 (NodePort 30080)
- **Tekton**: Pipelines + Triggers + Dashboard (NodePort 30097)
- **Argo CD**: GitOps CD 엔진 (NodePort 30090)

```bash
./setup-phase1.sh
./verify.sh          # 전체 컴포넌트 상태 검증
```

### Phase 2: Tekton 빌드 파이프라인

소스 코드에서 컨테이너 이미지까지의 CI 흐름을 구축합니다.

```
git-clone → kaniko-build → trivy-scan-check
                ↓
          Harbor push + 자동 취약점 스캔
```

- **Kaniko**: Docker 데몬 없이 Pod 내에서 이미지 빌드 (kind 환경에 최적)
- **Trivy**: Harbor 내장 스캐너가 push 시 자동 스캔, Task에서 결과 조회

### Phase 3: Argo CD GitOps 배포

빌드 완료 후 자동으로 배포까지 연결되는 GitOps 파이프라인을 구축합니다.

- **GitOps 패턴**: 앱 소스 repo와 배포 매니페스트 repo 분리
- **자동 동기화**: Tekton이 GitOps repo 업데이트 → Argo CD가 자동 감지 및 배포
- **드리프트 교정**: `selfHeal: true`로 클러스터 직접 변경 시 자동 복구

### Phase 4: 보안 및 컴플라이언스 강화

파이프라인에 보안 계층을 추가합니다.

```
git-clone → kaniko-build → cosign-sign → trivy-scan → cosign-verify → update-gitops
                              ↓              ↓             ↓
                          서명 첨부     취약점 확인    서명 재검증
                                      (CRITICAL→실패)  (변조 감지→실패)
```

- **Cosign 이미지 서명**: 빌드 직후 서명 첨부, 배포 전 서명 재검증
- **Harbor 보안 정책**: Critical 취약점 이미지 pull 차단
- **최소 권한 RBAC**: Tekton SA 권한 제한, Argo CD 프로젝트별 권한 분리
- **Trivy v0.69.3 고정**: 2026년 3월 Trivy 공급망 침해(v0.69.4~6) 대응

### Phase 5: 통합 데모 및 대시보드

Prometheus + Grafana로 파이프라인 메트릭을 시각화하고 데모 시나리오를 준비합니다.

- **CI/CD 대시보드**: PipelineRun 성공률, 단계별 소요 시간, 노드 리소스
- **ServiceMonitor**: Tekton 컨트롤러 메트릭 자동 수집

## 데모 시나리오

### 1. 전체 CI/CD 파이프라인

소스 코드 변경부터 프로덕션 배포까지 자동화된 전체 흐름을 시연합니다.

```bash
# 소스 수정 후 push
cd sample-app
sed -i 's/Hello from CI\/CD Platform!/Hello v2 - Secured!/' main.go
git add . && git commit -m "v2.0.0" && git push

# 보안 파이프라인 실행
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
    - name: image-tag
      value: "v2.0.0"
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

# 모니터링
kubectl -n cicd-builds get pipelineruns -w
```

### 2. 드리프트 감지 및 자동 복구

```bash
# 현재 상태 확인
kubectl -n sample-app get deploy sample-app

# 운영자가 실수로 직접 변경
kubectl -n sample-app scale deploy sample-app --replicas=5

# Argo CD selfHeal 자동 복구 관찰
kubectl -n sample-app get deploy sample-app -w
# → replicas가 2로 자동 복구
```

### 3. Harbor 보안 정책 (Critical 취약점 차단)

```bash
# Critical 취약점이 있는 이미지 pull 시도 → 차단됨
cosign sign --key cosign-keys/cosign.key \
  --allow-insecure-registry --allow-http-registry --yes \
  localhost:30080/cicd/sample-app:v1.0.0
# → PROJECTPOLICYVIOLATION 에러 (정책 정상 동작)
```

### 4. Trivy 공급망 침해 대응

```bash
# 안전한 Trivy 버전 확인
kubectl -n harbor exec harbor-trivy-0 -- trivy --version
# → v0.69.3 (침해된 v0.69.4~6이 아닌 안전 버전)
```

## 접속 정보

| 서비스 | URL | 계정 |
|--------|-----|------|
| Harbor | http://localhost:30080 | admin / Harbor12345 |
| Tekton Dashboard | http://localhost:30097 | - |
| Argo CD | http://localhost:30090 | admin / `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' \| base64 -d` |
| Grafana | http://localhost:30092 (또는 port-forward 3000) | admin / admin123 |

NodePort가 동작하지 않을 경우:

```bash
kubectl -n harbor port-forward svc/harbor 8080:80 &
kubectl -n tekton-pipelines port-forward svc/tekton-dashboard 9097:9097 &
kubectl -n argocd port-forward svc/argocd-server 8443:80 &
kubectl -n monitoring port-forward svc/prometheus-grafana 3000:80 &
```

## Trivy 공급망 침해 대응 (2026.03)

2026년 3월, Trivy v0.69.4~6이 공급망 공격으로 침해되어 CI/CD 파이프라인 시크릿을 탈취하는 악성 코드가 삽입되었습니다. 본 프로젝트는 다음과 같이 대응합니다:

- **Harbor 내장 Trivy**: `goharbor/trivy-adapter-photon:v2.14.3` (별도 빌드 경로, 직접 영향 없음)
- **Trivy 바이너리**: v0.69.3 (침해 이전 마지막 안전 버전)
- **이미지 태그 고정**: `harbor-values.yaml`에 Trivy 어댑터 이미지 태그를 명시적으로 고정
- **교훈**: `latest` 태그 사용 금지, 이미지 다이제스트(SHA256) 기반 pinning 권장

## 정리

```bash
# 클러스터 전체 삭제
./teardown.sh
```

## 라이선스

MIT License
