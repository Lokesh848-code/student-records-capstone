data "aws_prefix_list" "s3" {
  name = "com.amazonaws.${local.region}.s3"
}

# Scopes S3 Gateway Endpoint traffic to official Amazon Linux 2023 package repos
# and CloudWatch Agent buckets in the deployment region.
data "aws_iam_policy_document" "vpce_s3" {
  statement {
    sid    = "AllowAL2023ReposAndCloudWatchAgentReadOnly"
    effect = "Allow"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:GetObject"]

    resources = [
      "arn:aws:s3:::al2023-repos-${local.region}-de612dc2/*",
      "arn:aws:s3:::amazoncloudwatch-agent-${local.region}/*",
      "arn:aws:s3:::amazon-cloudwatch-agent-${local.region}/*",
    ]
  }
}

# Free Gateway Endpoint attached to private-app-rt so AL2023 dnf can install
# python3-boto3, python3-psycopg2, and amazon-cloudwatch-agent with no NAT gateway.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${local.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private_app.id]
  policy            = data.aws_iam_policy_document.vpce_s3.json

  tags = {
    Name = "${var.project_name}-vpce-s3"
  }
}

# Defense-in-depth at the network boundary: only the app role can read the
# single limited-user DB secret (AWSCURRENT) through the Secrets Manager endpoint.
data "aws_iam_policy_document" "vpce_secretsmanager" {
  statement {
    sid    = "AllowOnlyAppRoleToReadAppDbSecret"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.app.arn]
    }

    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.db_app_user.arn]

    condition {
      test     = "StringEquals"
      variable = "secretsmanager:VersionStage"
      values   = ["AWSCURRENT"]
    }
  }
}

resource "aws_vpc_endpoint" "interface" {
  for_each = local.interface_endpoints

  vpc_id              = aws_vpc.this.id
  service_name        = "com.amazonaws.${local.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = values(aws_subnet.private_app)[*].id
  security_group_ids  = [aws_security_group.vpce.id]
  private_dns_enabled = true

  policy = each.key == "secretsmanager" ? data.aws_iam_policy_document.vpce_secretsmanager.json : null

  tags = {
    Name = "${var.project_name}-vpce-${each.key}"
  }
}
