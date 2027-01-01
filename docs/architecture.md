# Architecture: Student Records Web Application on AWS

This document specifies the production-shaped two-tier deployment defined in [terraform/](../terraform/) for the **Student Records** web application. It builds directly on the network and IAM design from [`Lokesh848-code/CLOUD_2`](https://github.com/Lokesh848-code/CLOUD_2) and extends it with Terraform IaC, Auto Scaling, Multi-AZ RDS backups, private observability endpoints, CloudWatch monitoring, SNS alerting, and operational runbooks.

> **Deployment status:** Not deployed. No `terraform apply` was run and no AWS resources were created.

---

## 1. Architecture Diagram

```mermaid
flowchart TB
    Users(["Internet Users"])
    Operator(["Operator Workstation"])

    subgraph AWS["AWS Region (default: us-east-1)"]
        subgraph VPC["VPC: student-records-vpc (10.0.0.0/16)"]
            IGW["Internet Gateway\nstudent-records-igw"]

            subgraph AZA["Availability Zone A"]
                PubA["Public Subnet A\n10.0.1.0/24\nstudent-records-alb"]
                AppA["Private App Subnet A\n10.0.11.0/24\nASG EC2 (no public IP)"]
                DBA["Private DB Subnet A\n10.0.21.0/24\nRDS Primary"]
            end

            subgraph AZB["Availability Zone B"]
                PubB["Public Subnet B\n10.0.2.0/24\nstudent-records-alb"]
                AppB["Private App Subnet B\n10.0.12.0/24\nASG EC2 (no public IP)"]
                DBB["Private DB Subnet B\n10.0.22.0/24\nRDS Standby"]
            end

            VPCE["6 Interface VPC Endpoints\nstudent-records-vpce-sg\n(secretsmanager, ssm, ssmmessages,\nec2messages, logs, monitoring)"]
            S3EP["S3 Gateway Endpoint\nstudent-records-vpce-s3\n(AL2023 dnf repos)"]
        end

        SM["AWS Secrets Manager\nstudent-records/db-app-user\n+ RDS Master Secret"]
        SSM["AWS Systems Manager\nSession Manager"]
        CW["CloudWatch Logs & Metrics\n/student-records/app\nstudent-records-overview"]
        SNS["SNS Topic\nstudent-records-alerts\n(email alerts)"]
        S3Repo["Regional AL2023 & CW Agent\nS3 Buckets (read-only)"]
    end

    Users -->|"HTTPS 443"| IGW
    IGW --> PubA
    IGW --> PubB
    PubA -->|"HTTP 8080"| AppA
    PubB -->|"HTTP 8080"| AppB
    AppA -->|"TLS/TCP 5432"| DBA
    AppB -->|"TLS/TCP 5432"| DBA
    DBA -.->|"Multi-AZ sync"| DBB
    AppA -->|"HTTPS 443"| VPCE
    AppB -->|"HTTPS 443"| VPCE
    AppA -->|"HTTPS 443 (prefix list)"| S3EP
    AppB -->|"HTTPS 443 (prefix list)"| S3EP
    S3EP -->|"Private AWS path"| S3Repo
    VPCE -->|"PrivateLink"| SM
    VPCE -->|"PrivateLink"| SSM
    VPCE -->|"PrivateLink"| CW
    CW -->|"7 alarms"| SNS
    DBA -.->|"PostgreSQL logs"| CW
    Operator -->|"IAM auth (no SSH)"| SSM
```

*(Note: RDS Primary can reside in either AZ A or AZ B and automatically fails over to the standby on AZ loss.)*

---

## 2. Network & CIDR Allocation

One dedicated VPC (`10.0.0.0/16`, DNS support and hostnames enabled) spans 2 Availability Zones. Each subnet is a `/24` (251 usable IPs after AWS reserves 5). Gaps between subnet tiers preserve space to add a third AZ without renumbering.

| Subnet Name | Tier | AZ | CIDR | Resources |
| --- | --- | --- | --- | --- |
| `student-records-public-a` | Public | `<region>a` | `10.0.1.0/24` | `student-records-alb` |
| `student-records-public-b` | Public | `<region>b` | `10.0.2.0/24` | `student-records-alb` |
| `student-records-private-app-a` | Private App | `<region>a` | `10.0.11.0/24` | ASG EC2 instances, Interface VPC endpoint ENIs |
| `student-records-private-app-b` | Private App | `<region>b` | `10.0.12.0/24` | ASG EC2 instances, Interface VPC endpoint ENIs |
| `student-records-private-db-a` | Private DB | `<region>a` | `10.0.21.0/24` | RDS PostgreSQL primary/standby |
| `student-records-private-db-b` | Private DB | `<region>b` | `10.0.22.0/24` | RDS PostgreSQL primary/standby |

### Route Tables (No NAT Gateway)

| Route Table | Attached Subnets | Routes |
| --- | --- | --- |
| `student-records-public-rt` | `public-a`, `public-b` | `10.0.0.0/16` → `local`, `0.0.0.0/0` → `student-records-igw` |
| `student-records-private-app-rt` | `private-app-a`, `private-app-b` | `10.0.0.0/16` → `local`, S3 prefix list → `student-records-vpce-s3` (auto-added) |
| `student-records-private-db-rt` | `private-db-a`, `private-db-b` | `10.0.0.0/16` → `local` only |

---

## 3. VPC Endpoints (Private Access Without Internet)

EC2 instances have **no public IP** and **no NAT gateway**. These 7 endpoints cover every outbound call needed to boot, install packages, accept SSM sessions, read secrets, and ship logs and metrics:

| Endpoint Name | Type | Service | Why It Is Required |
| --- | --- | --- | --- |
| `student-records-vpce-s3` | Gateway (free) | `com.amazonaws.<region>.s3` | Lets `dnf` install `python3-boto3`, `python3-psycopg2`, and `amazon-cloudwatch-agent` from regional AL2023 S3 repos |
| `student-records-vpce-secretsmanager` | Interface | `com.amazonaws.<region>.secretsmanager` | Lets the app fetch `student-records/db-app-user` (`AWSCURRENT`); protected by endpoint policy |
| `student-records-vpce-ssm` | Interface | `com.amazonaws.<region>.ssm` | SSM Agent registration and heartbeat |
| `student-records-vpce-ssmmessages` | Interface | `com.amazonaws.<region>.ssmmessages` | Session Manager control/data channels and RDS port forwarding |
| `student-records-vpce-ec2messages` | Interface | `com.amazonaws.<region>.ec2messages` | Legacy SSM Agent message channel |
| `student-records-vpce-logs` | Interface | `com.amazonaws.<region>.logs` | CloudWatch Agent ships `/var/log/student-records/app.log` to `/student-records/app` |
| `student-records-vpce-monitoring` | Interface | `com.amazonaws.<region>.monitoring` | CloudWatch Agent publishes `mem_used_percent` and `disk_used_percent` to `StudentRecords/App` |

### Why No `kms` Endpoint?
Secrets Manager and RDS use AWS-managed KMS encryption server-side. EC2 instances never call KMS directly when calling `secretsmanager:GetSecretValue`, so a separate `kms` interface endpoint is not needed.

---

## 4. Security Groups

All rules use standalone `aws_vpc_security_group_ingress_rule` / `aws_vpc_security_group_egress_rule` resources. Security groups are stateful; **no SSH port (`22`) exists anywhere**.

| Security Group | Direction | Protocol / Port | Source / Destination | Purpose |
| --- | --- | --- | --- | --- |
| `student-records-alb-sg` | Inbound | TCP `443` | `0.0.0.0/0` | HTTPS from internet users |
| `student-records-alb-sg` | Outbound | TCP `8080` | `student-records-app-sg` | Forward requests to app tier |
| `student-records-app-sg` | Inbound | TCP `8080` | `student-records-alb-sg` | Accept traffic from ALB only |
| `student-records-app-sg` | Outbound | TCP `5432` | `student-records-db-sg` | Connect to RDS PostgreSQL |
| `student-records-app-sg` | Outbound | TCP `443` | `student-records-vpce-sg` | Reach the 6 interface VPC endpoints |
| `student-records-app-sg` | Outbound | TCP `443` | S3 managed prefix list | Reach AL2023 repos via S3 Gateway Endpoint |
| `student-records-db-sg` | Inbound | TCP `5432` | `student-records-app-sg` | Accept PostgreSQL from app tier only |
| `student-records-db-sg` | Outbound | *(none)* | *(none)* | RDS never initiates outbound connections |
| `student-records-vpce-sg` | Inbound | TCP `443` | `student-records-app-sg` | Accept PrivateLink HTTPS from app tier only |
| `student-records-vpce-sg` | Outbound | *(none)* | *(none)* | Endpoints only reply to inbound requests |

---

## 5. IAM & Secrets Flow

| IAM Resource | Attached To | Scope |
| --- | --- | --- |
| `student-records-app-role` (`student-records-app-policy`) | EC2 instances via `student-records-app-profile` | `secretsmanager:GetSecretValue` on `student-records/db-app-user` (`AWSCURRENT` only); exact SSM/ssmmessages/ec2messages actions; `logs:CreateLogStream`/`DescribeLogStreams`/`PutLogEvents` on `/student-records/app` only (no `CreateLogGroup`); `cloudwatch:PutMetricData` restricted to `cloudwatch:namespace = "StudentRecords/App"` |
| `student-records-deployer-policy` | Operators / CI (**not** EC2) | `ssm:StartSession` on `App=student-records` instances with `SSM-SessionManagerRunShell` and `AWS-StartPortForwardingSessionToRemoteHost`; manage own sessions only; `ec2:Start/Stop/RebootInstances` on `App=student-records` instances; `iam:PassRole` only for `student-records-app-role` to `ec2.amazonaws.com` |
| Secrets Manager VPCE policy (`student-records-vpce-secretsmanager`) | VPC endpoint boundary | Second layer: allows **only** `student-records-app-role` to call `secretsmanager:GetSecretValue` (`AWSCURRENT`) on `student-records/db-app-user` |
| S3 VPCE policy (`student-records-vpce-s3`) | S3 Gateway Endpoint boundary | Read-only (`s3:GetObject`) to regional AL2023 repo and CloudWatch Agent buckets only |

### Why Some Statements Use `Resource: "*"`
No statement uses `Action: "*"`. AWS does not support resource-level ARNs for `ssm:UpdateInstanceInformation`, `ssmmessages:*Channel`, `ec2messages:*`, `ssm:DescribeSessions`/`GetConnectionStatus`/`DescribeInstanceProperties`, `ec2:DescribeInstances`, or `cloudwatch:PutMetricData` (which is restricted via the `cloudwatch:namespace` condition instead).

### Runtime Secret Handling (Zero Secrets in Terraform State or Git)
- **RDS master user (`rds_admin`):** `manage_master_user_password = true` tells RDS to generate and store the master password in an AWS-managed Secrets Manager secret (`rds_master_user_secret_arn` output). The web app **never** has permission to read it.
- **App DB user (`student_app`):** Terraform creates only the empty secret container `student-records/db-app-user`. The one-time step below populates it directly via AWS CLI without writing passwords into Terraform state or Git.

---

## 6. One-Time Database User Bootstrap (SSM Port Forwarding)

Because `student-records-app-role` and `student-records-vpce-secretsmanager` permanently block access to the RDS master secret, run this one-time setup from an **authorized operator workstation** (requires AWS CLI, Session Manager plugin, `psql`, and `jq`, plus temporary DBA/admin permission to read `rds_master_user_secret_arn` and write `student-records/db-app-user`).

1. **Pick a running app instance and grab Terraform outputs:**
   ```bash
   INSTANCE_ID=$(aws ec2 describe-instances \
     --filters "Name=tag:App,Values=student-records" "Name=instance-state-name,Values=running" \
     --query "Reservations[0].Instances[0].InstanceId" --output text)
   RDS_HOST=$(terraform -chdir=terraform output -raw rds_endpoint)
   MASTER_SECRET_ARN=$(terraform -chdir=terraform output -raw rds_master_user_secret_arn)
   APP_SECRET_ARN=$(terraform -chdir=terraform output -raw app_db_secret_arn)
   ```

2. **Open an SSM port-forwarding tunnel to RDS on local port `15432`** (leave running in terminal 1):
   ```bash
   aws ssm start-session \
     --target "$INSTANCE_ID" \
     --document-name AWS-StartPortForwardingSessionToRemoteHost \
     --parameters "{\"host\":[\"$RDS_HOST\"],\"portNumber\":[\"5432\"],\"localPortNumber\":[\"15432\"]}"
   ```

3. **Create the `students` table and limited `student_app` role** (in terminal 2):
   ```bash
   # Generate a strong random password for student_app (never logged or saved to disk)
   APP_PASSWORD=$(openssl rand -base64 24 | tr -d '/+=')

   # Fetch the RDS master password into memory only
   export PGPASSWORD=$(aws secretsmanager get-secret-value \
     --secret-id "$MASTER_SECRET_ARN" --query SecretString --output text | jq -r '.password')
   export PGSSLMODE=require

   psql -h 127.0.0.1 -p 15432 -U rds_admin -d student_records \
     -v app_password="$APP_PASSWORD" \
     -f app/db/init.sql

   unset PGPASSWORD
   ```

4. **Store `student_app` credentials in `student-records/db-app-user`:**
   ```bash
   SECRET_JSON=$(jq -n \
     --arg host "$RDS_HOST" \
     --arg dbname "student_records" \
     --arg username "student_app" \
     --arg password "$APP_PASSWORD" \
     '{host: $host, port: 5432, dbname: $dbname, username: $username, password: $password}')

   aws secretsmanager put-secret-value \
     --secret-id "$APP_SECRET_ARN" \
     --secret-string "$SECRET_JSON"

   unset APP_PASSWORD SECRET_JSON
   ```

5. **Confirm the app recovers to healthy:**
   Once the secret is populated, the running EC2 instances pass `GET /health` (`SELECT 1;`) on their next poll without needing a rebuild. Close the SSM tunnel with `Ctrl+C`.

---

## 7. Design Decisions & Trade-offs

| Decision | Why We Chose It | Trade-off |
| --- | --- | --- |
| **VPC endpoints instead of NAT gateway** | Eliminates internet egress from private subnets and saves NAT gateway hourly/data fees. | 6 interface endpoints × 2 AZs still have a real hourly AWS cost (~$0.01/hr each per AZ ≈ ~$86/month in `us-east-1`, higher than a single NAT gateway ~$32/month!). Good security/egress isolation, higher lab cost—worth stating honestly. |
| **S3 Gateway Endpoint + AL2023 default repos** | `python3-boto3`, `python3-psycopg2`, and `amazon-cloudwatch-agent` install cleanly over AWS's private network without PyPI or an extra artifact bucket. | Depends on AWS-managed AL2023 bucket names (`al2023-repos-<region>-de612dc2`); verify bucket names if deploying to a newer region. |
| **Flat Terraform layout (no nested modules)** | Keeps the capstone small, readable, and easy to explain during review. | Would be split into reusable modules only if managing many environments or accounts. |
| **SSM port forwarding for DB bootstrap** | App role and Secrets Manager VPCE policy never touch the RDS master secret. | Operator needs the AWS Session Manager plugin and `psql` locally. |
| **`/health` checks DB connectivity (`SELECT 1`)** | Matches Failure Scenario (1): an instance that cannot query RDS stops receiving user traffic. | If RDS fails globally, *all* targets turn unhealthy simultaneously and the ASG could try replacing healthy EC2 instances during a DB outage. Documented in the runbook; in larger systems split `/live` (liveness) vs `/ready` (readiness). |
| **Bounded pool (`maxconn=5`) + `db.t3.micro`** | With `max_size=4`, the app opens at most 20 connections, leaving plenty of room under `db.t3.micro`'s ~85 usable default connections. | If you raise `asg_max_size` sharply without RDS Proxy or pooling, connections can still exhaust. |
| **IMDSv2 required & no SSH** | Blocks SSRF credential theft and removes key management + port `22` exposure. | Requires the SSM Agent and 3 SSM endpoints to be healthy for debugging. |
| **AWS-managed KMS encryption** | Encrypts EBS, RDS, and Secrets Manager at rest with no extra `kms` VPC endpoint. | Less granular key rotation/policy control than a customer-managed KMS key (CMK). |
| **No HTTP port `80` listener** | Matches `CLOUD_2` scope strictly; all access is HTTPS `443` only. | Users typing `http://` won't be auto-redirected; add an optional HTTP→HTTPS 301 listener if desired. |

---

## 8. What Changed from `CLOUD_2`

| Area | `CLOUD_2` (Design Only) | This Capstone (`student-records-capstone`) |
| --- | --- | --- |
| **Delivery format** | Markdown + raw JSON IAM policies + sample snippet | Full Terraform IaC + runnable Python app + `systemd` + CloudWatch Agent + SQL init + runbook + backup doc |
| **VPC Endpoints** | 4 interface endpoints (`secretsmanager`, `ssm`, `ssmmessages`, `ec2messages`) | **6 interface endpoints** (added `logs`, `monitoring`) + **S3 Gateway Endpoint** for private AL2023 `dnf` installs |
| **Deployer IAM policy** | `arn:aws:ssm:<region>:<account>:document/SSM-SessionManagerRunShell` and `ssm:resourceTag/aws:ssmmessages:session-id` | Changed session condition key to `aws:ResourceTag/aws:ssmmessages:session-id`, and added `arn:aws:ssm:<region>::document/AWS-StartPortForwardingSessionToRemoteHost` for zero-secret-exposure DB bootstrap (kept `SSM-SessionManagerRunShell` with `${local.account_id}`) |
| **Compute & Resilience** | Concept of EC2 app servers | Launch Template (IMDSv2, encrypted gp3, AL2023 SSM param) + ASG (`min=2, max=4`, ELB health checks, rolling refresh, CPU scaling) |
| **Database** | Concept of RDS Multi-AZ | Defined with `manage_master_user_password = true`, `rds.force_ssl = 1`, slow query & connection logging, gp3 encryption, autoscaling cap, PITR, deletion protection, final snapshot |
| **Observability** | Out of scope | `/student-records/app` + RDS PostgreSQL log export, `student-records-overview` dashboard, SNS email topic, 7 alarms |

---

## 9. Known Limitations

- **Not deployed or tested live:** Terraform syntax, formatting, `tflint`, Mermaid rendering, and secret scans were run locally, but no live `terraform plan`, `apply`, `iam:SimulatePrincipalPolicy`, or boot test was executed.
- **No remote Terraform backend enabled by default:** `versions.tf` includes a commented S3 backend template (`use_lockfile = true`). Configure it before shared/team use.
- **No WAF, CloudTrail, VPC Flow Logs, or ALB access logs:** Omitted to stay within the small capstone scope ("no extra services").
- **No secret rotation Lambda:** `student_app` reads `AWSCURRENT` cleanly, ready for rotation, without adding a Lambda service.
- **No pre-baked AMI pipeline (Packer):** `user_data` installs packages from AL2023 S3 repos at boot; pre-baked AMIs would speed up scale-out and remove boot-time repo dependencies.
- **Estimated cost warning if deployed:** Although there is no NAT gateway, 6 interface endpoints across 2 AZs, Multi-AZ RDS, ALB, and 2+ EC2 instances **are not free-tier eligible** and cost roughly \$120–\$160/month in `us-east-1` depending on usage.
