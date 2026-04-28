#!/usr/bin/env bash
# E2E verification script for Lambda Docker Image Runtime (Phase 1 + Phase 2)
#
# Builds ministack from local source (ministack:dev), starts it via
# docker-compose.dev.yml, then runs the smoke tests.
#
# Usage:
#   ./test_docker_runtime.sh            # build, start, test, stop
#   ./test_docker_runtime.sh --skip-unit  # skip pytest
#   ./test_docker_runtime.sh --keep       # leave ministack running after pass

set -euo pipefail

ENDPOINT="${MINISTACK_ENDPOINT:-http://localhost:4566}"
AWS="aws --endpoint-url=$ENDPOINT"
export AWS_ACCESS_KEY_ID=test
export AWS_SECRET_ACCESS_KEY=test
export AWS_DEFAULT_REGION=us-east-1

COMPOSE="docker compose -f docker-compose.yml -f docker-compose.dev.yml"
SKIP_UNIT=0
KEEP=0
for arg in "$@"; do
  case $arg in
    --skip-unit) SKIP_UNIT=1 ;;
    --keep)      KEEP=1 ;;
  esac
done

ROLE="arn:aws:iam::000000000000:role/test"
PASS=0
FAIL=0

_pass()    { echo "  PASS: $1"; PASS=$((PASS+1)); }
_fail()    { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
_section() { echo; echo "=== $1 ==="; }

# Clean up Lambda containers spawned by ministack on exit
_cleanup_lambda_containers() {
  local ids
  ids=$(docker ps -q --filter "label=ministack=lambda" 2>/dev/null)
  if [ -n "$ids" ]; then
    echo "Cleaning up Lambda containers..."
    docker rm -f $ids >/dev/null 2>&1 || true
  fi
}
trap _cleanup_lambda_containers EXIT

# ── Build local dev image ──────────────────────────────────────────────────────

_section "Build ministack:dev"
echo "Building from local source..."
docker build -t ministack:dev . -q
echo "  Built ministack:dev"

# ── Start ministack ────────────────────────────────────────────────────────────

_section "Start ministack-dev"

# Stop any existing dev instance cleanly
$COMPOSE down --remove-orphans 2>/dev/null || true

$COMPOSE up -d --no-build   # image already built above
echo "Waiting for ministack-dev at $ENDPOINT..."
for i in $(seq 1 30); do
  if curl -sf "$ENDPOINT/_ministack/health" >/dev/null 2>&1; then
    echo "  Ready after ${i}s."
    break
  fi
  [ "$i" -eq 30 ] && { echo "ERROR: did not start within 30s" >&2; exit 1; }
  sleep 1
done

# ── Helpers ────────────────────────────────────────────────────────────────────

# Build a docker image from inline dockerfile + handler. Usage:
#   build_image TAG DOCKERFILE HANDLER_CODE
build_image() {
  local tag="$1" dockerfile="$2" handler="$3"
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '%s' "$dockerfile" > "$tmpdir/Dockerfile"
  printf '%s' "$handler"   > "$tmpdir/index.py"
  docker build -q -t "$tag" "$tmpdir" >/dev/null
  rm -rf "$tmpdir"
}

# Invoke a Lambda and print the response payload to stdout.
invoke_and_get() {
  local func="$1" payload="$2" outfile
  outfile=$(mktemp /tmp/lambda-out-XXXXXX.json)
  $AWS lambda invoke \
    --function-name "$func" \
    --payload "$payload" \
    --cli-binary-format raw-in-base64-out \
    "$outfile" >/dev/null
  cat "$outfile"
  rm -f "$outfile"
}

delete_func()  { $AWS lambda delete-function --function-name "$1" 2>/dev/null || true; }
delete_image() { docker rmi -f "$1" 2>/dev/null || true; }

# ── Unit tests (pytest) ────────────────────────────────────────────────────────

if [ "$SKIP_UNIT" = "0" ]; then
  _section "Pytest — serial docker image tests"
  if pip show pytest >/dev/null 2>&1; then
    if pytest tests/test_lambda.py -v -m "serial" -k "docker_image" --tb=short 2>&1; then
      _pass "pytest docker_image tests"
    else
      _fail "pytest docker_image tests"
    fi
  else
    echo "  SKIP: pytest not installed (run: pip install -e '.[dev]')"
  fi
fi

# ── Phase 1: AWS base image ────────────────────────────────────────────────────

_section "Phase 1 — AWS base image (RIC + RIE, entrypoint respects AWS_LAMBDA_RUNTIME_API)"

AWS_TAG="ministack-e2e-aws-base-$$"
AWS_FN="e2e-aws-base-$$"

build_image "$AWS_TAG" \
'FROM public.ecr.aws/lambda/python:3.12
COPY index.py ${LAMBDA_TASK_ROOT}/index.py
CMD ["index.handler"]' \
'def handler(event, context):
    return {"runtime": "aws-base", "echo": event.get("ping")}'

$AWS lambda create-function \
  --function-name "$AWS_FN" --package-type Image \
  --code "ImageUri=$AWS_TAG" --role "$ROLE" --timeout 30 >/dev/null
sleep 2

OUT=$(invoke_and_get "$AWS_FN" '{"ping":"pong"}')
if echo "$OUT" | python3 -c "
import sys,json; d=json.load(sys.stdin)
assert d.get('runtime')=='aws-base' and d.get('echo')=='pong', repr(d)
" 2>/dev/null; then
  _pass "AWS base image — payload correct"
else
  _fail "AWS base image — got: $OUT"
fi

delete_func "$AWS_FN"; delete_image "$AWS_TAG"

# ── Phase 1: Python slim RIC-only ─────────────────────────────────────────────

_section "Phase 1 — Python slim RIC-only (no RIE, proves Runtime API path)"

PY_TAG="ministack-e2e-pyslim-$$"
PY_FN="e2e-pyslim-$$"

build_image "$PY_TAG" \
'FROM python:3.12-slim
RUN pip install --quiet awslambdaric
WORKDIR /var/task
COPY index.py /var/task/index.py
CMD ["python3", "-m", "awslambdaric", "index.handler"]' \
'def handler(event, context):
    return {"runtime": "python-slim-ric", "echo": event.get("ping")}'

$AWS lambda create-function \
  --function-name "$PY_FN" --package-type Image \
  --code "ImageUri=$PY_TAG" --role "$ROLE" --timeout 30 >/dev/null
sleep 2

OUT=$(invoke_and_get "$PY_FN" '{"ping":"hello"}')
if echo "$OUT" | python3 -c "
import sys,json; d=json.load(sys.stdin)
assert d.get('runtime')=='python-slim-ric' and d.get('echo')=='hello', repr(d)
" 2>/dev/null; then
  _pass "Python slim RIC-only — payload correct"
else
  _fail "Python slim RIC-only — got: $OUT"
fi

delete_func "$PY_FN"; delete_image "$PY_TAG"

# ── Phase 1: Debian RIC-only ───────────────────────────────────────────────────

_section "Phase 1 — Debian RIC-only (no RIE, proves Runtime API path)"

DEB_TAG="ministack-e2e-debian-$$"
DEB_FN="e2e-debian-$$"

build_image "$DEB_TAG" \
'FROM debian:bookworm-slim
RUN apt-get update -qq && apt-get install -y -qq python3 python3-pip
RUN pip3 install --quiet --break-system-packages awslambdaric
WORKDIR /var/task
COPY index.py /var/task/index.py
CMD ["python3", "-m", "awslambdaric", "index.handler"]' \
'def handler(event, context):
    return {"runtime": "debian-ric", "echo": event.get("ping")}'

$AWS lambda create-function \
  --function-name "$DEB_FN" --package-type Image \
  --code "ImageUri=$DEB_TAG" --role "$ROLE" --timeout 60 >/dev/null
sleep 2

OUT=$(invoke_and_get "$DEB_FN" '{"ping":"hello"}')
if echo "$OUT" | python3 -c "
import sys,json; d=json.load(sys.stdin)
assert d.get('runtime')=='debian-ric' and d.get('echo')=='hello', repr(d)
" 2>/dev/null; then
  _pass "Debian RIC-only — payload correct"
else
  _fail "Debian RIC-only — got: $OUT"
fi

delete_func "$DEB_FN"; delete_image "$DEB_TAG"

# ── Phase 2: Warm start ────────────────────────────────────────────────────────

_section "Phase 2 — Warm start (global counter must increment across invocations)"

WARM_TAG="ministack-e2e-warm-$$"
WARM_FN="e2e-warm-$$"

build_image "$WARM_TAG" \
'FROM python:3.12-slim
RUN pip install --quiet awslambdaric
WORKDIR /var/task
COPY index.py /var/task/index.py
CMD ["python3", "-m", "awslambdaric", "index.handler"]' \
'_count = 0
def handler(event, context):
    global _count
    _count += 1
    return {"count": _count}'

$AWS lambda create-function \
  --function-name "$WARM_FN" --package-type Image \
  --code "ImageUri=$WARM_TAG" --role "$ROLE" --timeout 30 >/dev/null
sleep 2

R1=$(invoke_and_get "$WARM_FN" '{}')
R2=$(invoke_and_get "$WARM_FN" '{}')
R3=$(invoke_and_get "$WARM_FN" '{}')

C1=$(echo "$R1" | python3 -c "import sys,json; print(json.load(sys.stdin).get('count','?'))")
C2=$(echo "$R2" | python3 -c "import sys,json; print(json.load(sys.stdin).get('count','?'))")
C3=$(echo "$R3" | python3 -c "import sys,json; print(json.load(sys.stdin).get('count','?'))")
echo "  Counts: $C1, $C2, $C3  (expected: 1, 2, 3)"

if [ "$C1" = "1" ] && [ "$C2" = "2" ] && [ "$C3" = "3" ]; then
  _pass "Warm start — globals persisted across 3 invocations"
else
  _fail "Warm start — expected 1,2,3 got $C1,$C2,$C3"
fi

delete_func "$WARM_FN"; delete_image "$WARM_TAG"

# ── Phase 2: Concurrent invocations ───────────────────────────────────────────

_section "Phase 2 — Concurrent invocations (3 parallel calls must spawn 3 containers)"

CONC_TAG="ministack-e2e-concurrent-$$"
CONC_FN="e2e-concurrent-$$"

build_image "$CONC_TAG" \
'FROM python:3.12-slim
RUN pip install --quiet awslambdaric
WORKDIR /var/task
COPY index.py /var/task/index.py
CMD ["python3", "-m", "awslambdaric", "index.handler"]' \
'import time
def handler(event, context):
    time.sleep(5)
    return {"n": event.get("n")}'

$AWS lambda create-function \
  --function-name "$CONC_FN" --package-type Image \
  --code "ImageUri=$CONC_TAG" --role "$ROLE" --timeout 30 >/dev/null
sleep 2

OUT1=$(mktemp /tmp/conc1-XXXXXX.json)
OUT2=$(mktemp /tmp/conc2-XXXXXX.json)
OUT3=$(mktemp /tmp/conc3-XXXXXX.json)

$AWS lambda invoke --function-name "$CONC_FN" \
  --payload '{"n":1}' --cli-binary-format raw-in-base64-out "$OUT1" >/dev/null &
$AWS lambda invoke --function-name "$CONC_FN" \
  --payload '{"n":2}' --cli-binary-format raw-in-base64-out "$OUT2" >/dev/null &
$AWS lambda invoke --function-name "$CONC_FN" \
  --payload '{"n":3}' --cli-binary-format raw-in-base64-out "$OUT3" >/dev/null &

sleep 8
RUNNING=$(docker ps --filter "label=ministack=lambda" --filter "ancestor=$CONC_TAG" -q | wc -l)
echo "  Lambda containers running concurrently: $RUNNING"
wait

N1=$(python3 -c "import json; print(json.load(open('$OUT1')).get('n','?'))")
N2=$(python3 -c "import json; print(json.load(open('$OUT2')).get('n','?'))")
N3=$(python3 -c "import json; print(json.load(open('$OUT3')).get('n','?'))")
rm -f "$OUT1" "$OUT2" "$OUT3"

RESULTS_OK=0
for n in $N1 $N2 $N3; do
  [ "$n" = "1" ] || [ "$n" = "2" ] || [ "$n" = "3" ] && RESULTS_OK=$((RESULTS_OK+1))
done
echo "  Results: n=$N1 n=$N2 n=$N3"

if [ "$RUNNING" -ge 3 ] && [ "$RESULTS_OK" -eq 3 ]; then
  _pass "Concurrent — $RUNNING containers ran in parallel, all payloads correct"
elif [ "$RESULTS_OK" -eq 3 ]; then
  _fail "Concurrent — payloads correct but only $RUNNING containers (not truly concurrent?)"
else
  _fail "Concurrent — got n=$N1 n=$N2 n=$N3, $RUNNING containers running"
fi

delete_func "$CONC_FN"; delete_image "$CONC_TAG"

# ── Phase 3: SAM Deploy — Go Lambda with HTTP API ────────────────────────────

_section "Phase 3 — SAM deploy Go Lambda + API Gateway v2 HTTP API"

SAM_TAG="ministack-e2e-sam-go-$$"
SAM_FN="e2e-sam-go-$$"
SAM_STACK="e2e-sam-go-$$"
SAM_DIR=$(mktemp -d)

cat > "$SAM_DIR/main.go" << 'GOEOF'
package main

import (
	"context"
	"encoding/json"
	"github.com/aws/aws-lambda-go/events"
	"github.com/aws/aws-lambda-go/lambda"
)

func handler(ctx context.Context, req events.APIGatewayV2HTTPRequest) (events.APIGatewayV2HTTPResponse, error) {
	body, _ := json.Marshal(map[string]string{
		"message": "hello from go lambda",
	})
	return events.APIGatewayV2HTTPResponse{
		StatusCode: 200,
		Headers:    map[string]string{"Content-Type": "application/json"},
		Body:       string(body),
	}, nil
}

func main() {
	lambda.Start(handler)
}
GOEOF

cat > "$SAM_DIR/go.mod" << 'MODEOF'
module e2e-go-lambda

go 1.22

require github.com/aws/aws-lambda-go v1.47.0
MODEOF

cat > "$SAM_DIR/Dockerfile" << 'DKEOF'
FROM golang:1.22-alpine AS build
ENV GONOSUMCHECK=*
WORKDIR /app
COPY go.mod main.go ./
RUN go mod tidy && CGO_ENABLED=0 GOOS=linux go build -tags lambda.norpc -o /handler main.go

FROM public.ecr.aws/lambda/provided:al2023
COPY --from=build /handler /var/runtime/bootstrap
CMD ["bootstrap"]
DKEOF

echo "  Building Go Lambda image..."
if ! docker build -q -t "$SAM_TAG" "$SAM_DIR"; then
  _fail "SAM deploy Go Lambda — Docker build failed"
  rm -rf "$SAM_DIR"
else

# Write CloudFormation template
cat > "$SAM_DIR/template.yaml" << TPLEOF
AWSTemplateFormatVersion: '2010-09-09'
Description: Go Lambda with HTTP API - MiniStack E2E

Resources:
  GoFunction:
    Type: AWS::Lambda::Function
    Properties:
      FunctionName: ${SAM_FN}
      PackageType: Image
      Code:
        ImageUri: ${SAM_TAG}
      Role: arn:aws:iam::000000000000:role/test
      Timeout: 30

  HttpApi:
    Type: AWS::ApiGatewayV2::Api
    Properties:
      Name: go-lambda-e2e-api
      ProtocolType: HTTP

  HttpApiIntegration:
    Type: AWS::ApiGatewayV2::Integration
    Properties:
      ApiId: !Ref HttpApi
      IntegrationType: AWS_PROXY
      IntegrationUri: !GetAtt GoFunction.Arn
      PayloadFormatVersion: "2.0"

  HttpApiRoute:
    Type: AWS::ApiGatewayV2::Route
    Properties:
      ApiId: !Ref HttpApi
      RouteKey: "GET /hello"
      Target: !Join
        - ""
        - - "integrations/"
          - !GetAtt HttpApiIntegration.IntegrationId

  HttpApiStage:
    Type: AWS::ApiGatewayV2::Stage
    Properties:
      ApiId: !Ref HttpApi
      StageName: "\$default"
      AutoDeploy: true

Outputs:
  ApiEndpoint:
    Value: !GetAtt HttpApi.ApiEndpoint
  ApiId:
    Value: !Ref HttpApi
TPLEOF

echo "  Deploying stack via cloudformation deploy..."
SAM_DEPLOY_OK=1
$AWS cloudformation deploy \
  --template-file "$SAM_DIR/template.yaml" \
  --stack-name "$SAM_STACK" \
  --no-fail-on-empty-changeset \
  --capabilities CAPABILITY_IAM \
  2>&1 | tail -10 || SAM_DEPLOY_OK=0

if [ "$SAM_DEPLOY_OK" = "0" ]; then
  _fail "SAM deploy Go Lambda — sam deploy command failed"
else
  # Wait for stack to reach CREATE_COMPLETE
  echo "  Waiting for stack deployment..."
  STATUS="PENDING"
  for i in $(seq 1 60); do
    STATUS=$($AWS cloudformation describe-stacks --stack-name "$SAM_STACK" \
      --query "Stacks[0].StackStatus" --output text 2>/dev/null || echo "PENDING")
    if [ "$STATUS" = "CREATE_COMPLETE" ]; then
      echo "  Stack ready after ${i}s."
      break
    elif echo "$STATUS" | grep -q "FAILED\|ROLLBACK"; then
      echo "  Stack deployment failed: $STATUS"
      break
    fi
    [ "$i" -eq 60 ] && echo "  Timed out waiting for stack (status: $STATUS)"
    sleep 1
  done

  if [ "$STATUS" = "CREATE_COMPLETE" ]; then
    API_ID=$($AWS cloudformation describe-stacks --stack-name "$SAM_STACK" \
      --query "Stacks[0].Outputs[?OutputKey=='ApiId'].OutputValue" --output text 2>/dev/null)
    API_ENDPOINT=$($AWS cloudformation describe-stacks --stack-name "$SAM_STACK" \
      --query "Stacks[0].Outputs[?OutputKey=='ApiEndpoint'].OutputValue" --output text 2>/dev/null)
    echo "  API ID: $API_ID  Endpoint: $API_ENDPOINT"

    # Allow Lambda container cold start
    sleep 5

    # Try host-based URL first, fall back to path-based
    RESPONSE=$(curl -sf "${API_ENDPOINT}/hello" 2>/dev/null || echo "")
    if [ -z "$RESPONSE" ]; then
      echo "  Host-based URL failed, trying path-based..."
      RESPONSE=$(curl -sf "${ENDPOINT}/_aws/execute-api/${API_ID}/\$default/hello" 2>/dev/null || echo "CURL_FAILED")
    fi
    echo "  Response: $RESPONSE"

    if echo "$RESPONSE" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d.get('message') == 'hello from go lambda', repr(d)
" 2>/dev/null; then
      _pass "SAM deploy Go Lambda + HTTP API — response correct"
    else
      _fail "SAM deploy Go Lambda + HTTP API — got: $RESPONSE"
    fi
  else
    _fail "SAM deploy Go Lambda — stack status: $STATUS"
  fi
fi

# Cleanup
$AWS cloudformation delete-stack --stack-name "$SAM_STACK" 2>/dev/null || true
sleep 2
delete_image "$SAM_TAG"
rm -rf "$SAM_DIR"

fi  # end of Docker build success block

# ── Summary ────────────────────────────────────────────────────────────────────

echo
echo "══════════════════════════════"
printf "  Results: %d passed, %d failed\n" "$PASS" "$FAIL"
echo "══════════════════════════════"

if [ "$KEEP" = "0" ]; then
  if [ "$FAIL" -gt 0 ]; then
    echo "  Leaving ministack-dev running for debugging."
    echo "  Logs: docker logs ministack-dev"
    echo "  Stop: docker compose -f docker-compose.yml -f docker-compose.dev.yml down"
  else
    echo "Stopping ministack-dev..."
    $COMPOSE down
  fi
fi

[ "$FAIL" -eq 0 ]
