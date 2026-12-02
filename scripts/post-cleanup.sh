#!/bin/bash
# Fleet Tracking Platform - Post-Cleanup Script
# Removes resources that CDK keeps or cannot delete, waits for the deletions to
# finish, then checks that nothing with a fixed name is left. A redeploy fails if
# any of these names still exist.
# Run AFTER: npx cdk destroy --all --force
# Usage: ./scripts/post-cleanup.sh
# Exits 1 if any resource is still present at the end.

set -e

# Load shared configuration (AWS_REGION, FLEET_VEHICLES, etc.)
source "$(dirname "$0")/lib/config.sh"

# CloudFront WAF resources are global and must be queried from us-east-1.
# This is an AWS constraint, not configurable.
CLOUDFRONT_WAF_REGION="us-east-1"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

# Names below must match the CDK stacks in infra/lib.
STACKS=(FleetMonitoringStack FleetHostingStack FleetApiStack FleetLocationStack FleetIngestionStack FleetIoTStack FleetPhase2TablesStack)
TABLES=(gps-history vehicle-current-state websocket-connections dispatch-assignments tenants email-subscriptions analytics-daily)
GPS_STREAM="fleet-gps-stream"
QUEUES=(fleet-gps-processor-dlq fleet-iot-rules-dlq fleet-job-completion-dlq)
TOPICS=(fleet-ops-alerts fleet-job-completions)
USER_POOL_NAME="fleet-dispatch-users"
IDENTITY_POOL_NAME="fleet_tracking_identity_pool"
SECRET_PREFIX="fleet-tracking/"

echo "Fleet Tracking Platform - Post-Cleanup"
echo "======================================="
echo "Region: $AWS_REGION"
echo "Account: $ACCOUNT_ID"
echo ""

# 1. Stacks that are still present (for example DELETE_FAILED). Delete them first so
# CloudFormation removes what it can before the steps below remove the rest.
echo "=== Deleting Remaining CloudFormation Stacks ==="
for stack in "${STACKS[@]}"; do
  status=$(aws cloudformation describe-stacks --stack-name "$stack" --region "$AWS_REGION" --query "Stacks[0].StackStatus" --output text 2>/dev/null || echo "NOT_FOUND")
  if [[ "$status" != "NOT_FOUND" ]]; then
    echo "  Deleting $stack (status: $status)..."
    aws cloudformation delete-stack --stack-name "$stack" --region "$AWS_REGION" 2>/dev/null || true
    aws cloudformation wait stack-delete-complete --stack-name "$stack" --region "$AWS_REGION" 2>/dev/null \
      || echo "  $stack did not finish deleting; the steps below remove its resources"
  fi
done

# 2. IoT certificates created by provision-devices.sh. Only certificates attached to
# the fleet vehicle policy or a fleet Thing are touched, never other certificates
# in the account.
echo "=== Deleting Fleet IoT Certificates ==="
cert_arns=$(aws iot list-targets-for-policy --policy-name "$FLEET_VEHICLE_POLICY" --region "$AWS_REGION" --query 'targets[*]' --output text 2>/dev/null || true)
for thing in "${FLEET_VEHICLES[@]}"; do
  cert_arns="$cert_arns $(aws iot list-thing-principals --thing-name "$thing" --region "$AWS_REGION" --query 'principals[*]' --output text 2>/dev/null || true)"
done
for cert_arn in $(echo "$cert_arns" | tr ' \t' '\n\n' | grep ':cert/' | sort -u); do
  cert_id=$(echo "$cert_arn" | cut -d'/' -f2)
  for thing in $(aws iot list-principal-things --principal "$cert_arn" --region "$AWS_REGION" --query 'things[*]' --output text 2>/dev/null || true); do
    aws iot detach-thing-principal --thing-name "$thing" --principal "$cert_arn" --region "$AWS_REGION" 2>/dev/null || true
  done
  aws iot detach-policy --policy-name "$FLEET_VEHICLE_POLICY" --target "$cert_arn" --region "$AWS_REGION" 2>/dev/null || true
  aws iot update-certificate --certificate-id "$cert_id" --new-status INACTIVE --region "$AWS_REGION" 2>/dev/null || true
  aws iot delete-certificate --certificate-id "$cert_id" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted certificate $cert_id" || true
done

# 3. IoT Things, Thing Group and policy
echo "=== Deleting IoT Things, Thing Group and Policy ==="
for thing in "${FLEET_VEHICLES[@]}"; do
  aws iot delete-thing --thing-name "$thing" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $thing" || true
done
aws iot delete-thing-group --thing-group-name "$FLEET_THING_GROUP" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $FLEET_THING_GROUP" || true
aws iot delete-policy --policy-name "$FLEET_VEHICLE_POLICY" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $FLEET_VEHICLE_POLICY" || true

# 4. DynamoDB tables. CDK keeps the FleetIngestionStack tables on destroy.
echo "=== Deleting DynamoDB Tables ==="
for table in "${TABLES[@]}"; do
  aws dynamodb delete-table --table-name "$table" --region "$AWS_REGION" >/dev/null 2>&1 && echo "  Deleting $table..." || true
done

# 5. Kinesis stream. CDK keeps it on destroy.
echo "=== Deleting Kinesis Stream ==="
aws kinesis delete-stream --stream-name "$GPS_STREAM" --enforce-consumer-deletion --region "$AWS_REGION" 2>/dev/null && echo "  Deleting $GPS_STREAM..." || true

# 6. SQS queues and SNS topics
echo "=== Deleting SQS Queues and SNS Topics ==="
for queue_name in "${QUEUES[@]}"; do
  queue_url=$(aws sqs get-queue-url --queue-name "$queue_name" --region "$AWS_REGION" --query "QueueUrl" --output text 2>/dev/null || true)
  if [ -n "$queue_url" ] && [ "$queue_url" != "None" ]; then
    aws sqs delete-queue --queue-url "$queue_url" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $queue_name" || true
  fi
done
for topic in "${TOPICS[@]}"; do
  aws sns delete-topic --topic-arn "arn:aws:sns:$AWS_REGION:$ACCOUNT_ID:$topic" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $topic" || true
done

# 7. Cognito. CDK keeps the user pool on destroy.
echo "=== Deleting Cognito Pools ==="
pool_ids=$(aws cognito-idp list-user-pools --max-results 60 --region "$AWS_REGION" --query "UserPools[?Name=='$USER_POOL_NAME'].Id" --output text 2>/dev/null || true)
for pool_id in $pool_ids; do
  aws cognito-idp delete-user-pool --user-pool-id "$pool_id" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $USER_POOL_NAME ($pool_id)" || true
done
identity_pool_ids=$(aws cognito-identity list-identity-pools --max-results 60 --region "$AWS_REGION" --query "IdentityPools[?IdentityPoolName=='$IDENTITY_POOL_NAME'].IdentityPoolId" --output text 2>/dev/null || true)
for identity_pool_id in $identity_pool_ids; do
  aws cognito-identity delete-identity-pool --identity-pool-id "$identity_pool_id" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $IDENTITY_POOL_NAME ($identity_pool_id)" || true
done

# 8. Location Service
echo "=== Deleting Location Service Resources ==="
aws location delete-tracker --tracker-name "$FLEET_TRACKER" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $FLEET_TRACKER" || true
aws location delete-geofence-collection --collection-name "$FLEET_GEOFENCE_COLLECTION" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $FLEET_GEOFENCE_COLLECTION" || true
aws location delete-map --map-name "fleet-map" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted fleet-map" || true
aws location delete-route-calculator --calculator-name "fleet-routes" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted fleet-routes" || true
aws location delete-place-index --index-name "fleet-places" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted fleet-places" || true

# 9. S3 buckets
echo "=== Deleting S3 Buckets ==="
for bucket in $(aws s3api list-buckets --query "Buckets[?starts_with(Name, 'fleet-dashboard-') || starts_with(Name, 'fleet-gps-archive-')].Name" --output text 2>/dev/null || true); do
  echo "  Emptying and deleting $bucket..."
  aws s3 rm "s3://$bucket" --recursive 2>/dev/null || true
  aws s3 rb "s3://$bucket" 2>/dev/null && echo "  Deleted $bucket" || true
done

# 10. Secrets Manager (only this sample's secrets)
echo "=== Deleting Secrets ==="
for secret in $(aws secretsmanager list-secrets --region "$AWS_REGION" --filters "Key=name,Values=$SECRET_PREFIX" --query "SecretList[*].Name" --output text 2>/dev/null || true); do
  aws secretsmanager delete-secret --secret-id "$secret" --force-delete-without-recovery --region "$AWS_REGION" >/dev/null 2>&1 && echo "  Deleted $secret" || true
done

# 11. SSM parameters
echo "=== Deleting SSM Parameters ==="
params=$(aws ssm describe-parameters --region "$AWS_REGION" --parameter-filters "Key=Name,Option=BeginsWith,Values=/fleet-tracking/" --query "Parameters[*].Name" --output text 2>/dev/null || true)
for param in $params; do
  aws ssm delete-parameter --name "$param" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $param" || true
done

# 12. CloudWatch log groups (Lambda creates these at runtime, outside CDK)
echo "=== Deleting CloudWatch Log Groups ==="
for prefix in "/aws/lambda/Fleet" "/aws/apigateway/fleet"; do
  log_groups=$(aws logs describe-log-groups --log-group-name-prefix "$prefix" --region "$AWS_REGION" --query "logGroups[*].logGroupName" --output text 2>/dev/null || true)
  for lg in $log_groups; do
    aws logs delete-log-group --log-group-name "$lg" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $lg" || true
  done
done

# 13. WAF web ACLs, then IP sets (an IP set cannot be deleted while an ACL uses it)
delete_waf() { # scope region kind name
  local scope=$1 region=$2 kind=$3 name=$4 info
  if [ "$kind" = "web-acl" ]; then
    info=$(aws wafv2 list-web-acls --scope "$scope" --region "$region" --query "WebACLs[?Name=='$name'].[Id,LockToken]" --output text 2>/dev/null || true)
  else
    info=$(aws wafv2 list-ip-sets --scope "$scope" --region "$region" --query "IPSets[?Name=='$name'].[Id,LockToken]" --output text 2>/dev/null || true)
  fi
  [ -z "$info" ] && return 0
  aws wafv2 "delete-$kind" --name "$name" --scope "$scope" --id "$(echo "$info" | awk '{print $1}')" --lock-token "$(echo "$info" | awk '{print $2}')" --region "$region" 2>/dev/null \
    && echo "  Deleted $name" || echo "  Failed to delete $name"
}
echo "=== Deleting WAF Resources ==="
delete_waf REGIONAL "$AWS_REGION" web-acl fleet-api-waf
delete_waf REGIONAL "$AWS_REGION" ip-set fleet-api-deployer-ipv4-set
delete_waf REGIONAL "$AWS_REGION" ip-set fleet-api-deployer-ipv6-set
delete_waf CLOUDFRONT "$CLOUDFRONT_WAF_REGION" web-acl fleet-dashboard-waf
delete_waf CLOUDFRONT "$CLOUDFRONT_WAF_REGION" ip-set fleet-deployer-ipv4-set
delete_waf CLOUDFRONT "$CLOUDFRONT_WAF_REGION" ip-set fleet-deployer-ipv6-set

# 14. Lambda functions and IAM roles left by a stack that failed to delete
echo "=== Deleting Leftover Lambda Functions and IAM Roles ==="
STACK_PREFIX_QUERY="starts_with(@, 'FleetIoTStack-') || starts_with(@, 'FleetApiStack-') || starts_with(@, 'FleetLocationStack-') || starts_with(@, 'FleetIngestionStack-') || starts_with(@, 'FleetHostingStack-') || starts_with(@, 'FleetMonitoringStack-') || starts_with(@, 'FleetPhase2TablesStack-')"
for fn in $(aws lambda list-functions --region "$AWS_REGION" --query "Functions[].FunctionName | [?$STACK_PREFIX_QUERY]" --output text 2>/dev/null || true); do
  aws lambda delete-function --function-name "$fn" --region "$AWS_REGION" 2>/dev/null && echo "  Deleted $fn" || true
done
for role in $(aws iam list-roles --query "Roles[].RoleName | [?$STACK_PREFIX_QUERY]" --output text 2>/dev/null || true); do
  for policy_arn in $(aws iam list-attached-role-policies --role-name "$role" --query "AttachedPolicies[].PolicyArn" --output text 2>/dev/null || true); do
    aws iam detach-role-policy --role-name "$role" --policy-arn "$policy_arn" 2>/dev/null || true
  done
  for policy_name in $(aws iam list-role-policies --role-name "$role" --query "PolicyNames[]" --output text 2>/dev/null || true); do
    aws iam delete-role-policy --role-name "$role" --policy-name "$policy_name" 2>/dev/null || true
  done
  for profile in $(aws iam list-instance-profiles-for-role --role-name "$role" --query "InstanceProfiles[].InstanceProfileName" --output text 2>/dev/null || true); do
    aws iam remove-role-from-instance-profile --instance-profile-name "$profile" --role-name "$role" 2>/dev/null || true
  done
  aws iam delete-role --role-name "$role" 2>/dev/null && echo "  Deleted role $role" || true
done

# 15. Wait for asynchronous deletions. Tables and the stream stay in DELETING for a
# while, and a deploy started before they are gone fails with "already exists".
echo "=== Waiting for Deletions to Finish ==="
for table in "${TABLES[@]}"; do
  aws dynamodb wait table-not-exists --table-name "$table" --region "$AWS_REGION" 2>/dev/null || true
done
aws kinesis wait stream-not-exists --stream-name "$GPS_STREAM" --region "$AWS_REGION" 2>/dev/null || true

# 16. Local certificate files
echo "=== Deleting Local Certificates ==="
if [ -d "./certs" ]; then
  rm -fr ./certs/vehicle-*
  echo "  Removed local certificate files"
fi

# 17. Check that nothing with a fixed name is left
echo "=== Checking for Leftover Resources ==="
leftovers=()
for stack in "${STACKS[@]}"; do
  aws cloudformation describe-stacks --stack-name "$stack" --region "$AWS_REGION" >/dev/null 2>&1 && leftovers+=("stack $stack")
done
for table in "${TABLES[@]}"; do
  aws dynamodb describe-table --table-name "$table" --region "$AWS_REGION" >/dev/null 2>&1 && leftovers+=("table $table")
done
aws kinesis describe-stream-summary --stream-name "$GPS_STREAM" --region "$AWS_REGION" >/dev/null 2>&1 && leftovers+=("kinesis $GPS_STREAM")
for queue_name in "${QUEUES[@]}"; do
  aws sqs get-queue-url --queue-name "$queue_name" --region "$AWS_REGION" >/dev/null 2>&1 && leftovers+=("queue $queue_name")
done
for topic in "${TOPICS[@]}"; do
  aws sns get-topic-attributes --topic-arn "arn:aws:sns:$AWS_REGION:$ACCOUNT_ID:$topic" --region "$AWS_REGION" >/dev/null 2>&1 && leftovers+=("topic $topic")
done
[ -n "$(aws cognito-idp list-user-pools --max-results 60 --region "$AWS_REGION" --query "UserPools[?Name=='$USER_POOL_NAME'].Id" --output text 2>/dev/null)" ] && leftovers+=("user pool $USER_POOL_NAME")
aws iot describe-thing-group --thing-group-name "$FLEET_THING_GROUP" --region "$AWS_REGION" >/dev/null 2>&1 && leftovers+=("thing group $FLEET_THING_GROUP")
aws iot get-policy --policy-name "$FLEET_VEHICLE_POLICY" --region "$AWS_REGION" >/dev/null 2>&1 && leftovers+=("iot policy $FLEET_VEHICLE_POLICY")
aws location describe-tracker --tracker-name "$FLEET_TRACKER" --region "$AWS_REGION" >/dev/null 2>&1 && leftovers+=("tracker $FLEET_TRACKER")
aws location describe-geofence-collection --collection-name "$FLEET_GEOFENCE_COLLECTION" --region "$AWS_REGION" >/dev/null 2>&1 && leftovers+=("geofence collection $FLEET_GEOFENCE_COLLECTION")
[ -n "$(aws secretsmanager list-secrets --region "$AWS_REGION" --filters "Key=name,Values=$SECRET_PREFIX" --query "SecretList[*].Name" --output text 2>/dev/null)" ] && leftovers+=("secrets $SECRET_PREFIX*")

echo ""
echo "======================================="
if [ ${#leftovers[@]} -eq 0 ]; then
  echo "Post-cleanup complete. No fleet resources remain in $AWS_REGION."
else
  echo "Post-cleanup finished, but these resources still exist:"
  printf '  - %s\n' "${leftovers[@]}"
  echo "Run this script again. If they remain, delete them in the console."
  exit 1
fi
