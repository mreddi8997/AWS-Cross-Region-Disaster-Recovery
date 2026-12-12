# Petclinic DR drill evidence

The drill used a restored PostgreSQL snapshot and a Canada Central EC2 Auto Scaling group. The public hostname was `petclinic.simplylearn.store`.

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
