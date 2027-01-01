# Secret container ONLY — no password or aws_secretsmanager_secret_version is
# managed by Terraform so credentials never enter Git or Terraform state.
# Populate this secret once using the DB bootstrap procedure in docs/architecture.md.

resource "aws_secretsmanager_secret" "db_app_user" {
  name                    = local.app_secret_name
  description             = "Credentials for the limited PostgreSQL app user (student_app) used by Student Records EC2 instances."
  recovery_window_in_days = var.secret_recovery_window_days

  tags = {
    Name = "${var.project_name}-db-app-user"
  }
}
