# Petclinic cross-region DR runbook

This runbook covers the **read-replica pilot-light design**. Ohio is the PostgreSQL writer during normal operation. Canada Central has a read replica, staged AMI, regional secret replica, and an ASG at zero capacity. The [completed drill evidence](dr-drill-evidence.md) used a Canada snapshot restore and proves the app and DNS recovery steps.

## 1. Prepare Canada before an incident

Use PowerShell from the repository root with your lab AWS profile. Terraform `1.10.0` matches GitHub Actions. Set `$OhioDb` to the actual Ohio PostgreSQL writer identifier. The new replica ID below is distinct from the snapshot-restored database used in the drill.

```powershell
$OhioRegion = 'us-east-2'
$DrRegion = 'ca-central-1'
$OhioDb = '<ohio-writer-db-instance-identifier>'
$DrDb = 'petclinic-dr-replica'
$DrStateBucket = 'terraform-backend-mohit-ca-central-1'
$OhioAsg = 'petclinic_app_asg'
$AppDns = 'petclinic.simplylearn.store'
$ZoneId = aws route53 list-hosted-zones-by-name --dns-name simplylearn.store --query 'HostedZones[?Name==`simplylearn.store.` && Config.PrivateZone==`false`].Id | [0]' --output text

aws sts get-caller-identity
terraform -chdir=infra/dr init -lockfile=readonly "-backend-config=bucket=$DrStateBucket"
terraform -chdir=infra/dr validate

$DrSubnetGroup = terraform -chdir=infra/dr output -raw dr_database_subnet_group
$DrDbSg = terraform -chdir=infra/dr output -raw dr_database_security_group_id
$DrAlb = terraform -chdir=infra/dr output -json dr_alb | ConvertFrom-Json

aws ec2 describe-images --region $DrRegion --owners self --filters 'Name=state,Values=available' 'Name=tag:BackupPolicy,Values=petclinic-daily-ami' 'Name=tag:Environment,Values=DR' --query 'reverse(sort_by(Images,&CreationDate))[].{AMI:ImageId,Architecture:Architecture,Created:CreationDate}' --output table
aws secretsmanager describe-secret --region $DrRegion --secret-id 'petclinic-dev/database/application' --query '{ARN:ARN,PrimaryRegion:PrimaryRegion}' --output table
```

If the Canada VPC or ASG has yet to be built, run **Actions → Petclinic DR Standby** and apply the reviewed plan before using the Terraform outputs. Verify the AMI is available and compatible with the Canada launch template.

### Create the cross-region read replica

Do this while Ohio is serving and reachable. Verify automated backups are enabled on the source with a positive retention period. For an encrypted writer, choose an authorized KMS key in **Canada Central** for the destination. The replica uses the Canada DR DB subnet group and database security group. Amazon RDS configures its replication channel across Regions, so the VPCs can remain unpeered. Allow PostgreSQL on port `5432` from the Canada application security group to the Canada DB security group. [Amazon RDS cross-Region read replicas](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReadRepl.html)

```powershell
$OhioWriter = aws rds describe-db-instances --region $OhioRegion --db-instance-identifier $OhioDb --query 'DBInstances[0].{Arn:DBInstanceArn,BackupRetention:BackupRetentionPeriod,Encrypted:StorageEncrypted}' --output json | ConvertFrom-Json
if (-not $OhioWriter.Arn -or $OhioWriter.BackupRetention -lt 1) {
  throw 'Verify the Ohio writer exists and has automated backups enabled.'
}

$replicaArgs = @(
  'rds', 'create-db-instance-read-replica',
  '--region', $DrRegion,
  '--source-region', $OhioRegion,
  '--source-db-instance-identifier', $OhioWriter.Arn,
  '--db-instance-identifier', $DrDb,
  '--db-subnet-group-name', $DrSubnetGroup,
  '--vpc-security-group-ids', $DrDbSg,
  '--no-publicly-accessible'
)
if ($OhioWriter.Encrypted) {
  $DrKmsKey = '<Canada Central KMS key ARN or alias>'
  $replicaArgs += @('--kms-key-id', $DrKmsKey)
}
aws @replicaArgs
aws rds wait db-instance-available --region $DrRegion --db-instance-identifier $DrDb
aws rds describe-db-instances --region $DrRegion --db-instance-identifier $DrDb --query 'DBInstances[0].{Status:DBInstanceStatus,Source:ReadReplicaSourceDBInstanceIdentifier,Endpoint:Endpoint.Address,Subnet:DBSubnetGroup.DBSubnetGroupName}' --output table
```

Check replication before each drill. Record the last observed recovery position and lag if Ohio fails unexpectedly. For a controlled drill, verify the last committed Ohio change is visible on Canada after fencing the Ohio writer.

```powershell
$now = (Get-Date).ToUniversalTime()
aws cloudwatch get-metric-statistics --region $DrRegion --namespace AWS/RDS --metric-name ReplicaLag --dimensions "Name=DBInstanceIdentifier,Value=$DrDb" --start-time ($now.AddMinutes(-15).ToString('o')) --end-time ($now.ToString('o')) --period 60 --statistics Maximum --query 'sort_by(Datapoints,&Timestamp)[].{Time:Timestamp,LagSeconds:Maximum}' --output table
```

[AWS CLI read replica creation](https://docs.aws.amazon.com/cli/latest/reference/rds/create-db-instance-read-replica.html) · [RDS PostgreSQL read replica behavior](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PostgreSQL.Replication.ReadReplicas.html)

## 2. Promote Canada to a writable database

1. **Fence Ohio writers.** Stop or isolate application writes, workers, and schedules. Keep them fenced if Ohio comes back. For planned cutover, let Canada replay the final Ohio changes. For an outage, record the last observed lag and the possible loss window.
2. **Promote the Canada replica.** In the RDS console, choose the Canada replica, then **Actions → Promote**. The CLI below performs the same action. Promotion stops replication and reboots the DB.

```powershell
aws rds promote-read-replica --region $DrRegion --db-instance-identifier $DrDb
aws rds wait db-instance-available --region $DrRegion --db-instance-identifier $DrDb
aws rds describe-db-instances --region $DrRegion --db-instance-identifier $DrDb --query 'DBInstances[0].{Status:DBInstanceStatus,Source:ReadReplicaSourceDBInstanceIdentifier,Endpoint:Endpoint.Address}' --output table
```

3. **Verify Canada is writable and the app login works.** Confirm the DB is available and the source replica field is empty. From an SSM-managed host in a DR app subnet with access to the database security group, connect through the Canada endpoint. Below, `DR_DB_ENDPOINT`, `DR_APP_USER`, and `RDS_CA_BUNDLE` refer to the promoted endpoint, app username, and regional TLS CA bundle.

```bash
psql "host=$DR_DB_ENDPOINT port=5432 dbname=petclinic_lab user=$DR_APP_USER sslmode=verify-full sslrootcert=$RDS_CA_BUNDLE" -W
```

```sql
SELECT pg_is_in_recovery() AS in_recovery, current_setting('transaction_read_only') AS read_only;
```

Expect `in_recovery = f` and `read_only = off`. Enter the secret password interactively. Verify the Canada Secrets Manager replica's app credentials match the promoted DB before starting Petclinic. For a lab write test, run the following in that same app-user session against an existing disposable vet record. Replace `123` with its ID. Expect one row back and a successful rollback.

```sql
BEGIN;
UPDATE vets SET first_name = first_name WHERE id = 123 RETURNING id;
ROLLBACK;
```

[AWS replica promotion](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReadRepl.Promote.html) · [Secrets Manager cross-region replication](https://docs.aws.amazon.com/secretsmanager/latest/userguide/replicate-secrets.html)

## 3. Activate the Canada application

Set `dr_db_instance_identifier` in [dr-activation.tfvars](../infra/dr/dr-activation.tfvars) to the **promoted Canada database identifier**. Set `dr_application_secret_arn` to the Canada application secret ARN. The launch template supplies the regional JDBC URL and secret ARN. The EC2 IAM role reads the secret at startup.

If Ohio is already unhealthy, the configured failover aliases can return Canada as soon as its health checks pass. When an incident requires manual traffic approval, establish the routing hold described in [controlled failback](#5-fail-back-only-after-synchronization-and-validation) or confirm the ARC controls are in place before starting Canada capacity. During a planned drill, leave Ohio eligible until Canada passes the application checks.

### GitHub Actions trigger

1. Open **Actions → Petclinic DR Activate → Run workflow** on `main`.
2. Enter the desired capacity, such as `1` for the lab, and optionally supply a tested Canada `ami_id`. Clear `apply` for a preview.
3. Review the plan and approve the `petclinic-dr-apply` environment when prompted. The activation plan checks that the DB is available and has no read-replica source. The apply job waits for healthy Canada targets.
4. Start with a standby ASG at zero for a launch-template or database settings change. An active ASG can accept a desired-capacity-only plan.

### Terraform CLI activation

Use the same Canada backend initialized above. Supply a tested Canada AMI if pinning it. Review the plan before apply.

```powershell
$DrAmi = '<tested Canada AMI ID>'
$planArgs = @(
  '-chdir=infra/dr', 'plan', '-lock-timeout=5m',
  '-var-file=dr-activation.tfvars', '-var=dr_desired_capacity=1',
  "-var=dr_ami_id=$DrAmi", '-out=dr-activation.tfplan'
)
terraform @planArgs
terraform -chdir=infra/dr show dr-activation.tfplan
terraform -chdir=infra/dr apply dr-activation.tfplan
```

Keep the saved plan private. If app instances already exist on the older template, roll them onto the updated default template. The lab's successful activation was applied through this Terraform CLI path. [Later workflow run that stopped at the standby guard](https://github.com/mreddi8997/aws-delivery-platform/actions/runs/49020307762)

### Verify readiness before the DNS cutover

```powershell
$DrAlb = terraform -chdir=infra/dr output -json dr_alb | ConvertFrom-Json
aws elbv2 describe-target-health --region $DrRegion --target-group-arn $DrAlb.target_group_arn --query 'TargetHealthDescriptions[].{Instance:Target.Id,State:TargetHealth.State}' --output table
curl.exe --fail --silent --show-error --output NUL --write-out 'Canada ALB HTTP %{http_code}\n' "http://$($DrAlb.dns_name)/vets.html"
```

Confirm the Canada target is healthy, the app uses the promoted database, and the regional health check passes. Use HTTPS where the regional ALB has the matching ACM certificate and HTTPS listener.

## 4. Trigger and verify the failover drill

The public name uses two Route 53 failover A aliases. Ohio is Primary and Canada is Secondary. Both use regional app health checks and **Evaluate target health**. The Ohio probe requests `/` and the Canada probe requests `/vets.html`.

CloudWatch in `us-east-1` evaluates both `AWS/Route53 HealthCheckStatus` metrics in one-minute periods. The deployed alarm enters `ALARM` at `>= 1` for two of three points.

```text
IF((FILL(ohio, -1) == 0) AND (FILL(canada, -1) == 1), 1, 0)
```

For a controlled drill, after Ohio writes are fenced and Canada is ready, scale the Ohio **application** ASG to zero to simulate the application outage.

```powershell
aws autoscaling update-auto-scaling-group --region $OhioRegion --auto-scaling-group-name $OhioAsg --min-size 0 --desired-capacity 0

aws route53 list-resource-record-sets --hosted-zone-id $ZoneId --query 'ResourceRecordSets[?Name==`petclinic.simplylearn.store.`].{Role:Failover,Check:HealthCheckId,Target:AliasTarget.DNSName,Eval:AliasTarget.EvaluateTargetHealth}' --output table
aws route53 test-dns-answer --hosted-zone-id $ZoneId --record-name $AppDns --record-type A --query 'RecordData' --output json
Resolve-DnsName -Name $DrAlb.dns_name -Type A -DnsOnly | Select-Object -ExpandProperty IPAddress

aws cloudwatch describe-alarms --region us-east-1 --alarm-names Petclinic-DR-Failover-Condition --query 'MetricAlarms[0].{State:StateValue,Reason:StateReason}' --output table
curl.exe --fail --silent --show-error --output NUL --write-out 'Public Petclinic HTTP %{http_code}\n' "http://$AppDns/vets.html"
```

| Ohio health | Canada health | Route 53 answer |
| --- | --- | --- |
| Healthy | Either | Ohio |
| Unhealthy | Healthy | Canada |
| Unhealthy | Unhealthy | Ohio |

Route 53 makes the DNS decision independently of the CloudWatch alarm. Record the incident start, last replayed data position, Canada readiness, first Canada DNS answer, and first successful public request. Estimate the recovery point from the last replicated changes and calculate recovery time from measured timestamps.

[Route 53 failover record selection](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/health-checks-how-route-53-chooses-records.html) · [CloudWatch health-check metrics](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/monitoring-cloudwatch.html) · [Replica-drill screenshot checklist](dr-drill-evidence.md#screenshots-for-the-read-replica-drill)

## 5. Fail back only after synchronization and validation

Once Canada accepts writes, treat it as the authoritative database. Keep the former Ohio writer isolated.

1. **Hold DNS on Canada** while you rebuild Ohio. With the existing failover policy, Ohio can become eligible automatically when its checks pass. A strict hold uses a temporary Canada-only alias. Preserve both failover aliases and use a single transactional change batch when replacing them.
2. Confirm automated backups are enabled on the promoted Canada writer, then create a **new Ohio replica from Canada**. For the planned cutover, pause Canada writes and drain transactions. Confirm Ohio replayed the final changes, then promote Ohio and configure the Ohio app with its new database endpoint.
3. Test the new Ohio database and a representative app read/write through the regional ALB. After approval, restore Ohio Primary and Canada Secondary in Route 53. Keep Canada writers fenced during DNS propagation and connection draining. Recreate a Canada replica from the new Ohio writer to restore DR protection.

For **approval-controlled traffic changes**, ARC Region switch can place a **Manual Approval** block before the ARC routing-control step in a Graceful execution. Use one routing control per region and an assertion rule that requires at least one control on. The implemented lab uses existing Route 53 failover aliases and the CloudWatch condition alarm.

[AWS Route 53 transactional changes](https://docs.aws.amazon.com/Route53/latest/APIReference/API_ChangeResourceRecordSets.html) · [ARC Manual Approval](https://docs.aws.amazon.com/r53recovery/latest/dg/manual-approval-block.html)
