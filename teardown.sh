#!/bin/bash
set -euo pipefail

#============================================================
# Phase 1 정리 스크립트
# 클러스터 전체 삭제 (처음부터 다시 시작할 때 사용)
#============================================================

echo "cicd-platform 클러스터를 삭제합니다."
echo "계속하시겠습니까? (y/N)"
read -r answer

if [[ "$answer" =~ ^[Yy]$ ]]; then
  kind delete cluster --name cicd-platform
  echo "클러스터 삭제 완료"
else
  echo "취소됨"
fi
