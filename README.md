# Petclinic on AWS | Cross-Region Disaster Recovery

I built and tested a **pilot-light disaster recovery setup** for Spring Petclinic. Ohio serves the application normally. Canada Central keeps the network, load balancer, and Auto Scaling configuration ready. During recovery, I restored PostgreSQL from a copied snapshot, started Petclinic from a Canada AMI, and verified that Route 53 moved the public hostname to Canada.

**The drill succeeded.** Ohio's Auto Scaling group reached zero instances. Route 53 returned the Canada ALB addresses, the Canada target passed its health checks, and the public `/vets.html` page returned **HTTP 200**.

[Read the DR runbook](docs/dr-runbook.md) � [See the drill evidence](docs/dr-drill-evidence.md) � [See the original delivery project](DELIVERY.md)

## Architecture

```mermaid
flowchart TB
  DNS["Route 53 public failover aliases"]
  subgraph Ohio["Ohio � us-east-2"]
    OALB["Application Load Balancer"] --> OASG["EC2 Auto Scaling"]
    OASG --> ODB["RDS PostgreSQL"]
  end
  subgraph Canada["Canada Central � ca-central-1"]
    CALB["Application Load Balancer"] --> CASG["EC2 Auto Scaling"]
    CASG --> CDB["Restored RDS PostgreSQL"]
  end
  DNS -->|Primary| OALB
  DNS -->|Secondary| CALB
```

| Component | What I configured |
| --- | --- |
| **Standby infrastructure** | Separate Terraform root and S3 state for Canada. The DR VPC spans two Availability Zones with public, private application, and isolated DB subnets. In standby the DR Auto Scaling group has desired capacity zero. |
| **Application and data recovery** | Canada AMI selection in Terraform, a PostgreSQL snapshot restore in the DR subnets, and a replica of the application secret. The launch template supplies the restored DB endpoint and Canada secret ARN at boot. |
| **Deployment** | GitHub Actions workflows for standby and activation. Plan and apply use separate AWS roles through GitHub OIDC. The jobs share the Canada state and verify the checksum of the saved plan before applying it. |
| **DNS** | Two Route 53 failover A aliases for `petclinic.simplylearn.store`. Each uses a regional application health check and evaluates its ALB target health. |
| **Alarm** | `Petclinic-DR-Failover-Condition` in CloudWatch `us-east-1`. It alarms when Ohio is unhealthy and Canada is healthy in two of three one-minute evaluations. Route 53 makes the DNS decision. |

[Canada Terraform root](infra/dr/) � [AWS ALB alias health behavior](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resource-record-sets-values-failover-alias.html)

## Recovery workflow

1. **Prepare Canada.** Verify the copied AMI, available database recovery point, and replica application secret.
2. **Restore and activate.** Restore the database and validate the app login. Apply the DR Terraform plan using the restored DB identifier, Canada secret ARN, and recovery ASG capacity.
3. **Verify failover.** Check the Canada ALB target and application locally to that region. In the drill, scale Ohio's application ASG to zero and compare Route 53's answer to the Canada ALB. Test the public endpoint.
4. **Control the return to Ohio.** Once Canada accepts writes, treat failback as a data migration. Hold public DNS on Canada during validation and approve the Ohio cutover after the final sync and application tests.

The successful standby deployment ran through GitHub Actions. I applied the Canada activation with Terraform CLI and verified the live DNS and HTTP result. See the [runbook's activation paths](docs/dr-runbook.md#3-activate-the-canada-application).

## Drill evidence

### Standby deployment

![Successful GitHub Actions run for the Canada standby plan and apply](docs/images/standby-workflow.jpg)

[GitHub Actions run 48990261893](https://github.com/mreddi8997/aws-delivery-platform/actions/runs/48990261893)

### Live failover and alarm

![Drill evidence showing that Route 53 answered with Canada, Ohio had zero instances, and the public app returned HTTP 200](docs/images/failover-verification.jpg)

![CloudWatch alarm evidence showing the Ohio unhealthy and Canada healthy condition](docs/images/failover-alarm.jpg)

The two AWS visuals are captures of rendered evidence from live AWS CLI results. The [drill evidence notes](docs/dr-drill-evidence.md) identify the checks and recorded results.

## Recovery scope

This lab uses **snapshot-based recovery**. Data recovery depends on the newest usable Canada snapshot. RDS restore, EC2 startup, health checks, and DNS cutover all contribute to recovery time. The drill demonstrates a successful traffic shift and application response. The measured data-loss window and end-to-end recovery time are separate exercise outcomes.

The application is based on [Spring Petclinic](https://github.com/spring-projects/spring-petclinic). See [LICENSE.txt](LICENSE.txt) and the [original delivery project](DELIVERY.md) for application and release-pipeline details.
