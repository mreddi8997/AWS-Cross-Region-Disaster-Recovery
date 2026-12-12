#!/usr/bin/env bash
set -euo pipefail

desired_capacity="$1"
asg_name="$(terraform output -raw dr_asg_name)"
target_group="$(terraform output -json dr_alb | jq -er '.target_group_arn')"
template_id="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg_name" \
  --query 'AutoScalingGroups[0].LaunchTemplate.LaunchTemplateId' --output text)"
# The API expects a literal dollar sign in the version selector.
# shellcheck disable=SC2016
version="$(aws ec2 describe-launch-template-versions --launch-template-id "$template_id" \
  --versions '$Default' --query 'LaunchTemplateVersions[0].VersionNumber' --output text)"

for _ in {1..90}; do
  asg="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg_name" \
    --query 'AutoScalingGroups[0]' --output json)"
  targets="$(aws elbv2 describe-target-health --target-group-arn "$target_group" --output json)"
  healthy="$(jq -r --arg version "$version" --argjson asg "$asg" '
    [
      .TargetHealthDescriptions[] | select(.TargetHealth.State == "healthy") | .Target.Id as $id
      | $asg.Instances[] | select(.InstanceId == $id and .LifecycleState == "InService" and .LaunchTemplate.Version == $version)
    ] | length
  ' <<< "$targets")"
  if (( healthy >= desired_capacity )); then
    printf '### Canada Central DR app ready\n\n- Healthy targets: %s\n- Launch template version: %s\n' \
      "$healthy" "$version" >> "$GITHUB_STEP_SUMMARY"
    exit 0
  fi
  sleep 10
done

echo "::error::The Canada app did not reach $desired_capacity healthy targets on launch template version $version."
exit 1
