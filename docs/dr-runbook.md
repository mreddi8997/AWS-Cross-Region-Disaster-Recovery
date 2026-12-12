# Petclinic cross-region DR runbook

Use this runbook to prepare Canada Central, activate Petclinic, and verify the traffic shift from Ohio. The lab uses an RDS PostgreSQL snapshot and a copied EC2 AMI.

## 1. Verify the recovery assets

Run the PowerShell commands from the repository root with credentials for the lab AWS account. Use Terraform `1.10.0` to match GitHub Actions.

```powershell
$OhioRegion = 'us-east-2'
$DrRegion = 'ca-central-1'
$DrStateBucket = 'terraform-backend-mohit-ca-central-1'
$DrDb = 'petclinic-db-canada'
$AppDns = 'petclinic.simplylearn.store'
$OhioAsg = 'petclinic_app_asg'
$ZoneId = aws route53 list-hosted-zones-by-name --dns-name simplylearn.store --query 'HostedZones[?Name==`simplylearn.store.` && Config.PrivateZone==`false`].Id | [0]' --output text

aws sts get-caller-identity
terraform -chdir=infra/dr init -lockfile=readonly "-backend-config=bucket=$DrStateBucket"
terraform -chdir=infra/dr validate

$DrDbSubnetGroup = terraform -chdir=infra/dr output -raw dr_database_subnet_group
$DrDbSg = terraform -chdir=infra/dr output -raw dr_database_security_group_id
$DrAsg = terraform -chdir=infra/dr output -raw dr_asg_name
$DrAlb = terraform -chdir=infra/dr output -json dr_alb | ConvertFrom-Json

aws ec2 describe-images --region $DrRegion --owners self --filters 'Name=state,Values=available' 'Name=tag:BackupPolicy,Values=petclinic-daily-ami' 'Name=tag:Environment,Values=DR' --query 'reverse(sort_by(Images,&CreationDate))[].{AMI:ImageId,Architecture:Architecture,Created:CreationDate}' --output table
aws rds describe-db-snapshots --region $DrRegion --query 'DBSnapshots[?Status==`available`].{Snapshot:DBSnapshotIdentifier,DB:DBInstanceIdentifier,Created:SnapshotCreateTime}' --output table
aws secretsmanager describe-secret --region $DrRegion --secret-id 'petclinic-dev/database/application' --query '{ARN:ARN,PrimaryRegion:PrimaryRegion}' --output table
```

Confirm the AMI is available and compatible with the launch template instance type. Choose a tested Canada image when possible. If the standby stack is missing, run **GitHub Actions  Petclinic DR Standby** and apply the reviewed plan first. Capture the recovery point's source timestamp before restoring so you can estimate potential data loss.

## 2. Restore the Canada database

If the Canada database already exists, verify its status, VPC, subnet group, and security group. For a new restore, select the Canada snapshot and choose a fresh DB instance identifier.

```powershell
$DrSnapshot = '<available snapshot identifier in Canada Central>'
$restoreArgs = @(
  'rds', 'restore-db-instance-from-db-snapshot',
  '--region', $DrRegion,
  '--db-instance-identifier', $DrDb,
  '--db-snapshot-identifier', $DrSnapshot,
  '--db-subnet-group-name', $DrDbSubnetGroup,
  '--vpc-security-group-ids', $DrDbSg,
  '--no-publicly-accessible'
)
aws @restoreArgs
aws rds wait db-instance-available --region $DrRegion --db-instance-identifier $DrDb
aws rds describe-db-instances --region $DrRegion --db-instance-identifier $DrDb --query 'DBInstances[0].{Status:DBInstanceStatus,Endpoint:Endpoint.Address,Port:Endpoint.Port,Private:!PubliclyAccessible,SubnetGroup:DBSubnetGroup.DBSubnetGroupName}' --output table
```

Use the restored DB's Canada endpoint. From a trusted SSM-managed host in the DR app subnet with the application security group, test a PostgreSQL login using the replica app secret. For example, with `DR_DB_ENDPOINT`, `DR_APP_USER`, and `RDS_CA_BUNDLE` set on that host:

```bash
psql "host=$DR_DB_ENDPOINT port=5432 dbname=petclinic_lab user=$DR_APP_USER sslmode=verify-full sslrootcert=$RDS_CA_BUNDLE" -W -c 'SELECT count(*) FROM public.vets;'
```

Enter the password interactively. A snapshot restores the app user's password as of the recovery point. If the replica secret was rotated afterward, reconcile the restored app login and a Canada application secret before activation. The EC2 instance role reads the Canada secret, and the launch template supplies the Canada JDBC URL.

[AWS RDS snapshot restore](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_RestoreFromSnapshot.html) � [Secrets Manager replication](https://docs.aws.amazon.com/secretsmanager/latest/userguide/replicate-secrets.html) � [Petclinic startup](../infra/modules/ASG/petclinic-db-env.py)

## 3. Activate the Canada application

Fence Ohio writers and background jobs before allowing production writes in Canada. For a read-only lab drill, use the vets page for the public smoke test. Set `dr_db_instance_identifier` and `dr_application_secret_arn` in [the activation inputs](../infra/dr/dr-activation.tfvars) to the restored DB identifier and the **Canada** application secret ARN. Use the ARN in Terraform. Store the credential values in Secrets Manager.

### GitHub Actions trigger

1. Open **Actions  Petclinic DR Activate  Run workflow** on `main`.
2. Enter `desired_capacity`. Use `1` for the drill. Optionally supply a tested Canada `ami_id`. Clear `apply` to preview.
3. Review the plan, then approve the `petclinic-dr-apply` environment when prompted. The workflow waits for the requested healthy Canada targets.
4. Start with the DR ASG at zero for a launch-template or DB configuration change. An already-active ASG can accept a plan that changes only its desired capacity.

A later activation test generated a valid plan and stopped at the standby guard because the live ASG was already running and the plan also changed the launch template. [Guarded activation attempt](https://github.com/mreddi8997/aws-delivery-platform/actions/runs/49020307762)

### Terraform CLI activation used in the drill

With the same Canada backend initialized, set the desired test capacity and supply a known Canada AMI if pinning it. Review the plan before applying.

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

Keep the saved plan private. If an instance was already running on the old template, arrange for the ASG to launch a fresh instance on the updated default template. A manual increase in desired capacity uses the template version and settings that exist at launch time.

### Verify readiness before starting the drill

```powershell
$DrAlb = terraform -chdir=infra/dr output -json dr_alb | ConvertFrom-Json
aws elbv2 describe-target-health --region $DrRegion --target-group-arn $DrAlb.target_group_arn --query 'TargetHealthDescriptions[].{Instance:Target.Id,State:TargetHealth.State}' --output table
curl.exe --fail --silent --show-error --output NUL --write-out 'Canada ALB HTTP %{http_code}\n' "http://$($DrAlb.dns_name)/vets.html"
```

Confirm at least one correct Canada target is healthy, the app uses the restored Canada DB, and the regional application check passes. Use HTTPS in these requests if the deployment has a Canada ACM certificate and HTTPS listener.

## 4. Trigger and verify the failover drill

For the lab DNS setup, use two failover A aliases with the same hostname. Set the Ohio ALB to **Primary** and the Canada ALB to **Secondary**. Attach a public HTTP health check to each regional ALB DNS name and enable **Evaluate target health** on both records. The Ohio probe requests `/` and the Canada probe requests `/vets.html`.

In CloudWatch `us-east-1`, use `AWS/Route53  HealthCheckStatus` for both health check IDs with one-minute periods. The deployed alarm uses the following metric math expression. Set the threshold to `>= 1` with two of three datapoints.

```text
IF((FILL(ohio, -1) == 0) AND (FILL(canada, -1) == 1), 1, 0)
```

For the controlled lab drill, scale the Ohio application ASG to zero **after Canada is ready**. Auto Scaling handles instance termination. Leave the Ohio database intact.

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

Both Route 53 aliases use a regional application health check and evaluate ALB target health. The alarm enters `ALARM` when Ohio's app check is unhealthy and Canada's is healthy in two of three one-minute evaluations. Record the DNS and public HTTP results separately from the alarm because their timing can differ.

Record the incident start, source recovery-point time, Canada readiness time, first Canada DNS answer, and first successful public request. Calculate RTO from measured start and recovery timestamps. Use the source recovery point to estimate RPO.

[Route 53 failover record selection](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/health-checks-how-route-53-chooses-records.html) � [CloudWatch health-check metrics](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/monitoring-cloudwatch.html)

## 5. Fail back only after synchronization and validation

Canada is the authoritative writer once it accepts new writes. Keep Ohio writers fenced as Ohio comes back.

1. Hold public DNS on Canada while rebuilding Ohio. In this lab, a strict hold uses a **temporary Canada-only alias**. The normal failover pair prefers Ohio when it becomes healthy and returns Ohio if both records are unhealthy. Preserve both record definitions and use a single change batch when replacing them.
2. For this snapshot-based lab, pause Canada writes, drain transactions, copy a final Canada snapshot, and restore Ohio from it. For a replica-based deployment, create a new Ohio replica from the promoted Canada writer. At cutover, pause Canada writes, confirm Ohio replayed the final writes, and promote the Ohio replica.
3. Test the new Ohio database and application through the regional ALB. After sign-off, restore the Ohio Primary and Canada Secondary records. Keep Canada writers fenced while cached DNS answers and connections drain.

For an **approval-controlled failback**, ARC Region switch can place a **Manual Approval** block before the routing-control step. Use a separate routing control for each region and an assertion rule that keeps at least one control on. A strict ARC-only switch uses the ARC checks on the DNS aliases, with app health validated before approval. Use a Graceful execution so the approval block applies. The demonstrated lab uses Route 53 health-based failover and the CloudWatch condition alarm.

[AWS Route 53 transactional changes](https://docs.aws.amazon.com/Route53/latest/APIReference/API_ChangeResourceRecordSets.html) � [RDS PostgreSQL replica promotion](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PostgreSQL.Replication.ReadReplicas.html) � [ARC Manual Approval](https://docs.aws.amazon.com/r53recovery/latest/dg/manual-approval-block.html)
