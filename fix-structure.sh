#!/bin/bash
set -euo pipefail

#============================================================
# 디렉토리 구조 정리 + 누락 파일 생성
#============================================================

cd ~/k8s-cicd-platform

# Zone.Identifier 파일 정리
find . -name "*:Zone.Identifier" -delete
echo "Zone.Identifier 파일 정리 완료"

# 디렉토리 생성
mkdir -p tekton sample-app

# 기존 tekton 파일 이동 (이미 있으면)
[ -f ./02-task-kaniko-build.yaml ] && mv ./02-task-kaniko-build.yaml tekton/
[ -f ./04-pipeline.yaml ] && mv ./04-pipeline.yaml tekton/

echo "디렉토리 구조 정리 완료"

#------------------------------------------------------------
# sample-app 파일 생성
#------------------------------------------------------------

cat > sample-app/main.go << 'EOF'
package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
	"time"
)

func main() {
	version := os.Getenv("APP_VERSION")
	if version == "" {
		version = "dev"
	}

	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "Hello from CI/CD Platform!\nVersion: %s\nTime: %s\n", version, time.Now().Format(time.RFC3339))
	})

	http.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"status":"healthy","version":"%s"}`, version)
	})

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}

	log.Printf("Starting server v%s on :%s", version, port)
	log.Fatal(http.ListenAndServe(":"+port, nil))
}
EOF
echo "sample-app/main.go 생성"

cat > sample-app/go.mod << 'EOF'
module github.com/leesean2/sample-app

go 1.22
EOF
echo "sample-app/go.mod 생성"

cat > sample-app/Dockerfile << 'EOF'
FROM golang:1.22-alpine AS builder
WORKDIR /app
COPY go.mod ./
COPY main.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -o server .

FROM alpine:3.19
RUN apk --no-cache add ca-certificates
WORKDIR /app
COPY --from=builder /app/server .
EXPOSE 8080
USER 65534:65534
ENTRYPOINT ["./server"]
EOF
echo "sample-app/Dockerfile 생성"

cat > sample-app/k8s-manifest.yaml << 'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: sample-app
  namespace: default
  labels:
    app: sample-app
spec:
  replicas: 2
  selector:
    matchLabels:
      app: sample-app
  template:
    metadata:
      labels:
        app: sample-app
    spec:
      containers:
        - name: sample-app
          image: harbor.localhost:30080/cicd/sample-app:latest
          ports:
            - containerPort: 8080
          env:
            - name: APP_VERSION
              value: "1.0.0"
          resources:
            requests:
              memory: "32Mi"
              cpu: "10m"
            limits:
              memory: "64Mi"
              cpu: "100m"
          livenessProbe:
            httpGet:
              path: /health
              port: 8080
            initialDelaySeconds: 5
            periodSeconds: 10
---
apiVersion: v1
kind: Service
metadata:
  name: sample-app
  namespace: default
spec:
  selector:
    app: sample-app
  ports:
    - port: 80
      targetPort: 8080
  type: ClusterIP
EOF
echo "sample-app/k8s-manifest.yaml 생성"

#------------------------------------------------------------
# 누락된 tekton 파일 생성
#------------------------------------------------------------

cat > tekton/00-setup.yaml << 'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: cicd-builds
  labels:
    pod-security.kubernetes.io/enforce: baseline
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: tekton-build-sa
  namespace: cicd-builds
---
apiVersion: v1
kind: Secret
metadata:
  name: harbor-registry-creds
  namespace: cicd-builds
  annotations:
    tekton.dev/docker-0: http://harbor.harbor.svc.cluster.local
type: kubernetes.io/basic-auth
stringData:
  username: admin
  password: Harbor12345
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: tekton-build-sa
  namespace: cicd-builds
secrets:
  - name: harbor-registry-creds
EOF
echo "tekton/00-setup.yaml 생성"

cat > tekton/01-task-git-clone.yaml << 'EOF'
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: git-clone
  namespace: cicd-builds
spec:
  params:
    - name: repo-url
      type: string
      description: Git 저장소 URL
    - name: revision
      type: string
      description: 브랜치 또는 커밋
      default: main
  workspaces:
    - name: source
      description: 소스 코드가 클론될 workspace
  steps:
    - name: clone
      image: alpine/git:2.43.0
      script: |
        #!/bin/sh
        set -ex
        echo "Cloning $(params.repo-url) @ $(params.revision)"
        git clone --depth 1 --branch "$(params.revision)" \
          "$(params.repo-url)" $(workspaces.source.path)/src
        echo "Clone complete:"
        ls -la $(workspaces.source.path)/src
EOF
echo "tekton/01-task-git-clone.yaml 생성"

cat > tekton/03-task-trivy-scan.yaml << 'EOF'
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: trivy-scan-check
  namespace: cicd-builds
spec:
  params:
    - name: project
      type: string
      default: cicd
    - name: repository
      type: string
      default: sample-app
    - name: tag
      type: string
      default: latest
    - name: harbor-url
      type: string
      default: "http://harbor.harbor.svc.cluster.local"
    - name: fail-on-critical
      type: string
      default: "true"
  steps:
    - name: wait-for-scan
      image: curlimages/curl:8.5.0
      script: |
        #!/bin/sh
        set -e
        HARBOR_URL="$(params.harbor-url)"
        PROJECT="$(params.project)"
        REPO="$(params.repository)"
        TAG="$(params.tag)"

        echo "Waiting for Harbor Trivy scan to complete..."
        echo "Image: ${PROJECT}/${REPO}:${TAG}"

        for i in $(seq 1 30); do
          SCAN_STATUS=$(curl -sf -u admin:Harbor12345 \
            "${HARBOR_URL}/api/v2.0/projects/${PROJECT}/repositories/${REPO}/artifacts/${TAG}?with_scan_overview=true" \
            2>/dev/null | grep -o '"scan_status":"[^"]*"' | head -1 | cut -d'"' -f4)

          if [ "$SCAN_STATUS" = "Success" ]; then
            echo "Scan completed!"
            break
          fi

          echo "  Scan status: ${SCAN_STATUS:-pending} (attempt $i/30)"
          sleep 10
        done

        echo ""
        echo "=============================="
        echo " Vulnerability Scan Results"
        echo "=============================="

        RESULT=$(curl -sf -u admin:Harbor12345 \
          "${HARBOR_URL}/api/v2.0/projects/${PROJECT}/repositories/${REPO}/artifacts/${TAG}?with_scan_overview=true")

        echo "$RESULT" | grep -o '"summary":{[^}]*}' || echo "No summary available"

        if [ "$(params.fail-on-critical)" = "true" ]; then
          CRITICAL=$(echo "$RESULT" | grep -o '"Critical":[0-9]*' | cut -d: -f2)
          if [ -n "$CRITICAL" ] && [ "$CRITICAL" -gt 0 ]; then
            echo ""
            echo "FAILED: Found $CRITICAL CRITICAL vulnerabilities!"
            exit 1
          fi
        fi

        echo ""
        echo "Scan passed!"
EOF
echo "tekton/03-task-trivy-scan.yaml 생성"

cat > tekton/05-pipelinerun-manual.yaml << 'EOF'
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
      value: "https://github.com/leesean2/sample-app.git"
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
  serviceAccountName: tekton-build-sa
  timeout: 30m
EOF
echo "tekton/05-pipelinerun-manual.yaml 생성"

#------------------------------------------------------------
# setup-phase2.sh 경로 수정
#------------------------------------------------------------

# SCRIPT_DIR 기반 경로를 절대경로 ~/k8s-cicd-platform 기반으로 수정
sed -i 's|${SCRIPT_DIR}/tekton/|${SCRIPT_DIR}/tekton/|g' setup-phase2.sh
sed -i 's|${SCRIPT_DIR}/sample-app/|${SCRIPT_DIR}/sample-app/|g' setup-phase2.sh

echo ""
echo "=============================="
echo " 최종 디렉토리 구조"
echo "=============================="
find . -type f | sort | grep -v Zone.Identifier
echo ""
echo "완료! 이제 ./setup-phase2.sh 를 다시 실행하세요."
