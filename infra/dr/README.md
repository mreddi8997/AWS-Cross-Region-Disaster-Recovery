# Petclinic Canada Central recovery

See the [DR runbook](../../docs/dr-runbook.md) for the recovery commands, failover verification, and controlled failback.

The standby stack has a dedicated Canada VPC, public ALB and target group, launch template, and Auto Scaling group with minimum and desired capacity at zero. The VPC has public, private application, and isolated database subnets in two Availability Zones. It has one NAT gateway per AZ for the application's HTTPS dependencies, including Systems Manager, Secrets Manager, and the RDS CA bundle. The ALB and NAT gateways incur standby charges.

The Canada state, deployment runner, images, recovery points, and credentials must be accessible during an Ohio outage. The Ohio application and its DNS are managed by the primary stack.

## Establish standby

1. Create a private, encrypted, versioned S3 bucket in Canada Central for Terraform state. Apply the `Environment=DR` tag to the bucket. Grant the deployment role access to the state object and the `.tflock` key.
2. Verify that Canada has an account-owned, available Petclinic AMI and a completed RDS recovery point. By default, Terraform chooses the newest available AMI with `BackupPolicy=petclinic-daily-ami` and `Environment=DR` that matches the instance type architecture. To hold the deployment to a tested, snapshot-compatible build, set `dr_ami_id` to that Canada AMI ID. During normal releases, copy and launch-test the approved AMI in Canada and apply the updated launch template while capacity is zero.
3. Supply `dr_alb_certificate_arn` for HTTPS using an issued Canada ACM certificate covering the failover hostname. With no certificate configured, the ALB serves HTTP for a lab smoke test.
4. Choose the application secret before the first apply. By default, Terraform creates the empty `petclinic-dr/database/application` container. To use a pre-existing Canada secret or replica, set `dr_application_secret_arn`. For a customer-managed secret key, set `dr_application_secret_kms_key_arn` and grant the DR instance role access in the key policy. Keep the secret value in Secrets Manager.

~~~powershell
$DrStateBucket = 'your-existing-canada-state-bucket'
terraform -chdir=infra/dr init "-backend-config=bucket=$DrStateBucket"
terraform -chdir=infra/dr validate
terraform -chdir=infra/dr plan -out=standby.tfplan
terraform -chdir=infra/dr apply standby.tfplan
~~~

Review the plan for `petclinic-dr-asg` at desired capacity `0`. The empty target group is expected during standby. Record the `dr_alb` output for the DNS cutover. An AMI lookup happens during planning. The ASG uses `$Default`, which Terraform updates when it changes the launch template. Already-running instances require a separate rollout to pick up a new image.

## Deploy standby from GitHub Actions

[Petclinic DR Standby](../../.github/workflows/terraform-petclinic-dr.yml) calls the [reusable standby workflow](../../.github/workflows/reusable-petclinic-dr-standby.yml). Both jobs run from `main` against `infra/dr` and the Canada Central backend. The plan sets desired capacity to `0`. The workflow checks the live ASG before planning and immediately before applying so it stops if DR is active or instances are still draining.

1. Set the repository Actions variable `DR_TF_STATE_BUCKET` to the existing Canada Central bucket name. The state key is defined in [backend.tf](backend.tf). The workflow saves plans under `pipeline-plans/petclinic-dr/` in the same private bucket.
2. Create GitHub environments `petclinic-dr` and `petclinic-dr-apply`. Restrict them to `main` and configure required reviewers for `petclinic-dr-apply`. Set an `AWS_ROLE_ARN` variable in each environment for its IAM role.
3. Trust GitHub's OIDC provider with audience `sts.amazonaws.com` and the exact repository-and-environment subject for each role. For this repository's immutable subject format, use `repo:mreddi8997@222082449/aws-delivery-platform@1444684641:environment:petclinic-dr` for plan and the same subject ending in `environment:petclinic-dr-apply` for apply. The plan role needs infrastructure reads, `s3:GetBucketLocation`, state reads and locking, and permission to write plans. The apply role needs infrastructure deployment permissions, state reads and writes and locking, and permission to read saved plans.
4. Optionally set `TERRAFORM_TFVARS_JSON` in `petclinic-dr` to a JSON object with settings such as `dr_alb_certificate_arn`, `dr_application_secret_arn`, and `dr_ami_id`. Use AWS resource identifiers in this variable and store credential values in Secrets Manager. The optional `ami_id` workflow input takes precedence over `dr_ami_id` for that run.
5. Run **Actions  Petclinic DR Standby  Run workflow**. Leave **apply** unchecked to inspect the plan, or enable it to apply the saved plan after review. The apply job verifies the plan checksum, then confirms the ASG is at zero and the ALB is available. Use the ALB DNS name and canonical hosted zone ID in the run summary when you configure the Route 53 A alias and health checks.

## Activate Canada from GitHub Actions

Restore the Canada database, verify the application login, and isolate the Ohio writers before enabling the Canada application. Start with the Canada ASG at zero capacity and no instances. Set the restored database identifier and the Canada application secret ARN in [dr-activation.tfvars](dr-activation.tfvars).

1. Open **Actions  Petclinic DR Activate  Run workflow** on `main`.
2. Set **desired_capacity** to the number of Canada instances to start. Use `1` for the drill. Optionally enter a tested Canada AMI ID. The input overrides the capacity in the variable file. Clear **apply** to preview the changes.
3. Review the plan and approve the `petclinic-dr-apply` environment when prompted. The workflow applies the saved plan, starts instances from the updated launch template, and waits for healthy Canada targets. Once Canada is active, a run can adjust the instance count if the plan changes only the ASG desired capacity. Changes to the launch template or application configuration require a standby ASG.
4. Test the public hostname. With failover aliases configured, Route 53 answers with Canada when Ohio is unhealthy and Canada passes its checks.

The plan role needs `rds:DescribeDBInstances` to verify the restored database and `secretsmanager:DescribeSecret` on the Canada application secret. The apply role checks target health after activation.

## Manual failover

1. **Declare failover and fence the primary writers.** Stop or isolate Ohio app writes, workers, and scheduled jobs. Record the latest completed Canada recovery point and its source snapshot time to estimate the data loss window. Record the outage start time separately for RTO.
2. **Restore the latest acceptable Canada RDS recovery point.** In AWS Backup, restore to a new PostgreSQL instance, for example `petclinic-dr-postgres`. Select the subnet group from `dr_database_subnet_group` and security group from `dr_database_security_group_id`. Keep the instance private. Apply the required PostgreSQL parameter group if the application depends on custom settings. Wait for the instance to become available.
3. **Verify both database logins.** Enable RDS-managed master credentials on the restored instance if needed and use its Canada admin secret. Use a trusted SSM-managed access host in a DR app subnet with the `dr_application_security_group_id` security group for the private DB connection. Have that access path available before a DR drill, while the ASG is at zero. Using the restored application role, test schema access and a representative transaction. Supply the matching `username` and `password` in the DR application secret. If the Ohio password changed after the snapshot, reset the app login on the restored DB and use a standalone Canada app secret with that new password. Keep the admin secret available to operators.
4. **Scale the DR application before switching traffic.** Set `dr_db_instance_identifier` and `dr_desired_capacity` in the DR environment's persisted inputs. For a drill, choose `1`. Use a capacity validated against the production load for an enterprise activation. Keep the same inputs on subsequent applies until failback. Review the selected AMI, Canada DB endpoint, and ASG change in the plan.

   ~~~powershell
   terraform -chdir=infra/dr plan -var-file=dr-activation.tfvars -out=failover.tfplan
   terraform -chdir=infra/dr apply failover.tfplan
   ~~~

5. **Verify the recovery application.** Check that the expected number of Canada targets is healthy. Test `/vets.html` on the Canada ALB and confirm a representative read/write request using the application role. Verify the recovery application points to Canada before enabling any background writers.
6. **Verify the failover records and the public application.** In the lab, Route 53 returns Canada when the Ohio alias is unhealthy and the Canada alias passes its checks. Compare the public DNS answer to the Canada ALB, then verify an application request through the public hostname. Keep the old writers fenced until a planned failback reconciles the Canada writes.

## Recovery objectives

AWS Well-Architected describes pilot light with continuous data replication as having an RTO in the tens of minutes. Use **30 minutes as an initial drill target** for a replica-based design and validate it under realistic load. In this snapshot-based exercise, measure the restore, credential validation, ASG startup, and traffic cutover separately. The snapshot restore can extend the RTO. RPO is the age of the newest usable Canada recovery point at the time of failure.

- [AWS Well-Architected recovery strategies](https://docs.aws.amazon.com/wellarchitected/latest/framework/rel_planning_for_recovery_disaster_recovery.html)
- [Restore an RDS database from AWS Backup](https://docs.aws.amazon.com/aws-backup/latest/devguide/restoring-rds.html)
