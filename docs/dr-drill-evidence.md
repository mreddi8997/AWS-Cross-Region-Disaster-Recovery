# Petclinic DR drill evidence

The completed drill used a restored PostgreSQL snapshot and a Canada Central EC2 Auto Scaling group. The public hostname was `petclinic.simplylearn.store`. The replica-based architecture and checklist below describe the next drill.

## Workflow and live checks

| Evidence | Observed result |
| --- | --- |
| Standby deployment | The GitHub Actions plan and apply both succeeded. |
| Canada activation | Terraform CLI updated the launch template and EC2 secret-read policy. The Canada instance used the restored database endpoint and retrieved the application secret replica. |
| Simulated Ohio outage | Ohio's application ASG was at desired capacity `0` with zero instances. |
| Canada readiness | The Canada target group reported one healthy target. |
| DNS cutover | Route 53 returned the same A addresses as the Canada ALB. |
| Public application | `/vets.html` returned HTTP `200` through the public hostname. |
| Alarm | `Petclinic-DR-Failover-Condition` was in `ALARM` in `us-east-1` during the drill. |

![GitHub Actions standby plan and apply succeeded](images/standby-workflow.jpg)

[Successful standby run](https://github.com/mreddi8997/aws-delivery-platform/actions/runs/48990261893) � [Activation attempt that stopped at the standby guard](https://github.com/mreddi8997/aws-delivery-platform/actions/runs/49020307762)

## AWS results

The following captures reproduce the live AWS CLI and HTTP observations for the drill. The timestamps are in UTC. The two sources for the DNS comparison were Route 53's `TestDNSAnswer` and resolution of the Canada ALB hostname.

![Live Route 53 and HTTP verification of the Canada cutover](images/failover-verification.jpg)

![Live CloudWatch failover condition and alarm state](images/failover-alarm.jpg)

During the drill Canada briefly went to zero capacity. While both regions were unhealthy, Route 53 returned Ohio and the public application returned `503`. After Canada's target recovered and passed the regional checks, the DNS answer changed to Canada and the public page returned `200`. This demonstrated the both-unhealthy fallback and the health-gated switch.

The captures establish the DNS and application result. The drill record contains no measured end-to-end RTO or RPO.

[Reproduce the checks](dr-runbook.md#4-trigger-and-verify-the-failover-drill)

## Screenshots for the read-replica drill

| Capture | What it proves |
| --- | --- |
| **RDS Databases in Canada before the drill** | The instance has the Replica role and shows the Ohio PostgreSQL source. Pair this with a CloudWatch `ReplicaLag` chart covering the cutover window. |
| **RDS promotion event and SQL result** | The same Canada DB is available after promotion, the source is empty, and `pg_is_in_recovery()` returns false. Include a successful application-role write test on a disposable lab record. |
| **GitHub activation run and target health** | The plan and approved apply used the promoted DB. The Canada ASG launched the desired capacity, and the ALB shows healthy targets. |
| **Route 53 DNS test and public app response** | The public hostname's answer matches the Canada ALB after Ohio scales to zero, and `/vets.html` succeeds. Capture both checks close together. |
| **CloudWatch alarm transition** | The alarm detected Ohio unhealthy and Canada healthy during the drill. The DNS and HTTP checks above establish the traffic result. |
| **Optional ARC approval** | If the ARC design is deployed, a plan paused for approval and the controls show the approved region On after the switch. |

For a portfolio, lead with **replica and promotion**, **healthy Canada targets**, and **DNS plus public HTTP**. Capture timestamps for a measured RTO and RPO assessment, and crop account details and credential fields before publishing.
