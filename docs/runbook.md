# Operations Runbook: Student Records on AWS

This runbook covers alerting thresholds and step-by-step response procedures for the two most likely production failures. Every resource name matches [terraform/](../terraform/) exactly.

> **Deployment status:** Not deployed. Commands below are ready for operations handover but have not been run against a live AWS account.

**Quick references:**
- Dashboard: `student-records-overview`
- SNS Topic: `student-records-alerts`
- App Logs: `/student-records/app`
- RDS Logs: `/aws/rds/instance/student-records-db/postgresql`
- No SSH: connect with `aws ssm start-session --target <instance-id>`

---

## 1. CloudWatch Alarms Table

All 7 alarms notify SNS topic `student-records-alerts` (email subscription) on both `ALARM` and `OK` transitions.

| Alarm Name | Metric & Statistic | Threshold & Window | Why That Value | What To Do |
| --- | --- | --- | --- | --- |
| `student-records-alb-unhealthy-targets` | `AWS/ApplicationELB` `UnHealthyHostCount` (Maximum) | `>= 1` for `2 × 60s` (`treat_missing_data = breaching`) | With only 2 baseline instances (`asg_min_size = 2`), losing even 1 cuts capacity in half and removes AZ redundancy. Missing data is treated as breaching so lost telemetry never hides an outage. | Follow **Failure 1** below immediately. |
| `student-records-alb-5xx-errors` | `FILL(HTTPCode_Target_5XX_Count, 0) + FILL(HTTPCode_ELB_5XX_Count, 0)` (Sum) | `>= 5` for `2 × 60s` | Catches both app errors (`500`/`503`) and ALB-generated errors (`502`/`503`/`504`) while ignoring occasional single blips. | Follow **Failure 1** below; check `/student-records/app` and RDS logs to separate app vs DB errors. |
| `student-records-alb-response-time-p95` | `AWS/ApplicationELB` `TargetResponseTime` (`p95`) | `> 1.0s` for `3 × 60s` | Simple student CRUD queries should finish in <100 ms; p95 >1 s for 3 min signals slow SQL, CPU saturation, lock contention, or pool waiting. | Check RDS CPU/connections and slow query logs (`log_min_duration_statement = 1000ms`), plus app CPU/memory on `student-records-overview`. |
| `student-records-app-high-cpu` | `AWS/EC2` `CPUUtilization` per `student-records-asg` (Average) | `>= 80%` for `3 × 300s` (15 min) | Auto Scaling targets 60% average CPU, so sustained >= 80% for 15 min means scaling hit `asg_max_size` (`4`), is stuck, or instances are looping. | Inspect ASG activity, `DesiredCapacity` vs `MaxSize`, and app logs for retry storms. Raise `asg_max_size` if traffic is legitimate. |
| `student-records-db-high-cpu` | `AWS/RDS` `CPUUtilization` on `student-records-db` (Average) | `>= 80%` for `3 × 300s` (15 min) | Sustained high DB CPU drains `db.t3.micro` burst credits and spikes latency across every instance. | Inspect active queries in PostgreSQL (see Failure 2 diagnosis), look for missing indexes/table scans, and consider scaling instance class up if traffic grew permanently. |
| `student-records-db-low-free-storage` | `AWS/RDS` `FreeStorageSpace` on `student-records-db` (Average) | `< 4 GiB` (`4294967296` bytes) for `2 × 300s` (10 min) | 20% of the initial `20 GiB` gp3 volume leaves time to act before PostgreSQL enters `storage-full` read-only/frozen state (even if autoscaling to `100 GiB` lags or nears its cap). | Follow **Failure 2 (Storage)** below. |
| `student-records-db-high-connections` | `AWS/RDS` `DatabaseConnections` on `student-records-db` (Average) | `>= 60` for `2 × 60s` | `db.t3.micro` exposes ~85 usable default connections after RDS reserves OS memory. Alerting at 60 (~70%) leaves headroom for admin diagnostics before new requests fail with `too many clients`. | Follow **Failure 2 (Connections)** below. |

---

## 2. Failure 1: Application Instances Unhealthy — Users See 502 / 503

### Symptoms
- Users receive HTTP `502 Bad Gateway` or `503 Service Unavailable` from `student-records-alb`.
- `student-records-tg` shows 1 or more targets in `unhealthy` or `draining` state.
- Healthy instance count drops below `2` (or `0`, full outage).

### Alarms
- Primary: `student-records-alb-unhealthy-targets`
- Often accompanies: `student-records-alb-5xx-errors`, `student-records-alb-response-time-p95`

### Diagnosis Commands
1. **Check target health and exact failure reason:**
   ```bash
   TG_ARN=$(aws elbv2 describe-target-groups \
     --names student-records-tg \
     --query "TargetGroups[0].TargetGroupArn" --output text)

   aws elbv2 describe-target-health \
     --target-group-arn "$TG_ARN" \
     --query "TargetHealthDescriptions[].{Id:Target.Id,Port:Target.Port,State:TargetHealth.State,Reason:TargetHealth.Reason,Desc:TargetHealth.Description}" \
     --output table
   ```

2. **Check ASG capacity and recent scaling/replacement events:**
   ```bash
   aws autoscaling describe-auto-scaling-groups \
     --auto-scaling-group-names student-records-asg \
     --query "AutoScalingGroups[0].{Min:MinSize,Desired:DesiredCapacity,Max:MaxSize,Instances:Instances[].{Id:InstanceId,Health:HealthStatus,State:LifecycleState}}"

   aws autoscaling describe-scaling-activities \
     --auto-scaling-group-name student-records-asg \
     --max-items 10 \
     --query "Activities[].{Time:StartTime,Status:StatusCode,Cause:Cause}" --output table
   ```

3. **Check recent errors in CloudWatch Logs:**
   ```bash
   aws logs filter-log-events \
     --log-group-name /student-records/app \
     --start-time $(( ($(date +%s) - 900) * 1000 )) \
     --filter-pattern "?ERROR ?CRITICAL ?Secrets ?database" \
     --query "events[].message" --output text
   ```

4. **Connect to an unhealthy instance via SSM (no SSH) and inspect local services:**
   ```bash
   aws ssm start-session --target <INSTANCE_ID>
   ```
   Inside the SSM session:
   ```bash
   sudo systemctl status student-records amazon-cloudwatch-agent --no-pager
   sudo journalctl -u student-records -n 50 --no-pager
   sudo tail -n 50 /var/log/student-records/app.log
   curl -i http://127.0.0.1:8080/health
   cat /var/log/cloud-init-output.log | tail -n 40
   ```

5. **Check whether RDS itself is down (remember `/health` runs `SELECT 1;`):**
   ```bash
   aws rds describe-db-instances \
     --db-instance-identifier student-records-db \
     --query "DBInstances[0].{Status:DBInstanceStatus,MultiAZ:MultiAZ,Endpoint:Endpoint.Address}"
   ```

6. **Verify VPC endpoints & secret availability (if `user_data` or Secrets Manager failed):**
   ```bash
   aws ec2 describe-vpc-endpoints \
     --filters "Name=tag:Project,Values=student-records" \
     --query "VpcEndpoints[].{Service:ServiceName,State:State}" --output table

   aws secretsmanager describe-secret \
     --secret-id student-records/db-app-user \
     --query "{Name:Name,LastChanged:LastChangedDate,Deleted:DeletedDate}"
   ```

### Fix
Choose the fix matching the root cause found above:
- **App service crashed / hung on one instance:**
  `sudo systemctl restart student-records` (via SSM). If it crashes repeatedly, terminate that instance via ASG so a fresh one replaces it:
  `aws autoscaling terminate-instance-in-auto-scaling-group --instance-id <INSTANCE_ID> --no-should-decrement-desired-capacity`
- **Bad Launch Template / `user_data` rollout:**
  Roll back the Launch Template default version and trigger an instance refresh (see **Rollback** below).
- **Boot failed because `dnf` couldn't reach AL2023 repos:**
  Confirm `student-records-vpce-s3` is `available`, attached to `student-records-private-app-rt`, its policy allows `al2023-repos-<region>-de612dc2/*`, and `student-records-app-sg` allows outbound TCP `443` to the S3 managed prefix list.
- **Secrets Manager `AccessDenied` or empty secret:**
  Confirm `student-records/db-app-user` has an `AWSCURRENT` version (run bootstrap in [docs/architecture.md](architecture.md#6-one-time-database-user-bootstrap-ssm-port-forwarding) if newly deployed) and confirm `student-records-vpce-secretsmanager` policy still permits `student-records-app-role`.
- **RDS unreachable (all targets return `503` from `/health`):**
  Do **not** replace healthy EC2 instances blindly. Check RDS status (wait ~1–2 min if Multi-AZ failover is in progress) or jump to **Failure 2**.

### How to Confirm Recovery
- `aws elbv2 describe-target-health --target-group-arn "$TG_ARN"` shows **>= 2** targets `healthy` across both AZs.
- `curl -sS https://<ALB_DNS_NAME>/health` returns HTTP `200` with `{"status": "ok", "db": "ok"}`.
- Alarms `student-records-alb-unhealthy-targets` and `student-records-alb-5xx-errors` transition back to `OK` on `student-records-overview`.
- Zero new `ERROR` entries in `/student-records/app` for 10 consecutive minutes.

### Rollback
If the outage started right after a Terraform or Launch Template change (`student-records-asg` tracks `$Default`, and Terraform sets `update_default_version = true`):
```bash
# List recent versions of the Launch Template
LT_ID=$(aws ec2 describe-launch-templates \
  --filters "Name=launch-template-name,Values=student-records-lt-*" \
  --query "LaunchTemplates[0].LaunchTemplateId" --output text)

aws ec2 describe-launch-template-versions --launch-template-id "$LT_ID" \
  --query "LaunchTemplateVersions[].{Version:VersionNumber,Created:CreateTime,Desc:VersionDescription}" \
  --output table

# Point the Launch Template default back to the last known good version (ASG uses $Default)
aws ec2 modify-launch-template --launch-template-id "$LT_ID" --default-version <GOOD_VERSION>

# Start a controlled rolling replacement
aws autoscaling start-instance-refresh \
  --auto-scaling-group-name student-records-asg \
  --preferences '{"MinHealthyPercentage":50}'
```
Then revert the bad commit in Git and run `terraform plan` to bring state back in sync.

### When to Escalate
- **All targets stay unhealthy > 15 minutes** (full user-facing outage).
- **Root cause is AWS regional/AZ degradation** (check AWS Health Dashboard) or RDS remains `incompatible-parameters` / `failed`.
- **IAM or VPC endpoint policy changes fail** and require security/cloud-admin approval.
- **Suspected compromise** (unexpected processes, unauthorized secret access attempts, or abnormal outbound traffic attempts).

### Prevention
- Split `/health` into shallow `/live` (process alive) and `/ready` (DB reachable) in future versions so a transient RDS blip doesn't trigger unnecessary ASG EC2 replacements.
- Pre-bake AMIs (e.g., Packer) so scale-out does not depend on boot-time `dnf` installs.
- Always test Launch Template updates with `min_healthy_percentage = 50` and monitor `student-records-alb-unhealthy-targets` during rollouts.
- Keep `student-records-asg` `min_size = 2` across 2 AZs.

---

## 3. Failure 2: Database Storage Full or Connections Exhausted

### Symptoms
- **Storage full:** RDS status changes to `storage-full`; writes (`POST /api/students`) fail with HTTP `500`, `ERROR: could not extend file`, or `database is read-only`; reads may hang or stall.
- **Connections exhausted:** App returns HTTP `500` or `/health` returns `503`; logs show `OperationalError: FATAL: remaining connection slots are reserved` or `too many clients already`.

### Alarms
- Storage: `student-records-db-low-free-storage`
- Connections: `student-records-db-high-connections`
- Often accompanies: `student-records-db-high-cpu`, `student-records-alb-5xx-errors`, `student-records-alb-response-time-p95`, `student-records-alb-unhealthy-targets`

### Diagnosis Commands
1. **Inspect RDS instance state, storage, autoscaling cap, and recent events:**
   ```bash
   aws rds describe-db-instances \
     --db-instance-identifier student-records-db \
     --query "DBInstances[0].{Status:DBInstanceStatus,Class:DBInstanceClass,AllocatedGiB:AllocatedStorage,MaxAutoScaleGiB:MaxAllocatedStorage,MultiAZ:MultiAZ}"

   aws rds describe-events \
     --source-identifier student-records-db \
     --source-type db-instance \
     --duration 120
   ```

2. **Check RDS PostgreSQL logs exported to CloudWatch:**
   ```bash
   aws logs filter-log-events \
     --log-group-name /aws/rds/instance/student-records-db/postgresql \
     --start-time $(( ($(date +%s) - 1800) * 1000 )) \
     --filter-pattern "?FATAL ?ERROR ?\"remaining connection\" ?\"could not extend\" ?duration" \
     --query "events[].message" --output text
   ```

3. **Check live CloudWatch metric values (storage bytes & connections):**
   ```bash
   aws cloudwatch get-metric-statistics \
     --namespace AWS/RDS --metric-name FreeStorageSpace \
     --dimensions Name=DBInstanceIdentifier,Value=student-records-db \
     --start-time "$(date -u -d '30 min ago' +%Y-%m-%dT%H:%M:%SZ)" \
     --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     --period 300 --statistics Minimum Average --output table

   aws cloudwatch get-metric-statistics \
     --namespace AWS/RDS --metric-name DatabaseConnections \
     --dimensions Name=DBInstanceIdentifier,Value=student-records-db \
     --start-time "$(date -u -d '30 min ago' +%Y-%m-%dT%H:%M:%SZ)" \
     --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     --period 60 --statistics Maximum Average --output table
   ```

4. **Check live PostgreSQL sessions & table sizes via SSM port forwarding** (uses the reserved admin connection slots as `rds_admin`; tunnel setup in [docs/architecture.md](architecture.md#6-one-time-database-user-bootstrap-ssm-port-forwarding)):
   ```sql
   -- Current connection limit and breakdown by state/user
   SHOW max_connections;
   SELECT usename, application_name, state, COUNT(*)
   FROM pg_stat_activity
   GROUP BY usename, application_name, state
   ORDER BY COUNT(*) DESC;

   -- Long-running or idle-in-transaction queries holding connections
   SELECT pid, usename, state, now() - query_start AS duration, left(query, 80) AS query
   FROM pg_stat_activity
   WHERE state <> 'idle'
   ORDER BY duration DESC LIMIT 15;

   -- Largest tables / bloat / WAL / replication slots
   SELECT relname, pg_size_pretty(pg_total_relation_size(relid)) AS total_size
   FROM pg_catalog.pg_statio_user_tables
   ORDER BY pg_total_relation_size(relid) DESC LIMIT 10;

   SELECT slot_name, active, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal
   FROM pg_replication_slots;
   ```

### Fix

#### Case A: Database Storage Full (or `< 4 GiB` free)
1. **Increase storage immediately** (also raise `db_max_allocated_storage` / `db_allocated_storage` in Terraform afterward to prevent drift):
   ```bash
   aws rds modify-db-instance \
     --db-instance-identifier student-records-db \
     --allocated-storage 50 \
     --max-allocated-storage 150 \
     --apply-immediately
   ```
   *(RDS gp3 storage scaling is online with no downtime, though you must increase by at least 10%, and AWS enforces a ~6-hour cooldown between consecutive storage modifications on the same instance.)*
2. **Wait for `modifying` → `available`** and confirm `FreeStorageSpace` climbs.
3. **If growth was caused by runaway logs, stale rows, or orphaned replication slots:** clean up the offending data or drop unused inactive replication slots (only after verifying nothing consumes them!). Avoid running `VACUUM FULL` during live traffic (it takes an exclusive table lock).

#### Case B: Connections Exhausted (or `>= 60`)
1. **Check ASG instance count** (`student-records-asg`): each instance pools up to `5` connections (`POOL_MAX_CONN = 5`). If unexpected extra instances exist, check scaling activities.
2. **Terminate stuck `idle in transaction` or runaway queries** (as `rds_admin` over SSM tunnel):
   ```sql
   -- Cancel gracefully first
   SELECT pg_cancel_backend(<PID>);

   -- Force-terminate only if cancel does not clear it
   SELECT pg_terminate_backend(<PID>);
   ```
   *(To clear all `idle in transaction` sessions stuck > 5 min from `student_app` only:)*
   ```sql
   SELECT pg_terminate_backend(pid)
   FROM pg_stat_activity
   WHERE usename = 'student_app'
     AND state = 'idle in transaction'
     AND now() - state_change > interval '5 minutes';
   ```
3. **If connections come from a runaway app bug or traffic spike**, perform a rolling restart (`aws autoscaling start-instance-refresh --auto-scaling-group-name student-records-asg --preferences '{"MinHealthyPercentage":50}'`) or temporarily cap `asg_max_size` while investigating.
4. **If legitimate growth exceeds `db.t3.micro` (~85 connections)**, scale up RDS instance class (e.g., `db.t3.small` ~170–225 connections or `db.t3.medium`) via Terraform (note: brief failover during Multi-AZ modify).

### How to Confirm Recovery
- `aws rds describe-db-instances --db-instance-identifier student-records-db` reports `DBInstanceStatus = available`.
- `FreeStorageSpace` stays well above `4 GiB` (ideally > 30% free) and `DatabaseConnections` stays comfortably below `60`.
- Test write + read: `POST /api/students` succeeds with `201` (using a test record, then remove it if prod) and `GET /health` returns `200`.
- Alarms `student-records-db-low-free-storage` and `student-records-db-high-connections` return to `OK`.

### Rollback
- **Storage scaling cannot be shrunk in place.** If you over-allocated storage by mistake, reducing size requires restoring a snapshot/dump to a smaller new instance (see [docs/backup-and-restore.md](backup-and-restore.md)).
- **If an instance-class change or parameter change caused regressions**, revert `db_instance_class` or parameter group value in Terraform and apply during the maintenance window (or immediately only if outage-severity).
- **If bad data or a bad migration filled disk or locked tables**, restore to a point in time before the change using PITR in [docs/backup-and-restore.md](backup-and-restore.md).

### When to Escalate
- **Storage hits 100% (`storage-full`)** or modification is blocked by RDS's 6-hour storage-modification cooldown.
- **Data loss, corruption, or accidental mass deletion is suspected** (initiate PITR decision with lead engineer/stakeholders).
- **`rds_admin` cannot connect** even over SSM port forwarding (indicates full lockup or secret/network mismatch).
- **Outage persists > 15 minutes** after terminating stuck sessions or scaling storage.

### Prevention
- Keep RDS storage autoscaling enabled (`db_max_allocated_storage = 100`, review cap quarterly against growth trends).
- Keep `POOL_MAX_CONN = 5` bounded in `app/app.py` (4 instances × 5 = 20 max connections); if scaling past ~10 app instances, introduce RDS Proxy or PgBouncer.
- Set `idle_in_transaction_session_timeout` (e.g., `60000` ms) in `student-records-pg16-params` after validating no long batch jobs rely on open transactions.
- Review `log_min_duration_statement = 1000` slow-query logs weekly and add indexes before tables grow large.
- Never deploy schema migrations that hold long locks or run destructive writes without taking a manual snapshot first.
