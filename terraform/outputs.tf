output "vpc_id" {
  description = "ID of the Student Records VPC."
  value       = aws_vpc.this.id
}

output "alb_dns_name" {
  description = "Public DNS name of the Application Load Balancer."
  value       = aws_lb.app.dns_name
}

output "target_group_arn" {
  description = "ARN of the ALB target group."
  value       = aws_lb_target_group.app.arn
}

output "asg_name" {
  description = "Name of the EC2 Auto Scaling Group."
  value       = aws_autoscaling_group.app.name
}

output "rds_identifier" {
  description = "RDS PostgreSQL DB instance identifier."
  value       = aws_db_instance.postgres.identifier
}

output "rds_endpoint" {
  description = "RDS PostgreSQL endpoint address (private VPC only)."
  value       = aws_db_instance.postgres.address
}

output "rds_port" {
  description = "RDS PostgreSQL port."
  value       = aws_db_instance.postgres.port
}

output "rds_master_user_secret_arn" {
  description = "ARN of the RDS-managed master user secret (for one-time DB bootstrap only; never given to the app)."
  value       = try(aws_db_instance.postgres.master_user_secret[0].secret_arn, null)
}

output "app_db_secret_arn" {
  description = "ARN of the Secrets Manager secret for the limited student_app database user."
  value       = aws_secretsmanager_secret.db_app_user.arn
}

output "app_iam_role_arn" {
  description = "ARN of the EC2 application IAM role."
  value       = aws_iam_role.app.arn
}

output "deployer_policy_arn" {
  description = "ARN of the standalone operator/deployer IAM policy (attach to humans/CI, not EC2)."
  value       = aws_iam_policy.deployer.arn
}

output "app_log_group_name" {
  description = "CloudWatch log group name for application logs."
  value       = aws_cloudwatch_log_group.app.name
}

output "rds_log_group_name" {
  description = "CloudWatch log group name for RDS PostgreSQL logs."
  value       = aws_cloudwatch_log_group.rds_postgresql.name
}

output "sns_alerts_topic_arn" {
  description = "ARN of the SNS topic receiving CloudWatch alarm notifications."
  value       = aws_sns_topic.alerts.arn
}

output "cloudwatch_dashboard_name" {
  description = "Name of the CloudWatch operations dashboard."
  value       = aws_cloudwatch_dashboard.overview.dashboard_name
}

output "interface_vpc_endpoint_ids" {
  description = "Map of interface VPC endpoint service names to endpoint IDs."
  value       = { for k, v in aws_vpc_endpoint.interface : k => v.id }
}

output "s3_gateway_endpoint_id" {
  description = "ID of the S3 Gateway Endpoint used by AL2023 dnf."
  value       = aws_vpc_endpoint.s3.id
}
