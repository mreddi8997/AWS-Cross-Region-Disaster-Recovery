# Petclinic on AWS | Cross-Region Disaster Recovery

This project demonstrates a **pilot-light recovery strategy** for Spring Petclinic across Ohio and Canada Central. The read-replica design keeps PostgreSQL data replicating to Canada while the DR application ASG is at zero. During recovery, the operator promotes Canada to a writable database, deploys the application from a Canada AMI, and verifies the Route 53 cutover.

**Verified drill.** I recovered Petclinic in Canada from an RDS snapshot, scaled Ohio's ASG to zero, and verified that Route 53 answered with Canada ALB addresses and the public `/vets.html` page returned **HTTP 200**. Read-replica promotion is the next validation for the design below.

[Read-replica runbook](docs/dr-runbook.md) · [Drill evidence and screenshot checklist](docs/dr-drill-evidence.md) · [Original delivery project](DELIVERY.md)

## AWS architecture

[![Petclinic pilot-light architecture across Ohio and Canada Central with VPCs, Route 53, RDS PostgreSQL replication, and GitHub OIDC](docs/petclinic-dr-architecture.svg)](docs/petclinic-dr-architecture.svg)

The diagram shows the **read-replica design**. Route 53 returns the selected regional ALB address. Clients connect to that ALB, which forwards requests to Petclinic on EC2. The app connects to PostgreSQL in the same VPC. The standby resources shown in Canada build on the infrastructure used in the snapshot drill. [AWS Architecture Icons](https://aws.amazon.com/architecture/icons/)

| Component | Role in recovery |
| --- | --- |
| **Regional VPCs** | Public ALB subnets, private app subnets, and isolated database subnets. The Canada VPC spans two Availability Zones, with NAT egress for SSM and Secrets Manager access. |
| **Compute and AMIs** | A Canada copy of the Petclinic AMI is ready to launch. Terraform sets the AMI, regional database endpoint, and application secret ARN in the launch template. The standby ASG starts at zero capacity. |
| **RDS PostgreSQL** | Ohio replicates asynchronously to a private Canada read replica in the proposed design. Promotion makes Canada the writer for the recovered app. |
| **Runtime access** | EC2 uses an IAM instance profile to retrieve the regional application secret. Regional KMS keys protect encrypted resources, and Systems Manager provides operator access to app instances. |
| **Deployment identity and state** | GitHub Actions uses OIDC and AWS STS to assume separate IAM roles for plan and apply. An approved apply uses the saved, checksum-verified plan. Canada state and plans are stored in private S3. |
| **DNS and monitoring** | Route 53 checks both regional endpoints and ALB target health. CloudWatch in `us-east-1` alarms when Ohio is unhealthy and Canada is healthy in two of three one-minute evaluations. |

**VPC peering is optional.** RDS sets up its own secure cross-Region replication channel. Each application connects to its local database, and operators can use Systems Manager in either region. Peering is relevant if you add a direct private connection between workloads in the two VPCs. [Amazon RDS cross-Region read replicas](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReadRepl.html)

[Canada Terraform root](infra/dr/) · [DR standby workflow](.github/workflows/terraform-petclinic-dr.yml) · [DR activation workflow](.github/workflows/terraform-petclinic-dr-activate.yml)

## Recover to Canada

1. **Prepare the pilot light.** Verify Canada has a healthy RDS read replica, a tested AMI, the application secret replica, and standby infrastructure.
2. **Promote the database.** Fence Ohio writes, check Canada replication, promote the replica, and verify that the app user can write.
3. **Activate Petclinic.** Use the promoted DB identifier and Canada secret to run the DR activation workflow. Verify the Canada ALB target and the regional app before checking public DNS.
4. **Fail back deliberately.** Rebuild Ohio from the Canada writer, hold traffic on Canada until Ohio is validated, and approve the return to Ohio.

The [runbook](docs/dr-runbook.md) contains the RDS promotion, activation, DNS confirmation, and failback commands.

## Pilot-light benefits and trade-offs

| Benefit | Trade-off |
| --- | --- |
| Continuous replication reduces the potential recovery gap compared with periodic snapshot copies. Promotion avoids a restore during the outage. | PostgreSQL cross-region replication is asynchronous. Lag and writes that never reached Canada can still cause data loss. |
| Running the DR app only during activation avoids maintaining a continuously running second app fleet. | The read replica, ALB, NAT gateways, and replication still incur costs. Cold app startup, promotion, and validation add recovery time. |
| Prebuilt networking, copied AMIs, and a repeatable Terraform workflow narrow the work during an incident. | Someone still needs to fence writes, approve the recovery, verify the app, and rebuild replication for failback. |

The drill demonstrates routing and application recovery. It records no measured replica-based RPO or RTO. [AWS Well-Architected DR strategies](https://docs.aws.amazon.com/wellarchitected/latest/framework/rel_planning_for_recovery_disaster_recovery.html)

## Verified drill evidence

![GitHub Actions plan and apply succeeded for Canada standby](docs/images/standby-workflow.jpg)

![Route 53 answered with the Canada ALB addresses and the public Petclinic page returned HTTP 200](docs/images/failover-verification.jpg)

![CloudWatch failover condition in ALARM during the drill](docs/images/failover-alarm.jpg)

The GitHub image is a standby workflow screenshot. The AWS images capture live CLI and HTTP results from the completed snapshot drill. The [evidence checklist](docs/dr-drill-evidence.md#screenshots-for-the-read-replica-drill) explains what to capture to demonstrate the proposed read-replica path.

The workload is based on [Spring Petclinic](https://github.com/spring-projects/spring-petclinic). See [LICENSE.txt](LICENSE.txt) and the [original delivery project](DELIVERY.md).
