# Backup & Restore Guide: Student Records RDS

This document covers backup controls, recovery objectives, and step-by-step restore procedures for the PostgreSQL database `student-records-db` defined in [terraform/rds.tf](../terraform/rds.tf).

> **Deployment status:** Not deployed. Restore steps are written against exact Terraform resource names and have not been executed against a live AWS account.

---

## 1. Configured Backup & Protection Controls

| Setting | Terraform Value | Purpose |
| --- | --- | --- |
| **Multi-AZ** | `multi_az = true` | Synchronous standby in a second AZ for automatic failover on AZ outage |
| **Automated backups / PITR** | `backup_retention_period = 7` | Daily snapshots + continuous 5-minute transaction log backups for point-in-time recovery (configurable 7–35 days) |
| **Backup window** | `03:00-04:00` UTC | Low-traffic window for daily automated snapshots |
| **Maintenance window** | `sun:04:30-sun:05:30` UTC | Controlled window for minor patches (`apply_immediately = false`) |
| **Copy tags to snapshot** | `copy_tags_to_snapshot = true` | Preserves ownership/app tags on backups for auditing and billing |
| **Encryption at rest** | `storage_encrypted = true` | Encrypts DB storage, automated backups, and snapshots with AWS-managed KMS (`aws/rds`) |
| **Deletion protection** | `deletion_protection = true` | Blocks accidental `terraform destroy` or console deletion until explicitly disabled |
| **Final snapshot** | `skip_final_snapshot = false` / `final_snapshot_identifier = "student-records-db-final-snapshot"` | Forces a final snapshot if the DB instance is ever deleted intentionally |

*(Note: App EC2 instances are stateless and recreated from Launch Template `student-records-lt-*` + ASG `student-records-asg`; no EC2 EBS backups are required.)*

---

## 2. Retention Period, RPO, and RTO

| Failure Type | Recovery Mechanism | Retention | RPO (Max Data Loss) | RTO (Max Downtime) |
| --- | --- | --- | --- | --- |
| **Single AZ or primary host failure** | Automatic Multi-AZ failover to standby | N/A (live sync) | **~0 seconds** (synchronous replication) | **~1–2 minutes** (automatic DNS cutover + app reconnect) |
| **Accidental delete, bad migration, or corruption** | RDS Point-in-Time Recovery (PITR) to a new instance | **7 days** (variable `db_backup_retention_period`) | **≤ 5 minutes** (RDS archives transaction logs at least every 5 min) | **~15–30 minutes** (instance restore + secret host update + verification) |
| **Full instance deletion (> 7 days ago or intentional destroy)** | Restore from final snapshot `student-records-db-final-snapshot` or manual snapshot | Until manually deleted | **Up to 24 hours** (snapshot age) or **0** if final snapshot taken after traffic stops | **~15–30 minutes** |

*(Both RPO and RTO values above are realistic estimates based on AWS RDS PostgreSQL `db.t3.micro` behavior, not SLA guarantees measured in a live account.)*

---

## 3. Restore Procedures

RDS **never overwrites an existing instance in place**; restores always create a new DB instance, which you then verify and cut over to.

### Option A: Point-in-Time Recovery (PITR) — Most Common

Use this when bad writes or an accidental `DELETE`/`DROP` happened within the last 7 days.

1. **Check the latest restorable time:**
   ```bash
   aws rds describe-db-instances \
     --db-instance-identifier student-records-db \
     --query "DBInstances[0].LatestRestorableTime"
   ```

2. **Restore to a new instance just before the incident timestamp (UTC):**
   ```bash
   aws rds restore-db-instance-to-point-in-time \
     --source-db-instance-identifier student-records-db \
     --target-db-instance-identifier student-records-db-restored \
     --restore-time "2027-01-01T14:25:00Z" \
     --db-subnet-group-name student-records-db-subnet-group \
     --vpc-security-group-ids "$(aws ec2 describe-security-groups \
       --filters Name=group-name,Values=student-records-db-sg \
       --query 'SecurityGroups[0].GroupId' --output text)" \
     --db-parameter-group-name student-records-pg16-params \
     --db-instance-class db.t3.micro \
     --multi-az \
     --no-publicly-accessible \
     --copy-tags-to-snapshot
   ```
   *(Or replace `--restore-time` with `--use-latest-restorable-time` if recovering from a deletion/crash rather than bad SQL.)*

3. **Wait until the restored instance is available:**
   ```bash
   aws rds wait db-instance-available \
     --db-instance-identifier student-records-db-restored
   ```

### Option B: Restore from Final or Manual Snapshot

Use this when restoring from `student-records-db-final-snapshot` or a named snapshot taken before a schema migration.

```bash
aws rds restore-db-instance-from-db-snapshot \
  --db-instance-identifier student-records-db-restored \
  --db-snapshot-identifier student-records-db-final-snapshot \
  --db-subnet-group-name student-records-db-subnet-group \
  --vpc-security-group-ids "$(aws ec2 describe-security-groups \
    --filters Name=group-name,Values=student-records-db-sg \
    --query 'SecurityGroups[0].GroupId' --output text)" \
  --db-parameter-group-name student-records-pg16-params \
  --db-instance-class db.t3.micro \
  --multi-az \
  --no-publicly-accessible \
  --copy-tags-to-snapshot

aws rds wait db-instance-available \
  --db-instance-identifier student-records-db-restored
```

---

## 4. Cutover, Verification & Terraform Reconciliation

1. **Verify restored data BEFORE switching traffic:**
   Open an SSM port-forwarding tunnel (see [docs/architecture.md](architecture.md#6-one-time-database-user-bootstrap-ssm-port-forwarding)) pointing to the **restored** endpoint (`student-records-db-restored`) and run:
   ```sql
   SELECT COUNT(*), MAX(created_at) FROM students;
   ```
   Confirm the `student_app` role still exists with DML-only grants.

2. **Point the app secret (`student-records/db-app-user`) to the restored endpoint:**
   ```bash
   NEW_HOST=$(aws rds describe-db-instances \
     --db-instance-identifier student-records-db-restored \
     --query "DBInstances[0].Endpoint.Address" --output text)

   CURRENT=$(aws secretsmanager get-secret-value \
     --secret-id student-records/db-app-user \
     --version-stage AWSCURRENT --query SecretString --output text)

   UPDATED=$(echo "$CURRENT" | jq --arg h "$NEW_HOST" '.host = $h')

   aws secretsmanager put-secret-value \
     --secret-id student-records/db-app-user \
     --secret-string "$UPDATED"

   unset CURRENT UPDATED
   ```

3. **Roll the EC2 instances so connection pools pick up the new host immediately:**
   ```bash
   aws autoscaling start-instance-refresh \
     --auto-scaling-group-name student-records-asg \
     --preferences '{"MinHealthyPercentage":50}'
   ```

4. **Confirm recovery:**
   - Check `student-records-tg` shows all targets `healthy`.
   - Check `/health` returns `{"status": "ok", "db": "ok"}`.
   - Check CloudWatch dashboard `student-records-overview` shows 0 errors and green alarms.
   - Check `GET /api/students` returns expected records.

5. **Reconcile Terraform state (avoid drift!):**
   - If keeping `student-records-db-restored` permanently, rename the old instance to `student-records-db-old` (or delete it only after approval and disabling `deletion_protection`), rename `student-records-db-restored` back to `student-records-db` (keeping the identifier matching Terraform), then verify `terraform plan` shows no unexpected replacement.
   - Also remember: if you ever delete and recreate the RDS instance more than once, change `db_final_snapshot_identifier` so AWS does not reject a duplicate snapshot name.

6. **Backup hygiene:**
   - Never keep `student-records-db-old` running indefinitely (extra cost). Take a final snapshot and decommission once sign-off is complete.
   - Run a quarterly restore drill into an isolated non-prod VPC/account to verify backups are readable and RTO stays within target.
