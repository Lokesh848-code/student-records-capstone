# --- EC2 Application IAM Role (least privilege) ---

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    sid     = "AllowEC2ServiceToAssumeAppRole"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "app" {
  name               = "${var.project_name}-app-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json

  tags = {
    Name = "${var.project_name}-app-role"
  }
}

resource "aws_iam_instance_profile" "app" {
  name = "${var.project_name}-app-profile"
  role = aws_iam_role.app.name
}

data "aws_iam_policy_document" "app_role" {
  statement {
    sid       = "ReadStudentRecordsDbSecret"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.db_app_user.arn]

    condition {
      test     = "StringEquals"
      variable = "secretsmanager:VersionStage"
      values   = ["AWSCURRENT"]
    }
  }

  # AWS does not support resource-level permissions for the SSM/agent messaging actions below.
  statement {
    sid       = "SSMCoreRegisterAndHeartbeat"
    effect    = "Allow"
    actions   = ["ssm:UpdateInstanceInformation"]
    resources = ["*"]
  }

  statement {
    sid    = "SSMMessagesChannelsForSessionManager"
    effect = "Allow"
    actions = [
      "ssmmessages:CreateControlChannel",
      "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel",
      "ssmmessages:OpenDataChannel",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "EC2MessagesLegacyChannelForSSMAgent"
    effect = "Allow"
    actions = [
      "ec2messages:AcknowledgeMessage",
      "ec2messages:DeleteMessage",
      "ec2messages:FailMessage",
      "ec2messages:GetEndpoint",
      "ec2messages:GetMessages",
      "ec2messages:SendReply",
    ]
    resources = ["*"]
  }

  # Log group is pre-created by Terraform, so the agent does not need logs:CreateLogGroup.
  statement {
    sid    = "WriteAppLogsOnly"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:DescribeLogStreams",
      "logs:PutLogEvents",
    ]
    resources = [
      aws_cloudwatch_log_group.app.arn,
      "${aws_cloudwatch_log_group.app.arn}:*",
    ]
  }

  # CloudWatch PutMetricData requires Resource="*"; scope with the namespace condition.
  statement {
    sid       = "WriteAppCustomMetricsNamespaceOnly"
    effect    = "Allow"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = [local.cloudwatch_namespace]
    }
  }
}

resource "aws_iam_role_policy" "app" {
  name   = "${var.project_name}-app-policy"
  role   = aws_iam_role.app.id
  policy = data.aws_iam_policy_document.app_role.json
}

# --- Standalone Operator / Deployer Policy (NOT attached to EC2) ---
# Attach this managed policy to human operators or CI roles. It intentionally
# grants NO access to the RDS master secret or app DB secret.

data "aws_iam_policy_document" "deployer" {
  statement {
    sid       = "AllowStartSessionOnAppInstances"
    effect    = "Allow"
    actions   = ["ssm:StartSession"]
    resources = ["arn:aws:ec2:${local.region}:${local.account_id}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/App"
      values   = [var.project_name]
    }
  }

  # AWS-managed SSM documents use an empty account ID segment ("::document/").
  # AWS-StartPortForwardingSessionToRemoteHost enables the one-time DB bootstrap
  # and RDS troubleshooting from an operator workstation without exposing the
  # RDS master secret inside the VPC or to the app role.
  statement {
    sid     = "AllowStartSessionDocuments"
    effect  = "Allow"
    actions = ["ssm:StartSession"]
    resources = [
      "arn:aws:ssm:${local.region}::document/SSM-SessionManagerRunShell",
      "arn:aws:ssm:${local.region}::document/AWS-StartPortForwardingSessionToRemoteHost",
    ]
  }

  statement {
    sid    = "AllowManageOwnSessions"
    effect = "Allow"
    actions = [
      "ssm:TerminateSession",
      "ssm:ResumeSession",
    ]
    resources = ["arn:aws:ssm:${local.region}:${local.account_id}:session/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/aws:ssmmessages:session-id"
      values   = ["$${aws:userid}"]
    }
  }

  statement {
    sid    = "AllowReadOnlyDescribeForConsoleAndCLI"
    effect = "Allow"
    actions = [
      "ssm:DescribeSessions",
      "ssm:GetConnectionStatus",
      "ssm:DescribeInstanceProperties",
      "ec2:DescribeInstances",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "AllowStartStopRebootAppInstancesOnly"
    effect = "Allow"
    actions = [
      "ec2:StartInstances",
      "ec2:StopInstances",
      "ec2:RebootInstances",
    ]
    resources = ["arn:aws:ec2:${local.region}:${local.account_id}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/App"
      values   = [var.project_name]
    }
  }

  statement {
    sid       = "AllowPassOnlyAppRoleToEC2"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.app.arn]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_policy" "deployer" {
  name        = "${var.project_name}-deployer-policy"
  description = "Operator policy for SSM Session Manager, port forwarding, and tagged EC2 lifecycle actions."
  policy      = data.aws_iam_policy_document.deployer.json

  tags = {
    Name = "${var.project_name}-deployer-policy"
  }
}
