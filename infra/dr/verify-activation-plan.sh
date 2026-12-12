#!/usr/bin/env bash
set -euo pipefail

if ! db_id="$(terraform show -json "$1" | jq -er '
  .variables
  | select(.dr_desired_capacity.value > 0)
  | select((.dr_application_secret_arn.value // "") != "")
  | .dr_db_instance_identifier.value
  | select(type == "string" and length > 0)
')"; then
  echo "::error::The activation plan requires positive capacity, a Canada DB identifier, and a Canada application secret ARN."
  exit 1
fi

db="$(aws rds describe-db-instances --db-instance-identifier "$db_id" --query 'DBInstances[0]' --output json)"
if ! jq -e '.DBInstanceStatus == "available" and .ReadReplicaSourceDBInstanceIdentifier == null' \
  <<< "$db" >/dev/null; then
  echo "::error::Canada database $db_id must be available and ready to accept writes."
  exit 1
fi
