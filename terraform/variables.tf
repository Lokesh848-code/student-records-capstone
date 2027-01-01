variable "project_name" {
  description = "Short prefix used for naming and tagging all resources."
  type        = string
  default     = "student-records"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,24}$", var.project_name))
    error_message = "project_name must be lowercase letters, numbers, or hyphens (3-25 chars) and start with a letter."
  }
}

variable "environment" {
  description = "Deployment environment label (for example: prod, staging)."
  type        = string
  default     = "prod"

  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be one of: dev, staging, prod."
  }
}

variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-1"
}

variable "vpc_cidr" {
  description = "CIDR block for the application VPC."
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "vpc_cidr must be a valid IPv4 CIDR block."
  }
}

variable "acm_certificate_arn" {
  description = "ARN of an issued ACM TLS certificate in aws_region for the ALB HTTPS listener."
  type        = string

  validation {
    condition     = can(regex("^arn:aws:acm:[a-z0-9-]+:[0-9]{12}:certificate/[a-z0-9-]+$", var.acm_certificate_arn))
    error_message = "acm_certificate_arn must be a valid ACM certificate ARN."
  }
}

variable "alert_email" {
  description = "Email address subscribed to the SNS topic for CloudWatch alarms."
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alert_email))
    error_message = "alert_email must be a valid email address."
  }
}

variable "instance_type" {
  description = "EC2 instance type for the Student Records Auto Scaling Group."
  type        = string
  default     = "t3.micro"
}

variable "asg_min_size" {
  description = "Minimum number of EC2 instances in the Auto Scaling Group."
  type        = number
  default     = 2

  validation {
    condition     = var.asg_min_size >= 2
    error_message = "asg_min_size must be at least 2 for multi-AZ availability."
  }
}

variable "asg_desired_capacity" {
  description = "Desired number of EC2 instances in the Auto Scaling Group."
  type        = number
  default     = 2
}

variable "asg_max_size" {
  description = "Maximum number of EC2 instances in the Auto Scaling Group."
  type        = number
  default     = 4
}

variable "alb_deletion_protection" {
  description = "Enable deletion protection on the Application Load Balancer."
  type        = bool
  default     = true
}

variable "app_port" {
  description = "TCP port on which the Student Records web app listens on EC2 instances."
  type        = number
  default     = 8080

  validation {
    condition     = var.app_port >= 1024 && var.app_port <= 65535
    error_message = "app_port must be an unprivileged port between 1024 and 65535."
  }
}

variable "db_name" {
  description = "Initial PostgreSQL database name created on RDS."
  type        = string
  default     = "student_records"

  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{2,31}$", var.db_name))
    error_message = "db_name must start with a lowercase letter and contain only lowercase letters, numbers, or underscores."
  }
}

variable "db_master_username" {
  description = "RDS master administrator username (password is managed by RDS in Secrets Manager, never given to the app)."
  type        = string
  default     = "rds_admin"

  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{2,31}$", var.db_master_username))
    error_message = "db_master_username must start with a lowercase letter and contain only lowercase letters, numbers, or underscores."
  }
}

variable "db_engine_version" {
  description = "PostgreSQL engine version for RDS (major version lets AWS select the latest supported minor patch)."
  type        = string
  default     = "16"
}

variable "db_instance_class" {
  description = "RDS PostgreSQL instance class."
  type        = string
  default     = "db.t3.micro"
}

variable "db_allocated_storage" {
  description = "Initial RDS gp3 storage size in GiB."
  type        = number
  default     = 20

  validation {
    condition     = var.db_allocated_storage >= 20
    error_message = "db_allocated_storage must be at least 20 GiB."
  }
}

variable "db_max_allocated_storage" {
  description = "Upper limit in GiB for RDS storage autoscaling (0 disables autoscaling)."
  type        = number
  default     = 100
}

variable "db_backup_retention_period" {
  description = "Number of days to retain automated RDS backups and point-in-time recovery logs."
  type        = number
  default     = 7

  validation {
    condition     = var.db_backup_retention_period >= 7 && var.db_backup_retention_period <= 35
    error_message = "db_backup_retention_period must be between 7 and 35 days."
  }
}

variable "db_deletion_protection" {
  description = "Prevent accidental deletion of the RDS instance."
  type        = bool
  default     = true
}

variable "db_final_snapshot_identifier" {
  description = "Snapshot identifier created if the RDS instance is deleted."
  type        = string
  default     = "student-records-db-final-snapshot"
}

variable "db_connection_alarm_threshold" {
  description = "CloudWatch alarm threshold for RDS DatabaseConnections (roughly 70% of db.t3.micro ~85 usable default connections)."
  type        = number
  default     = 60
}

variable "db_free_storage_alarm_bytes" {
  description = "CloudWatch alarm threshold for RDS FreeStorageSpace in bytes (default 4 GiB = 20% of 20 GiB initial storage)."
  type        = number
  default     = 4294967296
}

variable "log_retention_days" {
  description = "Retention period in days for application and RDS CloudWatch log groups."
  type        = number
  default     = 14

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365], var.log_retention_days)
    error_message = "log_retention_days must be a valid CloudWatch Logs retention value."
  }
}

variable "secret_recovery_window_days" {
  description = "Recovery window in days before a deleted app DB secret is permanently removed."
  type        = number
  default     = 7

  validation {
    condition     = var.secret_recovery_window_days >= 7 && var.secret_recovery_window_days <= 30
    error_message = "secret_recovery_window_days must be between 7 and 30 days."
  }
}
