#!/usr/bin/env bash
# Self-hosts anuraghazra/github-readme-stats on the caller's own AWS account
# (Lambda container image + Function URL + CloudFront cache), so a GitHub
# profile README's stats cards don't depend on the shared, often-paused
# github-readme-stats.vercel.app deployment.
#
# Requires: docker (daemon running), aws cli v2, gh cli (logged in), jq.
# Prints the final CloudFront domain to use in <img src> tags.
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
NAME="${STATS_STACK_NAME:-github-readme-stats}"
WORKDIR="$(mktemp -d)"

echo "==> Using AWS account: $(aws sts get-caller-identity --query Account --output text)"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

echo "==> Cloning github-readme-stats"
git clone --depth 1 https://github.com/anuraghazra/github-readme-stats.git "$WORKDIR/src"
cp "$(dirname "$0")/../templates/Dockerfile.lambda" "$WORKDIR/src/Dockerfile.lambda"

echo "==> Building container image (arm64, no attestation manifest — Lambda rejects those)"
docker build --platform linux/arm64 --provenance=false --sbom=false \
  -f "$WORKDIR/src/Dockerfile.lambda" -t "$NAME:latest" "$WORKDIR/src"

echo "==> Creating ECR repo (idempotent)"
aws ecr describe-repositories --repository-names "$NAME" --region "$REGION" >/dev/null 2>&1 || \
  aws ecr create-repository --repository-name "$NAME" --region "$REGION" --image-scanning-configuration scanOnPush=true >/dev/null

ECR_URI="$ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com/$NAME"
aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com"
docker tag "$NAME:latest" "$ECR_URI:latest"
docker push "$ECR_URI:latest"

echo "==> Creating IAM execution role (idempotent)"
if ! aws iam get-role --role-name "$NAME-role" >/dev/null 2>&1; then
  cat > "$WORKDIR/trust-policy.json" <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
  aws iam create-role --role-name "$NAME-role" --assume-role-policy-document "file://$WORKDIR/trust-policy.json" >/dev/null
  aws iam attach-role-policy --role-name "$NAME-role" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
  echo "    waiting for IAM role to propagate..."
  sleep 10
fi
ROLE_ARN="arn:aws:iam::$ACCOUNT_ID:role/$NAME-role"

echo "==> Creating Lambda function"
if aws lambda get-function --function-name "$NAME" --region "$REGION" >/dev/null 2>&1; then
  aws lambda update-function-code --function-name "$NAME" --image-uri "$ECR_URI:latest" --region "$REGION" >/dev/null
  aws lambda wait function-updated --function-name "$NAME" --region "$REGION"
else
  aws lambda create-function --function-name "$NAME" --package-type Image \
    --code ImageUri="$ECR_URI:latest" --role "$ROLE_ARN" \
    --architectures arm64 --memory-size 512 --timeout 15 --region "$REGION" >/dev/null
  aws lambda wait function-active --function-name "$NAME" --region "$REGION"
fi

echo "==> Setting GitHub token (PAT_1 — the var name github-readme-stats' retry logic expects)"
GH_TOKEN="$(gh auth token)"
aws lambda update-function-configuration --function-name "$NAME" --region "$REGION" \
  --environment "Variables={PAT_1=$GH_TOKEN}" --query 'FunctionArn' --output text
aws lambda wait function-updated --function-name "$NAME" --region "$REGION"
unset GH_TOKEN

echo "==> Creating public Function URL"
FN_URL="$(aws lambda get-function-url-config --function-name "$NAME" --region "$REGION" --query FunctionUrl --output text 2>/dev/null || true)"
if [ -z "$FN_URL" ]; then
  FN_URL="$(aws lambda create-function-url-config --function-name "$NAME" --auth-type NONE \
    --cors '{"AllowOrigins":["*"],"AllowMethods":["GET"]}' --region "$REGION" \
    --query FunctionUrl --output text)"
fi
# Two SEPARATE permissions are required since Oct 2025 — missing the second
# one silently 403s even though the URL config and first permission look fine.
aws lambda add-permission --function-name "$NAME" --statement-id FunctionURLAllowPublicAccess \
  --action lambda:InvokeFunctionUrl --principal "*" --function-url-auth-type NONE --region "$REGION" >/dev/null 2>&1 || true
aws lambda add-permission --function-name "$NAME" --statement-id UrlPolicyInvokeFunction \
  --action lambda:InvokeFunction --principal "*" --invoked-via-function-url --region "$REGION" >/dev/null 2>&1 || true

FN_HOST="$(echo "$FN_URL" | sed -E 's#https?://##; s#/$##')"

echo "==> Creating CloudFront cache policy + distribution"
CACHE_POLICY_ID="$(aws cloudfront list-cache-policies --type custom \
  --query "CachePolicyList.Items[?CachePolicy.CachePolicyConfig.Name=='$NAME-cache'].CachePolicy.Id" --output text)"
if [ -z "$CACHE_POLICY_ID" ]; then
  sed "s/github-readme-stats-cache/$NAME-cache/" "$(dirname "$0")/../templates/cache-policy.template.json" > "$WORKDIR/cache-policy.json"
  CACHE_POLICY_ID="$(aws cloudfront create-cache-policy --cli-input-json "file://$WORKDIR/cache-policy.json" \
    --query 'CachePolicy.Id' --output text)"
fi

sed -e "s#__CALLER_REFERENCE__#$NAME-$(date +%s)#" \
    -e "s#__LAMBDA_FUNCTION_URL_HOST__#$FN_HOST#" \
    -e "s#__CACHE_POLICY_ID__#$CACHE_POLICY_ID#" \
    "$(dirname "$0")/../templates/cf-dist.template.json" > "$WORKDIR/cf-dist.json"

CF_DOMAIN="$(aws cloudfront create-distribution --cli-input-json "file://$WORKDIR/cf-dist.json" \
  --query 'Distribution.DomainName' --output text)"

echo ""
echo "==> Done. CloudFront is deploying (takes a few minutes to fully propagate, but usually serves within ~30s)."
echo "    Stats card:    https://$CF_DOMAIN/api?username=<user>&show_icons=true&theme=<theme>"
echo "    Top languages: https://$CF_DOMAIN/api/top-langs/?username=<user>&layout=compact&theme=<theme>"
echo ""
echo "    Warm the cache before pointing your README at it:"
echo "    curl -s -o /dev/null \"https://$CF_DOMAIN/api?username=<user>&show_icons=true&theme=<theme>\""

rm -rf "$WORKDIR"
