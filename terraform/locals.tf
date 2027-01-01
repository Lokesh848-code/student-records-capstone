data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  azs = {
    a = data.aws_availability_zones.available.names[0]
    b = data.aws_availability_zones.available.names[1]
  }

  # Preserves the exact CIDR plan from CLOUD_2 (gaps allow adding a 3rd AZ without renumbering).
  public_subnet_cidrs = {
    a = "10.0.1.0/24"
    b = "10.0.2.0/24"
  }

  private_app_subnet_cidrs = {
    a = "10.0.11.0/24"
    b = "10.0.12.0/24"
  }

  private_db_subnet_cidrs = {
    a = "10.0.21.0/24"
    b = "10.0.22.0/24"
  }

  app_secret_name      = "${var.project_name}/db-app-user"
  app_log_group_name   = "/${var.project_name}/app"
  rds_identifier       = "${var.project_name}-db"
  rds_log_group_name   = "/aws/rds/instance/${local.rds_identifier}/postgresql"
  cloudwatch_namespace = "StudentRecords/App"

  # Interface VPC endpoints needed for private boot, SSM, Secrets Manager, CloudWatch Logs & Metrics.
  interface_endpoints = toset([
    "secretsmanager",
    "ssm",
    "ssmmessages",
    "ec2messages",
    "logs",
    "monitoring",
  ])
}
