# Student Records — Production-Shaped AWS Capstone

A portfolio-ready, operations-handed-over specification for deploying the **Student Records** two-tier web application on AWS using **Terraform**, building on the network and least-privilege IAM design from [`Lokesh848-code/CLOUD_2`](https://github.com/Lokesh848-code/CLOUD_2).

> **Not deployed:** No `terraform apply` was run and no AWS resources were created. Zero AWS cost was incurred.

---

## What It Covers

- **Infrastructure as Code ([terraform/](terraform/)):** 2-AZ VPC with public, private app, and private DB subnets (**no NAT gateway**), 6 Interface VPC endpoints + S3 Gateway Endpoint, HTTPS-only ALB, AL2023 Auto Scaling Group (no public IP, IMDSv2, SSM only, no SSH), Multi-AZ encrypted RDS PostgreSQL 16, Secrets Manager, and least-privilege IAM + security groups.
- **Application ([app/](app/)):** Small Python Student Records web app (HTML UI + JSON API + `/health`), `systemd` unit, CloudWatch Agent config, and one-time SQL script creating the limited `student_app` database user.
- **Backups & Recovery ([docs/backup-and-restore.md](docs/backup-and-restore.md)):** 7-day automated backups & PITR, deletion protection, final snapshot, RPO/RTO targets, and step-by-step restore + cutover procedures.
- **Monitoring & Alerting ([terraform/monitoring.tf](terraform/monitoring.tf)):** CloudWatch log groups (`/student-records/app` + RDS PostgreSQL logs), dashboard (`student-records-overview`), SNS email topic, and 7 alarms.
- **Operations Runbook ([docs/runbook.md](docs/runbook.md)):** Full alarm table plus step-by-step procedures for (1) unhealthy instances / 502–503 and (2) DB storage full / connections exhausted.
- **Architecture & Decisions ([docs/architecture.md](docs/architecture.md)):** Mermaid diagram, CIDR/SG/endpoint tables, IAM & secrets flow, SSM port-forwarding DB bootstrap steps, design trade-offs, delta from `CLOUD_2`, and known limitations.

---

## Repository Layout

| Path | Description |
| --- | --- |
| `terraform/` | Flat, readable Terraform configuration (AWS provider `~> 6.0`, Terraform `>= 1.6`) |
| `terraform/terraform.tfvars.example` | Placeholder input variables template (copy to gitignored `terraform.tfvars`) |
| `app/app.py` | Python Student Records app (stdlib HTTP + `psycopg2` pool + `boto3` Secrets Manager + `/health`) |
| `app/db/init.sql` | One-time SQL setup creating `students` table and DML-only `student_app` role |
| `app/student-records.service` | Hardened `systemd` service unit running as non-login `studentapp` user |
| `app/amazon-cloudwatch-agent.json` | Ships app logs and memory/disk metrics via private VPC endpoints |
| `docs/architecture.md` | Mermaid architecture diagram, design tables, DB bootstrap, `CLOUD_2` changes, limitations |
| `docs/backup-and-restore.md` | Retention period, RPO/RTO, PITR & snapshot restore procedures, Terraform drift notes |
| `docs/runbook.md` | 7-alarm reference table + Failure 1 & Failure 2 operational runbooks |
| `.gitignore` | Excludes `.terraform/`, state files, `*.tfvars`, keys, `.env*`, AWS creds, Python cache |

---

## Local Validation (Zero Cost, No AWS Account Needed)

```bash
# Formatting, init (no backend/credentials), and syntax/schema validation
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform init -backend=false
terraform -chdir=terraform validate

# Static linting
tflint --chdir=terraform --recursive

# Python syntax check on the app
python -m py_compile app/app.py
```

*(Never commit `terraform.tfvars`, `*.tfstate`, keys, or `.env` files.)*

---

## If You Ever Deploy It (Checklist)

1. Configure the commented S3 remote backend in [terraform/versions.tf](terraform/versions.tf).
2. Provision an ACM certificate in your chosen region (default `us-east-1`).
3. Copy `terraform/terraform.tfvars.example` → `terraform/terraform.tfvars` and fill in `acm_certificate_arn` and `alert_email`.
4. Run `terraform -chdir=terraform plan` and review the estimated AWS cost first (note: 6 interface VPC endpoints × 2 AZs + Multi-AZ RDS + ALB + EC2 are **not** free-tier eligible).
5. After `apply`, **confirm the SNS email subscription** sent to `alert_email`.
6. Run the **one-time DB user bootstrap** in [docs/architecture.md](docs/architecture.md#6-one-time-database-user-bootstrap-ssm-port-forwarding) using SSM port forwarding.
7. To tear down later: disable `alb_deletion_protection` and `db_deletion_protection` first, and ensure `db_final_snapshot_identifier` is unique if destroying a previously recreated DB.
